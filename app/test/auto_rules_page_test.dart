// 规则管理页两页签、详情页与订阅页签 widget 测试（ADR-0082 §2/§5）。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart' show MethodCall, MethodChannel;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/tokens.dart';
import 'package:rstar_flutter/src/format.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/network_gate.dart';
import 'package:rstar_flutter/src/pages/auto/auto_app_aggregator.dart';
import 'package:rstar_flutter/src/pages/auto/auto_app_names.dart';
import 'package:rstar_flutter/src/pages/auto/auto_feed_defaults.dart';
import 'package:rstar_flutter/src/pages/auto/auto_rule_detail_page.dart';
import 'package:rstar_flutter/src/pages/auto/auto_rules_gateway.dart';
import 'package:rstar_flutter/src/pages/auto/auto_rules_overrides_file.dart';
import 'package:rstar_flutter/src/pages/auto/auto_rules_page.dart';
import 'package:rstar_flutter/src/pages/auto/auto_subscription_detail_page.dart';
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
  Key? key,
  Locale locale = const Locale('zh'),
  double textScale = 1.0,
}) => MaterialApp(
  key: key,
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

/// 非空列表导入入口：先点 `+` 打开菜单，再选文件/链接。
Future<void> _openAddFile(WidgetTester tester) async {
  await tester.tap(find.byKey(const ValueKey<String>('auto_sub_add_button')));
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(const ValueKey<String>('auto_sub_add_file')));
}

Future<void> _openAddLink(WidgetTester tester) async {
  await tester.tap(find.byKey(const ValueKey<String>('auto_sub_add_button')));
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(const ValueKey<String>('auto_sub_add_link')));
  await tester.pumpAndSettle();
}

/// 驱动页面内的真实文件 IO（fake async 区不会自动完成）。
Future<void> _pumpFileIo(WidgetTester tester) async {
  // 全量并发跑时真实文件 IO 可能变慢；留足墙钟窗口避免误判弹层未打开。
  for (var i = 0; i < 40; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pumpAndSettle();
    if (find
        .byKey(const ValueKey<String>('auto_sub_file_confirm'))
        .evaluate()
        .isNotEmpty) {
      break;
    }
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

const String _groupAId =
    '1111111111111111111111111111111111111111111111111111111111111111';
const String _groupBId =
    '2222222222222222222222222222222222222222222222222222222222222222';

RuleAppDto _canonicalRuleApp(
  String key, {
  List<String>? packages,
  List<String>? probePackages,
  List<RuleSceneDto> scenes = const <RuleSceneDto>[],
}) => ruleAppDto(
  key: key,
  packages: packages ?? canonicalPackagesForApp(key),
  probePackages: probePackages ?? canonicalProbePackagesForApp(key),
  overrideKeys: canonicalPackagesForApp(key),
  builtin: true,
  scenes: scenes,
);

RuleCatalogDto _fullCatalog(List<RuleAppDto> extra, {String? warning}) =>
    catalogDto(<RuleAppDto>[
      for (final key in kCanonicalAppKeys) _canonicalRuleApp(key),
      ...extra,
    ], warning: warning);

RuleAppDto _subRuleApp(
  String packId,
  int index,
  List<String> packages, {
  List<RuleSceneDto>? scenes,
  List<RuleModeDto> activeModes = const <RuleModeDto>[
    RuleModeDto.a11Y,
    RuleModeDto.notice,
  ],
  List<String>? overrideKeys,
  bool hasVersionConstraints = false,
  List<RuleVersionGroupDto> versionGroups = const <RuleVersionGroupDto>[],
  String? selectedVersionGroup,
  bool versionGroupFallback = false,
  bool ignoreVersion = false,
}) => ruleAppDto(
  key: 'sub:$packId:$index',
  packages: packages,
  probePackages: packages
      .where((String p) => !p.endsWith('.'))
      .toList(growable: false),
  overrideKeys:
      overrideKeys ??
      packages.where((String p) => !p.endsWith('.')).toList(growable: false),
  builtin: false,
  subscriptionId: packId,
  hasVersionConstraints: hasVersionConstraints,
  versionGroups: versionGroups,
  selectedVersionGroup: selectedVersionGroup,
  versionGroupFallback: versionGroupFallback,
  ignoreVersion: ignoreVersion,
  activeModes: activeModes,
  scenes:
      scenes ??
      <RuleSceneDto>[
        sceneDto(
          id: '$packId.pay',
          name: '支付',
          aliases: const <String>['账单'],
          source: 'subscription',
        ),
      ],
);

SubscriptionEntry _entry(
  String packId, {
  String? displayName,
  int importedAtMs = 1000,
  int updatedAtMs = 1000,
  bool enabled = true,
  bool valid = true,
  List<String?> appNames = const <String?>[],
  int version = 2,
}) => subscriptionEntry(
  fileKey: 'file-$packId',
  id: packId,
  displayName: displayName ?? 'Rules $packId',
  importedAtMs: importedAtMs,
  updatedAtMs: updatedAtMs,
  enabled: enabled,
  valid: valid,
  version: version,
  meta: SubscriptionPackMeta(appNamesByIndex: appNames),
);

RuleSourcePreferenceDto _prefs(
  Map<String, String> values, {
  List<String> warnings = const <String>[],
}) => RuleSourcePreferenceDto(
  preferred: <RuleSourcePreferenceItemDto>[
    for (final item in values.entries)
      RuleSourcePreferenceItemDto(pkgKey: item.key, packId: item.value),
  ],
  warnings: warnings,
);

RuleSceneDto _versionedScene(
  String id, {
  bool enabled = true,
  String versionName = '8.0.5',
}) => sceneDto(
  id: id,
  name: id,
  enabled: enabled,
  source: 'subscription',
  versions: <RuleVersionDto>[
    versionDto(
      kind: 'names',
      namesAny: <String>[versionName],
      summaryKey: 'ruleVersionNames',
    ),
  ],
);

InstalledMatchResult _matchInstalled(Map<String, InstalledAppStatus> apps) =>
    InstalledMatchResult(order: apps.keys.toList(growable: false), apps: apps);

InstalledAppStatus _installed(
  String key, {
  String? versionName,
  int? versionCode,
}) => InstalledAppStatus(
  key: key,
  installed: true,
  versionName: versionName,
  versionCode: versionCode,
);

AggregatedRuleApp _groupByKey(List<AggregatedRuleApp> groups, String appKey) =>
    groups.firstWhere((AggregatedRuleApp group) => group.appKey == appKey);

Future<void> _pumpDetail(
  WidgetTester tester, {
  required FakeAutoRulesGateway rules,
  required AggregatedRuleApp group,
  bool installed = true,
  InstalledAppStatus? installedStatus,
  String? overridesWarning,
  RuleSourcePreferenceDto? sourcePreferences,
  Set<String> disabledKeys = const <String>{},
  bool fromSubDetail = false,
  Future<void> Function(SubscriptionEntry entry)? onOpenSubscriptionDetail,
}) async {
  _tallSurface(tester);
  await tester.pumpWidget(
    _app(
      key: UniqueKey(),
      AutoRuleDetailPage(
        key: UniqueKey(),
        gateway: rules,
        group: group,
        installed: installed,
        installedStatus: installedStatus,
        overridesWarning: overridesWarning,
        sourcePreferences: sourcePreferences ?? rules.sourcePreferences,
        disabledKeys: disabledKeys,
        fromSubDetail: fromSubDetail,
        onOpenSubscriptionDetail: onOpenSubscriptionDetail,
      ),
    ),
  );
  await tester.pumpAndSettle();
}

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

    expect(
      find.descendant(
        of: find.byType(AppBar),
        matching: find.text(zh.autoRulesTabApps),
      ),
      findsOneWidget,
    );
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

  testWidgets('订阅页监听总开关：banner 即时切换、链接导入提示去联网、行检查视觉禁用但可点提示', (tester) async {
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
      find.byKey(const ValueKey<String>('auto_sub_add_button')),
      findsOneWidget,
    );
    final checkFinder = find.byKey(
      const ValueKey<String>('auto_sub_check_btn_gate-sub'),
    );
    final checkBtn = tester.widget<OutlinedButton>(checkFinder);
    expect(checkBtn.onPressed, isNotNull);
    await tester.tap(checkFinder);
    await tester.pumpAndSettle();
    expect(find.text(zh.autoSubErrorNetworkDisabled), findsOneWidget);
    expect(find.text(zh.autoSubGoNetworkControl), findsWidgets);
    expect(subs.updates, isEmpty);

    await tester.tap(find.byKey(const ValueKey<String>('auto_sub_add_button')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('auto_sub_add_link')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_add_file')),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const ValueKey<String>('auto_sub_add_link')));
    await tester.pumpAndSettle();
    expect(find.text(zh.autoSubErrorNetworkDisabled), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('auto_sub_link_url_field')),
      findsNothing,
    );

    NetworkGate.instance.overrideForTest(enabled: true);
    await tester.pumpAndSettle();
    expect(find.text(zh.autoSubNetworkDisabledBanner), findsNothing);
    await tester.tap(checkFinder);
    await tester.pumpAndSettle();
    expect(subs.updates, hasLength(1));
    expect(find.text(zh.autoSubCheckUpdateUpToDate), findsOneWidget);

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
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_row_support')),
    );
    await tester.pumpAndSettle();
    final support = find.byKey(
      const ValueKey<String>('auto_sub_detail_support_link'),
    );
    await tester.ensureVisible(support);
    await tester.tap(support);
    await tester.pumpAndSettle();
    expect(find.text(zh.externalLinkNetworkDisabled), findsOneWidget);
    expect(nativeOpenCalls, 0);
  });

  testWidgets('订阅页签：列表行/损坏项/详情脱敏 URL 复制/按地址显隐/支持链接', (tester) async {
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
      find.byKey(const ValueKey<String>('auto_sub_add_button')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_import_file')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_import_link')),
      findsNothing,
    );
    expect(find.text(zh.autoSubSectionImported), findsOneWidget);
    expect(find.text('链接规则'), findsOneWidget);
    expect(find.text('文件规则'), findsOneWidget);
    expect(find.text('无地址规则'), findsOneWidget);
    expect(find.text(zh.autoSubSourceFile('my-rules.json')), findsOneWidget);
    // 完整 URL/token 不出现；列表只显示脱敏 host。
    expect(find.textContaining('SECRET123'), findsNothing);
    expect(find.textContaining('example.com/rules.json'), findsNothing);
    // 检查按钮仅对有效且带更新地址/合法官方行显示。
    expect(
      find.byKey(const ValueKey<String>('auto_sub_check_btn_kLink')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_check_btn_kFile')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_check_btn_kNoUrl')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_check_btn_kBad')),
      findsNothing,
    );

    // 损坏项：标题/错误码；详情仅原因与删除。
    expect(find.text(zh.autoSubCorrupt), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('auto_sub_corrupt_reason_kBad')),
      findsOneWidget,
    );
    expect(
      tester
          .widget<Text>(
            find.byKey(const ValueKey<String>('auto_sub_corrupt_reason_kBad')),
          )
          .data,
      subscriptionErrorText('invalid_json', zh),
    );

    // 链接订阅详情：作者/脱敏 URL 复制/支持链接。
    await tester.tap(find.byKey(const ValueKey<String>('auto_sub_row_kLink')));
    await tester.pumpAndSettle();
    expect(find.text(zh.autoSubAuthor('Alice')), findsOneWidget);
    final redactedFinder = find.byKey(
      const ValueKey<String>('auto_sub_detail_redacted_url'),
    );
    await tester.ensureVisible(redactedFinder);
    await tester.pumpAndSettle();
    final redacted = tester.widget<Text>(redactedFinder);
    expect(redacted.data, contains('example.com'));
    expect(redacted.data, isNot(contains('SECRET123')));
    final copyFinder = find.byKey(
      const ValueKey<String>('auto_sub_detail_copy_btn'),
    );
    await tester.ensureVisible(copyFinder);
    await tester.tap(copyFinder);
    await tester.pumpAndSettle();
    expect(find.text(zh.autoSubCopied), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('auto_sub_detail_support_link')),
      findsOneWidget,
    );
    expect(
      find.text(zh.autoSubSupport('https://example.com/support')),
      findsOneWidget,
    );
    Navigator.of(tester.element(find.byType(AutoSubscriptionDetailPage))).pop();
    await tester.pumpAndSettle();

    // 损坏项详情无联网设置/开关，仅原因与删除。
    await tester.tap(find.byKey(const ValueKey<String>('auto_sub_row_kBad')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('auto_sub_detail_corrupt_reason')),
      findsOneWidget,
    );
    expect(find.text(zh.autoSubDetailCorruptOnly), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('auto_sub_detail_delete_btn')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_detail_network_section')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_detail_enable_switch')),
      findsNothing,
    );
  });

  testWidgets('订阅二级页：启停/重命名校验/删除确认文案/损坏删除', (tester) async {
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

    await tester.tap(find.byKey(const ValueKey<String>('auto_sub_row_kLink')));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_detail_enable_switch')),
    );
    await tester.pumpAndSettle();
    expect(subs.toggles, <({String id, bool enabled})>[
      (id: 'example.pack', enabled: false),
    ]);

    // 重命名：空名报错，合法名 trim 后保存。
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_detail_rename_btn')),
    );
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
    expect(find.text('新名字'), findsWidgets);

    // 删除：取消不删；确认按精确文案删除。
    final deleteBtn = find.byKey(
      const ValueKey<String>('auto_sub_detail_delete_btn'),
    );
    await tester.ensureVisible(deleteBtn);
    await tester.tap(deleteBtn);
    await tester.pumpAndSettle();
    expect(find.text(zh.autoSubDeleteTitle), findsOneWidget);
    expect(find.text(zh.autoSubDeleteConfirm), findsOneWidget);
    await tester.tap(find.text(zh.cancel));
    await tester.pumpAndSettle();
    expect(subs.deletes, isEmpty);
    await tester.ensureVisible(deleteBtn);
    await tester.tap(deleteBtn);
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_delete_confirm')),
    );
    await tester.pumpAndSettle();
    expect(subs.deletes, <String>['example.pack']);
    expect(find.text('新名字'), findsNothing);

    // 损坏订阅删除走 deleteCorruptSubscription。
    await tester.tap(find.byKey(const ValueKey<String>('auto_sub_row_kBad')));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_detail_delete_btn')),
    );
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
        find.byKey(const ValueKey<String>('auto_sub_check_btn_kLink')),
      );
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
    expect(subs.listCalls, beforeLoads + 2);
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
    final checkBtn = find.byKey(
      const ValueKey<String>('auto_sub_check_btn_kFile'),
    );
    await tester.tap(checkBtn);
    // 行内检查更新在途会显示无限进度动画，等弹窗出现即可。
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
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

    await tester.tap(checkBtn);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_anchor_confirm')),
    );
    await tester.pumpAndSettle();
    expect(promptCalls, 2);
    expect(confirmAnswer, isTrue);
    expect(find.text(zh.autoSubCheckUpdateUpToDate), findsOneWidget);
  });

  testWidgets('文件导入：确认 sheet 摘要/改名/清理缓存/成功后留订阅页并刷新', (tester) async {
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
    // 导入成功后留在订阅页并标脏刷新应用页（forceRefresh=true）。
    expect(
      tester.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex,
      1,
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
    await _openAddFile(tester);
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
    await _openAddFile(tester);
    await _pumpFileIo(tester);
    expect(find.text(zh.autoSubErrorInvalidJson), findsOneWidget);
    expect(subs.imports, isEmpty);
    expect(badFile.existsSync(), isFalse);

    // 平台错误码 too_large 与超 1MiB 文件。
    subs.picked = const PickedFile(errorCode: 'too_large');
    await _openAddFile(tester);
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
    await _openAddFile(tester);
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
    await _openAddFile(tester);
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
    await _openAddFile(tester);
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

  testWidgets('链接导入：仅 https 校验、可选名称、抓取错误、成功留在订阅页并刷新', (tester) async {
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
      1,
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
    final rules = FakeAutoRulesGateway(
      catalog: _fullCatalog(<RuleAppDto>[
        _subRuleApp('pack', 0, const <String>['com.example.sub']),
      ]),
      match: _matchInstalled(<String, InstalledAppStatus>{
        'wechat': _installed('wechat'),
        'custom:com.example.sub': _installed('custom:com.example.sub'),
        'alipay': InstalledAppStatus(key: 'alipay', installed: false),
      }),
    )..icons = <String, Uint8List>{'wechat': _pngBytes};
    final subs = FakeAutoSubscriptionGateway()
      ..entries = <SubscriptionEntry>[_entry('pack')];
    await tester.pumpWidget(
      _app(AutoRulesPage(rulesGateway: rules, subscriptionGateway: subs)),
    );
    await tester.pumpAndSettle();

    expect(rules.iconCalls, hasLength(1));
    expect(rules.iconCalls.single.keys, <String>[
      'wechat',
      'custom:com.example.sub',
    ]);
    expect(rules.iconCalls.single.forceRefresh, isTrue);

    final row = find.byKey(const ValueKey<String>('auto_rule_app_wechat'));
    final imageFinder = find.descendant(of: row, matching: find.byType(Image));
    expect(imageFinder, findsOneWidget);
    final image = tester.widget<Image>(imageFinder);
    expect(Tokens.iconLg, 24);
    expect(image.width, Tokens.iconLg);
    expect(image.height, Tokens.iconLg);
    expect(image.fit, BoxFit.cover);
    expect(image.gaplessPlayback, isTrue);
    final resized = image.image as ResizeImage;
    expect(
      resized.width,
      (Tokens.iconLg * tester.view.devicePixelRatio).round().clamp(1, 144),
    );
    expect(resized.height, isNull);
    final clip = tester.widget<ClipRRect>(
      find.ancestor(of: imageFinder, matching: find.byType(ClipRRect)).first,
    );
    expect(clip.borderRadius, Tokens.br8);

    final subRow = find.byKey(
      const ValueKey<String>('auto_rule_app_custom:com.example.sub'),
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
            catalog: _fullCatalog(const <RuleAppDto>[]),
            match: _matchInstalled(<String, InstalledAppStatus>{
              'wechat': _installed('wechat'),
            }),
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
      catalog: _fullCatalog(const <RuleAppDto>[]),
      match: _matchInstalled(<String, InstalledAppStatus>{
        'wechat': _installed('wechat'),
      }),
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
            catalog: _fullCatalog(const <RuleAppDto>[]),
            match: _matchInstalled(<String, InstalledAppStatus>{
              'wechat': _installed('wechat'),
            }),
          )
          ..onLoadIcons = (groups, match, forceRefresh) {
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

    final third = Completer<Map<String, Uint8List>>();
    final rules2 = FakeAutoRulesGateway(
      catalog: _fullCatalog(const <RuleAppDto>[]),
      match: _matchInstalled(<String, InstalledAppStatus>{
        'wechat': _installed('wechat'),
      }),
    )..onLoadIcons = (groups, match, forceRefresh) => third.future;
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

  testWidgets('英文文案 smoke：场景名/标题/订阅空态', (tester) async {
    _tallSurface(tester);
    await tester.pumpWidget(
      _app(
        AutoRulesPage(
          rulesGateway: FakeAutoRulesGateway(
            catalog: _fullCatalog(const <RuleAppDto>[]),
            match: const InstalledMatchResult(),
          ),
          subscriptionGateway: FakeAutoSubscriptionGateway(),
        ),
        locale: const Locale('en'),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: find.byType(AppBar),
        matching: find.text(en.autoRulesTabApps),
      ),
      findsOneWidget,
    );
    expect(find.text(en.autoAppWechat), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('auto_rules_search_btn')),
      findsOneWidget,
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_rules_tab_subscriptions')),
    );
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: find.byType(AppBar),
        matching: find.text(en.autoRulesTabSubscriptions),
      ),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_add_button')),
      findsOneWidget,
    );
    expect(find.byIcon(Icons.settings), findsNothing);
    expect(find.text(en.autoSubEmpty), findsOneWidget);
  });

  testWidgets(
    'installed_non_core_without_enabled_sub_still_shows_row_and_switch',
    (tester) async {
      _tallSurface(tester);
      final rules = FakeAutoRulesGateway(
        catalog: _fullCatalog(const <RuleAppDto>[]),
        match: _matchInstalled(<String, InstalledAppStatus>{
          'pdd': _installed('pdd'),
        }),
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
        find.byKey(const ValueKey<String>('auto_rule_app_pdd')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('auto_app_switch_pdd')),
        findsOneWidget,
      );
      expect(find.text(zh.autoAppPdd), findsOneWidget);
    },
  );

  testWidgets(
    'all_subscriptions_disabled_keeps_installed_rows_with_top_banner',
    (tester) async {
      _tallSurface(tester);
      final rules = FakeAutoRulesGateway(
        catalog: _fullCatalog(<RuleAppDto>[
          _subRuleApp('packA', 0, const <String>['com.tencent.mm']),
        ]),
        match: _matchInstalled(<String, InstalledAppStatus>{
          'wechat': _installed('wechat'),
        }),
      );
      final subs = FakeAutoSubscriptionGateway()
        ..entries = <SubscriptionEntry>[_entry('packA', enabled: false)];
      await tester.pumpWidget(
        _app(AutoRulesPage(rulesGateway: rules, subscriptionGateway: subs)),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey<String>('auto_rules_no_active_banner')),
        findsOneWidget,
      );
      expect(
        find.textContaining(zh.autoRulesNoActiveBannerDisabled(1)),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('auto_rule_app_wechat')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('auto_app_switch_wechat')),
        findsOneWidget,
      );
      await tester.tap(
        find.byKey(const ValueKey<String>('auto_rules_open_subscriptions')),
      );
      await tester.pumpAndSettle();
      expect(
        tester.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex,
        1,
      );
    },
  );

  testWidgets(
    'zero_subscriptions_keeps_installed_canonical_rows_and_switches',
    (tester) async {
      _tallSurface(tester);
      final rules = FakeAutoRulesGateway(
        catalog: _fullCatalog(const <RuleAppDto>[]),
        match: _matchInstalled(<String, InstalledAppStatus>{
          'alipay': _installed('alipay'),
          'wechat': _installed('wechat'),
          'meituan': _installed('meituan'),
        }),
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
        find.byKey(const ValueKey<String>('auto_rules_no_active_banner')),
        findsOneWidget,
      );
      for (final key in <String>['alipay', 'wechat', 'meituan']) {
        expect(
          find.byKey(ValueKey<String>('auto_rule_app_$key')),
          findsOneWidget,
        );
        expect(
          find.byKey(ValueKey<String>('auto_app_switch_$key')),
          findsOneWidget,
        );
      }
      expect(
        find.byKey(const ValueKey<String>('auto_rule_app_jd')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('auto_rule_app_taobao')),
        findsOneWidget,
      );
      for (final key in <String>[
        'pdd',
        'dcep',
        'unionpay',
        'douyin',
        'mybank',
      ]) {
        expect(
          find.byKey(ValueKey<String>('auto_rule_app_$key')),
          findsNothing,
        );
      }
    },
  );

  testWidgets('zero_subscriptions_undetected_shows_only_core_five', (
    tester,
  ) async {
    _tallSurface(tester);
    final rules = FakeAutoRulesGateway(
      catalog: _fullCatalog(const <RuleAppDto>[]),
      match: const InstalledMatchResult(),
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
      find.byKey(const ValueKey<String>('auto_rules_undetected_hint')),
      findsOneWidget,
    );
    expect(find.text(zh.autoRulesUndetectedHint), findsOneWidget);
    for (final key in <String>['alipay', 'wechat', 'jd', 'taobao', 'meituan']) {
      expect(
        find.byKey(ValueKey<String>('auto_rule_app_$key')),
        findsOneWidget,
      );
      expect(
        find.byKey(ValueKey<String>('auto_app_switch_$key')),
        findsNothing,
      );
    }
    for (final key in <String>['pdd', 'dcep', 'unionpay', 'douyin', 'mybank']) {
      expect(find.byKey(ValueKey<String>('auto_rule_app_$key')), findsNothing);
    }
    expect(find.byType(Switch), findsNothing);
  });

  testWidgets(
    'disabled_subscription_third_party_installed_still_shows_row_and_switch',
    (tester) async {
      _tallSurface(tester);
      final rules = FakeAutoRulesGateway(
        catalog: _fullCatalog(<RuleAppDto>[
          _subRuleApp('vendor', 0, const <String>['com.vendor.pay']),
        ]),
        match: _matchInstalled(<String, InstalledAppStatus>{
          'custom:com.vendor.pay': _installed('custom:com.vendor.pay'),
        }),
      );
      final subs = FakeAutoSubscriptionGateway()
        ..entries = <SubscriptionEntry>[
          _entry('vendor', enabled: false, appNames: const <String?>['Vendor']),
        ];
      await tester.pumpWidget(
        _app(AutoRulesPage(rulesGateway: rules, subscriptionGateway: subs)),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(
          const ValueKey<String>('auto_rule_app_custom:com.vendor.pay'),
        ),
        findsOneWidget,
      );
      expect(
        find.byKey(
          const ValueKey<String>('auto_app_switch_custom:com.vendor.pay'),
        ),
        findsOneWidget,
      );
      expect(find.text('Vendor'), findsOneWidget);
      expect(find.textContaining('custom:'), findsNothing);
    },
  );

  testWidgets('undetected_apps_render_no_switch', (tester) async {
    _tallSurface(tester);
    final rules = FakeAutoRulesGateway(
      catalog: _fullCatalog(const <RuleAppDto>[]),
      match: _matchInstalled(<String, InstalledAppStatus>{
        'wechat': _installed('wechat'),
      }),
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
    for (final key in <String>['alipay', 'jd', 'taobao', 'meituan']) {
      final row = find.byKey(ValueKey<String>('auto_rule_app_$key'));
      expect(row, findsOneWidget);
      expect(
        find.descendant(of: row, matching: find.byType(Switch)),
        findsNothing,
      );
    }
    expect(
      find.descendant(
        of: find.byKey(const ValueKey<String>('auto_rule_app_wechat')),
        matching: find.byType(Switch),
      ),
      findsOneWidget,
    );

    final failed = FakeAutoRulesGateway(
      catalog: _fullCatalog(<RuleAppDto>[
        _subRuleApp('vendor', 0, const <String>['com.vendor.pay']),
      ]),
      match: const InstalledMatchResult(error: 'installed_apps_failed'),
    );
    await tester.pumpWidget(
      _app(
        AutoRulesPage(
          key: UniqueKey(),
          rulesGateway: failed,
          subscriptionGateway: FakeAutoSubscriptionGateway()
            ..entries = <SubscriptionEntry>[_entry('vendor')],
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('auto_rules_installed_error')),
      findsOneWidget,
    );
    expect(find.text(zh.autoRulesInstalledCheckFailed), findsOneWidget);
    expect(find.byType(Switch), findsNothing);
  });

  testWidgets(
    'official_seed_merges_into_canonical_apps_no_subscription_title_row',
    (tester) async {
      _tallSurface(tester);
      final rules = FakeAutoRulesGateway(
        catalog: _fullCatalog(<RuleAppDto>[
          _subRuleApp(kOfficialPackId, 0, const <String>['com.tencent.mm']),
        ]),
        match: _matchInstalled(<String, InstalledAppStatus>{
          'wechat': _installed('wechat'),
        }),
      );
      final subs = FakeAutoSubscriptionGateway()
        ..entries = <SubscriptionEntry>[
          _entry(
            kOfficialPackId,
            displayName: 'Rstar 官方规则',
            appNames: const <String?>['官方应用名'],
          ),
        ];
      await tester.pumpWidget(
        _app(AutoRulesPage(rulesGateway: rules, subscriptionGateway: subs)),
      );
      await tester.pumpAndSettle();
      final row = find.byKey(const ValueKey<String>('auto_rule_app_wechat'));
      expect(row, findsOneWidget);
      expect(
        find.descendant(of: row, matching: find.text(zh.autoAppWechat)),
        findsOneWidget,
      );
      expect(find.text('官方应用名'), findsNothing);
      expect(find.text('Rstar 官方规则'), findsNothing);
      expect(
        find.byWidgetPredicate(
          (Widget widget) =>
              widget.key is ValueKey<String> &&
              (widget.key! as ValueKey<String>).value.startsWith(
                'auto_rule_app_custom:',
              ),
        ),
        findsNothing,
      );
    },
  );

  testWidgets('multi_subscription_same_app_aggregates_single_row', (
    tester,
  ) async {
    _tallSurface(tester);
    final rules = FakeAutoRulesGateway(
      catalog: _fullCatalog(<RuleAppDto>[
        _subRuleApp('packA', 0, const <String>['com.tencent.mm']),
        _subRuleApp('packB', 0, const <String>['com.tencent.mm']),
      ]),
      match: _matchInstalled(<String, InstalledAppStatus>{
        'wechat': _installed('wechat'),
      }),
    );
    final subs = FakeAutoSubscriptionGateway()
      ..entries = <SubscriptionEntry>[
        _entry('packA', importedAtMs: 1000),
        _entry('packB', importedAtMs: 2000),
      ];
    await tester.pumpWidget(
      _app(AutoRulesPage(rulesGateway: rules, subscriptionGateway: subs)),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('auto_rule_app_wechat')),
      findsOneWidget,
    );
    expect(find.text(zh.autoRulesMultiSourceSummary(2, 2)), findsOneWidget);
    expect(
      find.byWidgetPredicate(
        (Widget widget) =>
            widget.key is ValueKey<String> &&
            (widget.key! as ValueKey<String>).value.startsWith(
              'auto_rule_app_custom:',
            ),
      ),
      findsNothing,
    );
  });

  testWidgets('tap_app_opens_detail_never_jumps_tab', (tester) async {
    _tallSurface(tester);
    final rules = FakeAutoRulesGateway(
      catalog: _fullCatalog(<RuleAppDto>[
        _subRuleApp('packA', 0, const <String>['com.tencent.mm']),
      ]),
      match: _matchInstalled(<String, InstalledAppStatus>{
        'wechat': _installed('wechat'),
      }),
    );
    final subs = FakeAutoSubscriptionGateway()
      ..entries = <SubscriptionEntry>[_entry('packA')];
    await tester.pumpWidget(
      _app(AutoRulesPage(rulesGateway: rules, subscriptionGateway: subs)),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_rule_app_wechat')),
    );
    await tester.pumpAndSettle();
    expect(find.byType(AutoRuleDetailPage), findsOneWidget);
    expect(
      tester
          .widget<NavigationBar>(
            find.byType(NavigationBar, skipOffstage: false),
          )
          .selectedIndex,
      0,
    );
  });

  testWidgets(
    'zero_subscriptions_installed_app_detail_shows_empty_not_form_a',
    (tester) async {
      _tallSurface(tester);
      final rules = FakeAutoRulesGateway(
        catalog: _fullCatalog(const <RuleAppDto>[]),
        match: _matchInstalled(<String, InstalledAppStatus>{
          'wechat': _installed('wechat'),
        }),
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
      expect(
        find.byKey(const ValueKey<String>('auto_detail_empty')),
        findsOneWidget,
      );
      expect(find.text(zh.autoRulesNoRuleDetailEmpty), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('auto_detail_header')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('auto_detail_app_switch')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('auto_detail_source_card')),
        findsNothing,
      );
      await tester.tap(
        find.byKey(const ValueKey<String>('auto_detail_go_subscriptions')),
      );
      await tester.pumpAndSettle();
      expect(
        tester.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex,
        1,
      );
      expect(
        find.byKey(const ValueKey<String>('auto_sub_add_button')),
        findsOneWidget,
      );
    },
  );

  testWidgets('all_subscriptions_disabled_installed_detail_empty_state', (
    tester,
  ) async {
    _tallSurface(tester);
    final rules = FakeAutoRulesGateway(
      catalog: _fullCatalog(<RuleAppDto>[
        _subRuleApp('packA', 0, const <String>['com.tencent.mm']),
      ]),
      match: _matchInstalled(<String, InstalledAppStatus>{
        'wechat': _installed('wechat'),
      }),
    );
    final subs = FakeAutoSubscriptionGateway()
      ..entries = <SubscriptionEntry>[_entry('packA', enabled: false)];
    await tester.pumpWidget(
      _app(AutoRulesPage(rulesGateway: rules, subscriptionGateway: subs)),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_rule_app_wechat')),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('auto_detail_empty')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_detail_header')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_detail_app_switch')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_detail_source_card')),
      findsNothing,
    );
  });

  testWidgets('mixed_enabled_disabled_single_package_still_form_a', (
    tester,
  ) async {
    _tallSurface(tester);
    final rules = FakeAutoRulesGateway(
      catalog: _fullCatalog(<RuleAppDto>[
        _subRuleApp('packA', 0, const <String>['com.tencent.mm']),
        _subRuleApp('packB', 0, const <String>['com.tencent.mm']),
      ]),
      match: _matchInstalled(<String, InstalledAppStatus>{
        'wechat': _installed('wechat'),
      }),
    );
    final subs = FakeAutoSubscriptionGateway()
      ..entries = <SubscriptionEntry>[
        _entry('packA'),
        _entry('packB', importedAtMs: 2000, enabled: false),
      ];
    await tester.pumpWidget(
      _app(AutoRulesPage(rulesGateway: rules, subscriptionGateway: subs)),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_rule_app_wechat')),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('auto_detail_empty')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_detail_source_card')),
      findsOneWidget,
    );
    expect(find.text('Rules packA'), findsOneWidget);
    expect(find.text('Rules packB'), findsNothing);
    expect(
      find.byKey(const ValueKey<String>('auto_detail_scene_packA.pay')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_detail_scene_packB.pay')),
      findsNothing,
    );
  });

  testWidgets('form_b_source_list_excludes_disabled_and_invalid', (
    tester,
  ) async {
    _tallSurface(tester);
    final rules = FakeAutoRulesGateway(
      catalog: _fullCatalog(<RuleAppDto>[
        _subRuleApp('packA', 0, const <String>[
          'com.jingdong.app.mall',
          'com.jd.jrapp',
        ]),
        _subRuleApp('packB', 0, const <String>[
          'com.jingdong.app.mall',
          'com.jd.waimai',
        ]),
        _subRuleApp('packC', 0, const <String>['com.jingdong.app.mall']),
        _subRuleApp('packD', 0, const <String>['com.jingdong.app.mall']),
      ]),
      match: _matchInstalled(<String, InstalledAppStatus>{
        'jd': _installed('jd'),
      }),
    );
    final entries = <SubscriptionEntry>[
      _entry('packA', importedAtMs: 1000),
      _entry('packB', importedAtMs: 2000),
      _entry('packC', importedAtMs: 3000, enabled: false),
      _entry('packD', importedAtMs: 4000, valid: false),
    ];
    final group = _groupByKey(
      buildAggregatedRuleApps(
        catalog: rules.catalog,
        entries: entries,
        sourcePreferences: _prefs(const <String, String>{}),
        disabledKeys: const <String>{},
        match: rules.match,
      ),
      'jd',
    );
    await _pumpDetail(
      tester,
      rules: rules,
      group: group,
      installedStatus: _installed('jd'),
      sourcePreferences: _prefs(const <String, String>{}),
    );
    expect(
      find.byKey(const ValueKey<String>('auto_detail_source_packA')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_detail_source_packB')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_detail_source_packC')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_detail_source_packD')),
      findsNothing,
    );
  });

  testWidgets('all_scenes_disabled_subscription_keeps_detail_scene_controls', (
    tester,
  ) async {
    _tallSurface(tester);
    final rules = FakeAutoRulesGateway(
      catalog: _fullCatalog(<RuleAppDto>[
        _subRuleApp(
          'off',
          0,
          const <String>['com.tencent.mm'],
          activeModes: const <RuleModeDto>[],
          scenes: <RuleSceneDto>[
            sceneDto(
              id: 'off.pay',
              name: '支付',
              enabled: false,
              source: 'subscription',
            ),
          ],
        ),
      ]),
      match: _matchInstalled(<String, InstalledAppStatus>{
        'wechat': _installed('wechat'),
      }),
    );
    final subs = FakeAutoSubscriptionGateway()
      ..entries = <SubscriptionEntry>[_entry('off')];
    await tester.pumpWidget(
      _app(AutoRulesPage(rulesGateway: rules, subscriptionGateway: subs)),
    );
    await tester.pumpAndSettle();
    expect(
      find.text(zh.autoRulesAllScenesDisabled('Rules off')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_rules_no_active_banner')),
      findsNothing,
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_rule_app_wechat')),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('auto_detail_empty')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_detail_header')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_detail_app_switch')),
      findsOneWidget,
    );
    final sceneSwitch = find.byKey(
      const ValueKey<String>('auto_scene_switch_off.pay'),
    );
    expect(sceneSwitch, findsOneWidget);
    expect(tester.widget<Switch>(sceneSwitch).value, isFalse);
    await tester.tap(sceneSwitch);
    await tester.pumpAndSettle();
    expect(rules.writes, isNotEmpty);
    expect(rules.writes.last.key, 'sub:off:0');
    expect(rules.writes.last.scenes['off.pay']?.enabled, isTrue);
    expect(tester.widget<Switch>(sceneSwitch).value, isTrue);
  });

  testWidgets('all_scenes_disabled_source_remains_in_form_a_b_source_list', (
    tester,
  ) async {
    _tallSurface(tester);
    final offScenes = <RuleSceneDto>[
      sceneDto(
        id: 'packA.pay',
        name: '支付',
        enabled: false,
        source: 'subscription',
      ),
    ];
    final formARules = FakeAutoRulesGateway(
      catalog: _fullCatalog(<RuleAppDto>[
        _subRuleApp(
          'packA',
          0,
          const <String>['com.tencent.mm'],
          activeModes: const <RuleModeDto>[],
          scenes: offScenes,
        ),
        _subRuleApp('packB', 0, const <String>['com.tencent.mm']),
      ]),
      match: _matchInstalled(<String, InstalledAppStatus>{
        'wechat': _installed('wechat'),
      }),
    );
    final formAEntries = <SubscriptionEntry>[
      _entry('packA', importedAtMs: 1000),
      _entry('packB', importedAtMs: 2000),
    ];
    final formAGroup = _groupByKey(
      buildAggregatedRuleApps(
        catalog: formARules.catalog,
        entries: formAEntries,
        sourcePreferences: _prefs(const <String, String>{}),
        disabledKeys: const <String>{},
        match: formARules.match,
      ),
      'wechat',
    );
    await _pumpDetail(
      tester,
      rules: formARules,
      group: formAGroup,
      installedStatus: _installed('wechat'),
      sourcePreferences: _prefs(const <String, String>{}),
    );
    expect(
      find.byKey(const ValueKey<String>('auto_detail_source_packA')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_detail_source_packB')),
      findsOneWidget,
    );
    expect(find.textContaining(zh.autoRulesSceneSummary(1, 0)), findsOneWidget);

    final singleRules = FakeAutoRulesGateway(
      catalog: _fullCatalog(<RuleAppDto>[
        _subRuleApp(
          'off',
          0,
          const <String>['com.tencent.mm'],
          activeModes: const <RuleModeDto>[],
          scenes: offScenes,
        ),
      ]),
      match: _matchInstalled(<String, InstalledAppStatus>{
        'wechat': _installed('wechat'),
      }),
    );
    final singleGroup = _groupByKey(
      buildAggregatedRuleApps(
        catalog: singleRules.catalog,
        entries: <SubscriptionEntry>[_entry('off')],
        sourcePreferences: _prefs(const <String, String>{}),
        disabledKeys: const <String>{},
        match: singleRules.match,
      ),
      'wechat',
    );
    await _pumpDetail(
      tester,
      rules: singleRules,
      group: singleGroup,
      installedStatus: _installed('wechat'),
      sourcePreferences: _prefs(const <String, String>{}),
    );
    expect(
      find.byKey(const ValueKey<String>('auto_detail_source_card')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_scene_switch_packA.pay')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_detail_empty')),
      findsNothing,
    );

    final formBRules = FakeAutoRulesGateway(
      catalog: _fullCatalog(<RuleAppDto>[
        _subRuleApp(
          'packA',
          0,
          const <String>['com.jingdong.app.mall', 'com.jd.jrapp'],
          activeModes: const <RuleModeDto>[],
          scenes: offScenes,
        ),
        _subRuleApp('packB', 0, const <String>[
          'com.jingdong.app.mall',
          'com.jd.waimai',
        ]),
      ]),
      match: _matchInstalled(<String, InstalledAppStatus>{
        'jd': _installed('jd'),
      }),
    );
    final formBEntries = <SubscriptionEntry>[
      _entry('packA', importedAtMs: 1000),
      _entry('packB', importedAtMs: 2000),
    ];
    final formBGroup = _groupByKey(
      buildAggregatedRuleApps(
        catalog: formBRules.catalog,
        entries: formBEntries,
        sourcePreferences: _prefs(const <String, String>{}),
        disabledKeys: const <String>{},
        match: formBRules.match,
      ),
      'jd',
    );
    await _pumpDetail(
      tester,
      rules: formBRules,
      group: formBGroup,
      installedStatus: _installed('jd'),
      sourcePreferences: _prefs(const <String, String>{}),
    );
    expect(
      find.byKey(const ValueKey<String>('auto_detail_source_packA')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_detail_source_packB')),
      findsOneWidget,
    );
    expect(find.textContaining(zh.autoRulesSceneSummary(1, 0)), findsOneWidget);
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_detail_source_packA')),
    );
    await tester.pumpAndSettle();
    expect(formBRules.sourcePreferenceWrites.last.packId, 'packA');
    expect(
      find.byKey(const ValueKey<String>('auto_scene_switch_packA.pay')),
      findsOneWidget,
    );
  });

  testWidgets('all_scenes_disabled_top_banner_matches_plan_v5', (tester) async {
    _tallSurface(tester);
    final rules = FakeAutoRulesGateway(
      catalog: _fullCatalog(<RuleAppDto>[
        _subRuleApp(
          'off',
          0,
          const <String>['com.tencent.mm'],
          activeModes: const <RuleModeDto>[],
          scenes: <RuleSceneDto>[
            sceneDto(
              id: 'off.pay',
              name: '支付',
              enabled: false,
              source: 'subscription',
            ),
          ],
        ),
      ]),
      match: _matchInstalled(<String, InstalledAppStatus>{
        'wechat': _installed('wechat'),
      }),
    );
    final subs = FakeAutoSubscriptionGateway()
      ..entries = <SubscriptionEntry>[_entry('off')];
    await tester.pumpWidget(
      _app(AutoRulesPage(rulesGateway: rules, subscriptionGateway: subs)),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('auto_rules_no_active_banner')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_rule_app_wechat')),
      findsOneWidget,
    );
  });

  testWidgets('detail_header_installed_vs_undetected_and_version_ref', (
    tester,
  ) async {
    final rules = FakeAutoRulesGateway(
      catalog: _fullCatalog(<RuleAppDto>[
        _subRuleApp('packA', 0, const <String>['com.tencent.mm']),
      ]),
    );
    final entries = <SubscriptionEntry>[_entry('packA')];
    final group = _groupByKey(
      buildAggregatedRuleApps(
        catalog: rules.catalog,
        entries: entries,
        sourcePreferences: _prefs(const <String, String>{}),
        disabledKeys: const <String>{},
        match: _matchInstalled(<String, InstalledAppStatus>{
          'wechat': _installed(
            'wechat',
            versionName: '8.0.50',
            versionCode: 100,
          ),
        }),
      ),
      'wechat',
    );
    final status = _installed(
      'wechat',
      versionName: '8.0.50',
      versionCode: 100,
    );
    await _pumpDetail(
      tester,
      rules: rules,
      group: group,
      installedStatus: status,
      overridesWarning: 'bad_lines',
      sourcePreferences: _prefs(const <String, String>{}),
    );
    expect(
      find.byKey(const ValueKey<String>('auto_detail_header')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_detail_app_switch')),
      findsOneWidget,
    );
    expect(
      find.text(zh.rulesOfficialInstalledVersion('8.0.50 (100)')),
      findsOneWidget,
    );
    expect(
      find.text(zh.autoRulesOverridesWarning('bad_lines')),
      findsOneWidget,
    );

    rules.onWrite = (
      RuleAppDto app,
      bool ignoreVersion,
      Map<String, SceneOverrideValue> scenes,
      String? versionGroup,
    ) async => catalogDto(rules.catalog.apps, warning: 'fresh_warning');
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_scene_switch_packA.pay')),
    );
    await tester.pumpAndSettle();
    expect(
      find.text(zh.autoRulesOverridesWarning('fresh_warning')),
      findsOneWidget,
    );
    expect(find.text(zh.autoRulesOverridesWarning('bad_lines')), findsNothing);

    await _pumpDetail(
      tester,
      rules: rules,
      group: group,
      installed: false,
      sourcePreferences: _prefs(const <String, String>{}),
    );
    expect(
      find.byKey(const ValueKey<String>('auto_detail_header')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_detail_app_switch')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_detail_undetected_hint')),
      findsOneWidget,
    );
    expect(find.text(zh.autoRulesUndetectedHint), findsOneWidget);
  });

  testWidgets('form_a_open_subscription_passes_exact_entry', (tester) async {
    final entry = _entry('packA');
    final rules = FakeAutoRulesGateway(
      catalog: _fullCatalog(<RuleAppDto>[
        _subRuleApp('packA', 0, const <String>['com.tencent.mm']),
      ]),
    );
    final group = _groupByKey(
      buildAggregatedRuleApps(
        catalog: rules.catalog,
        entries: <SubscriptionEntry>[entry],
        sourcePreferences: _prefs(const <String, String>{}),
        disabledKeys: const <String>{},
        match: _matchInstalled(<String, InstalledAppStatus>{
          'wechat': _installed('wechat'),
        }),
      ),
      'wechat',
    );
    SubscriptionEntry? opened;
    await _pumpDetail(
      tester,
      rules: rules,
      group: group,
      installedStatus: _installed('wechat'),
      sourcePreferences: _prefs(const <String, String>{}),
      onOpenSubscriptionDetail: (SubscriptionEntry item) async {
        opened = item;
      },
    );
    final openBtn = find.byKey(
      const ValueKey<String>('auto_detail_open_sub_packA'),
    );
    expect(openBtn, findsOneWidget);
    await tester.tap(openBtn);
    await tester.pumpAndSettle();
    expect(opened, isNotNull);
    expect(opened!.id, 'packA');
    expect(opened!.displayName, 'Rules packA');
    expect(identical(opened, entry), isTrue);

    await _pumpDetail(
      tester,
      rules: rules,
      group: group,
      installedStatus: _installed('wechat'),
      sourcePreferences: _prefs(const <String, String>{}),
      fromSubDetail: true,
      onOpenSubscriptionDetail: (SubscriptionEntry item) async {},
    );
    expect(
      find.byKey(const ValueKey<String>('auto_detail_open_sub_packA')),
      findsNothing,
    );

    final officialEntry = _entry(
      kOfficialPackId,
      displayName: kOfficialPackDisplayName,
    );
    final officialCatalog = _fullCatalog(<RuleAppDto>[
      _subRuleApp(kOfficialPackId, 0, const <String>['com.tencent.mm']),
    ]);
    final officialGroup = _groupByKey(
      buildAggregatedRuleApps(
        catalog: officialCatalog,
        entries: <SubscriptionEntry>[officialEntry],
        sourcePreferences: _prefs(const <String, String>{}),
        disabledKeys: const <String>{},
        match: _matchInstalled(<String, InstalledAppStatus>{
          'wechat': _installed('wechat'),
        }),
      ),
      'wechat',
    );
    final officialRules = FakeAutoRulesGateway(catalog: officialCatalog);
    await _pumpDetail(
      tester,
      rules: officialRules,
      group: officialGroup,
      installedStatus: _installed('wechat'),
      sourcePreferences: _prefs(const <String, String>{}),
      onOpenSubscriptionDetail: (SubscriptionEntry item) async {},
    );
    expect(find.text(zh.autoSubOfficialTag), findsOneWidget);
    expect(find.text(zh.rulesOfficialCardTitle), findsNothing);
  });

  testWidgets('third_party_custom_group_detail_opens_and_passes_exact_entry', (
    tester,
  ) async {
    _tallSurface(tester);
    final entry = _entry(
      'vendor',
      displayName: '订阅内部名',
      appNames: const <String?>['Vendor 支付'],
    );
    final rules = FakeAutoRulesGateway(
      catalog: _fullCatalog(<RuleAppDto>[
        _subRuleApp('vendor', 0, const <String>['com.vendor.pay']),
      ]),
      match: _matchInstalled(<String, InstalledAppStatus>{
        'custom:com.vendor.pay': _installed('custom:com.vendor.pay'),
      }),
    );
    final subs = FakeAutoSubscriptionGateway()
      ..entries = <SubscriptionEntry>[entry];
    await tester.pumpWidget(
      _app(AutoRulesPage(rulesGateway: rules, subscriptionGateway: subs)),
    );
    await tester.pumpAndSettle();
    final row = find.byKey(
      const ValueKey<String>('auto_rule_app_custom:com.vendor.pay'),
    );
    expect(row, findsOneWidget);
    expect(find.text('Vendor 支付'), findsOneWidget);
    expect(find.text('订阅内部名'), findsNothing);
    expect(find.textContaining('custom:'), findsNothing);
    await tester.tap(row);
    await tester.pumpAndSettle();
    expect(find.byType(AutoRuleDetailPage), findsOneWidget);
    expect(find.text('Vendor 支付'), findsNWidgets(2));

    final group = _groupByKey(
      buildAggregatedRuleApps(
        catalog: rules.catalog,
        entries: <SubscriptionEntry>[entry],
        sourcePreferences: _prefs(const <String, String>{}),
        disabledKeys: const <String>{},
        match: rules.match,
      ),
      'custom:com.vendor.pay',
    );
    SubscriptionEntry? opened;
    await _pumpDetail(
      tester,
      rules: rules,
      group: group,
      installedStatus: _installed('custom:com.vendor.pay'),
      sourcePreferences: _prefs(const <String, String>{}),
      onOpenSubscriptionDetail: (SubscriptionEntry item) async {
        opened = item;
      },
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_detail_open_sub_vendor')),
    );
    await tester.pumpAndSettle();
    expect(opened, isNotNull);
    expect(opened!.id, 'vendor');
    expect(opened!.displayName, '订阅内部名');
    expect(identical(opened, entry), isTrue);
  });

  testWidgets('switch_source_updates_scenes_and_version_groups', (
    tester,
  ) async {
    final rules = FakeAutoRulesGateway(
      catalog: _fullCatalog(<RuleAppDto>[
        _subRuleApp(
          'packA',
          0,
          const <String>['com.tencent.mm'],
          scenes: <RuleSceneDto>[_versionedScene('sceneA')],
          hasVersionConstraints: true,
          versionGroups: <RuleVersionGroupDto>[
            versionGroupDto(
              id: _groupAId,
              kind: 'names',
              namesAny: const <String>['8.0.5'],
            ),
          ],
        ),
        _subRuleApp(
          'packB',
          0,
          const <String>['com.tencent.mm'],
          scenes: <RuleSceneDto>[_versionedScene('sceneB')],
          hasVersionConstraints: true,
          versionGroups: <RuleVersionGroupDto>[
            versionGroupDto(
              id: _groupBId,
              kind: 'names',
              namesAny: const <String>['8.0.5'],
            ),
          ],
        ),
      ]),
      match: _matchInstalled(<String, InstalledAppStatus>{
        'wechat': _installed(
          'wechat',
          versionName: '8.0.5',
          versionCode: 80005,
        ),
      }),
    );
    final entries = <SubscriptionEntry>[
      _entry('packA', importedAtMs: 1000),
      _entry('packB', importedAtMs: 2000),
    ];
    final group = _groupByKey(
      buildAggregatedRuleApps(
        catalog: rules.catalog,
        entries: entries,
        sourcePreferences: _prefs(const <String, String>{}),
        disabledKeys: const <String>{},
        match: rules.match,
      ),
      'wechat',
    );
    await _pumpDetail(
      tester,
      rules: rules,
      group: group,
      installedStatus: _installed(
        'wechat',
        versionName: '8.0.5',
        versionCode: 80005,
      ),
      sourcePreferences: _prefs(const <String, String>{}),
    );
    expect(
      find.byKey(const ValueKey<String>('auto_detail_scene_sceneA')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_detail_scene_sceneB')),
      findsNothing,
    );
    expect(
      find.byKey(ValueKey<String>('auto_rules_version_group_$_groupAId')),
      findsOneWidget,
    );
    expect(
      find.byKey(ValueKey<String>('auto_rules_version_group_$_groupBId')),
      findsNothing,
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_detail_source_packB')),
    );
    await tester.pumpAndSettle();
    expect(rules.sourcePreferenceWrites, <({String pkgKey, String? packId})>[
      (pkgKey: 'com.tencent.mm', packId: 'packB'),
    ]);
    expect(
      find.byKey(const ValueKey<String>('auto_detail_scene_sceneB')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_detail_scene_sceneA')),
      findsNothing,
    );
    expect(
      find.byKey(ValueKey<String>('auto_rules_version_group_$_groupBId')),
      findsOneWidget,
    );
    expect(
      find.byKey(ValueKey<String>('auto_rules_version_group_$_groupAId')),
      findsNothing,
    );
  });

  testWidgets(
    'form_b_slot_and_source_switch_updates_scoped_scenes_and_version_groups',
    (tester) async {
      final rules = FakeAutoRulesGateway(
        catalog: _fullCatalog(<RuleAppDto>[
          _subRuleApp(
            'packA',
            0,
            const <String>['com.jingdong.app.mall', 'com.jd.jrapp'],
            scenes: <RuleSceneDto>[_versionedScene('sceneA')],
            hasVersionConstraints: true,
            versionGroups: <RuleVersionGroupDto>[
              versionGroupDto(
                id: _groupAId,
                kind: 'names',
                namesAny: const <String>['8.0.5'],
              ),
            ],
          ),
          _subRuleApp(
            'packB',
            0,
            const <String>['com.jingdong.app.mall', 'com.jd.waimai'],
            scenes: <RuleSceneDto>[_versionedScene('sceneB')],
            hasVersionConstraints: true,
            versionGroups: <RuleVersionGroupDto>[
              versionGroupDto(
                id: _groupBId,
                kind: 'names',
                namesAny: const <String>['8.0.5'],
              ),
            ],
          ),
        ]),
        match: _matchInstalled(<String, InstalledAppStatus>{
          'jd': _installed('jd', versionName: '8.0.5', versionCode: 80005),
        }),
      );
      final entries = <SubscriptionEntry>[
        _entry('packA', importedAtMs: 1000),
        _entry('packB', importedAtMs: 2000),
      ];
      final group = _groupByKey(
        buildAggregatedRuleApps(
          catalog: rules.catalog,
          entries: entries,
          sourcePreferences: _prefs(const <String, String>{}),
          disabledKeys: const <String>{},
          match: rules.match,
        ),
        'jd',
      );
      await _pumpDetail(
        tester,
        rules: rules,
        group: group,
        installedStatus: _installed(
          'jd',
          versionName: '8.0.5',
          versionCode: 80005,
        ),
        sourcePreferences: _prefs(const <String, String>{}),
      );
      expect(
        find.byKey(
          const ValueKey<String>(
            'auto_detail_client_tab_com.jingdong.app.mall',
          ),
        ),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('auto_detail_scene_sceneA')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('auto_detail_scene_sceneB')),
        findsNothing,
      );
      expect(
        find.byKey(ValueKey<String>('auto_rules_version_group_$_groupAId')),
        findsOneWidget,
      );
      expect(
        find.textContaining(zh.autoRulesVersionUnverified('8.0.5 (80005)')),
        findsOneWidget,
      );

      await tester.tap(
        find.byKey(
          const ValueKey<String>('auto_detail_client_tab_com.jd.jrapp'),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey<String>('auto_detail_source_packB')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey<String>('auto_detail_source_packA')),
        findsOneWidget,
      );
      await tester.tap(
        find.byKey(
          const ValueKey<String>(
            'auto_detail_client_tab_com.jingdong.app.mall',
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey<String>('auto_detail_source_packB')),
      );
      await tester.pumpAndSettle();
      expect(rules.sourcePreferenceWrites, <({String pkgKey, String? packId})>[
        (pkgKey: 'com.jingdong.app.mall', packId: 'packB'),
      ]);
      expect(
        find.byKey(const ValueKey<String>('auto_detail_scene_sceneB')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('auto_detail_scene_sceneA')),
        findsNothing,
      );
      expect(
        find.byKey(ValueKey<String>('auto_rules_version_group_$_groupBId')),
        findsOneWidget,
      );
      await tester.tap(
        find.byKey(const ValueKey<String>('auto_scene_switch_sceneB')),
      );
      await tester.pumpAndSettle();
      expect(rules.writes.last.key, 'sub:packB:0');
      await tester.tap(
        find.byKey(ValueKey<String>('auto_rules_version_group_$_groupBId')),
      );
      await tester.pumpAndSettle();
      expect(rules.writes.last.key, 'sub:packB:0');
      expect(rules.writes.last.versionGroup, _groupBId);
      await tester.tap(
        find.byKey(
          const ValueKey<String>('auto_detail_client_tab_com.jd.jrapp'),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey<String>('auto_detail_scene_sceneA')),
        findsOneWidget,
      );
      expect(
        find.byKey(ValueKey<String>('auto_rules_version_group_$_groupAId')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('auto_detail_source_packB')),
        findsNothing,
      );
    },
  );

  testWidgets(
    'single_package_version_incompatible_source_not_effective_or_selectable',
    (tester) async {
      final rules = FakeAutoRulesGateway(
        catalog: _fullCatalog(<RuleAppDto>[
          _subRuleApp('packA', 0, const <String>['com.tencent.mm']),
          _subRuleApp(
            'packB',
            0,
            const <String>['com.tencent.mm'],
            scenes: <RuleSceneDto>[_versionedScene('sceneB')],
            hasVersionConstraints: true,
          ),
        ]),
        match: _matchInstalled(<String, InstalledAppStatus>{
          'wechat': _installed(
            'wechat',
            versionName: '9.0.0',
            versionCode: 90000,
          ),
        }),
      );
      final entries = <SubscriptionEntry>[
        _entry('packA', importedAtMs: 1000),
        _entry('packB', importedAtMs: 2000),
      ];
      final group = _groupByKey(
        buildAggregatedRuleApps(
          catalog: rules.catalog,
          entries: entries,
          sourcePreferences: _prefs(const <String, String>{}),
          disabledKeys: const <String>{},
          match: rules.match,
        ),
        'wechat',
      );
      expect(group.hasExactSinglePackageVersion, isTrue);
      expect(
        group.usableSources.map((AggregatedRuleSource s) => s.packId),
        <String>['packA'],
      );
      expect(group.packageSlots.single.effectiveSource?.packId, 'packA');
      expect(group.allSources.last.versionUsable, isFalse);

      await _pumpDetail(
        tester,
        rules: rules,
        group: group,
        installedStatus: _installed(
          'wechat',
          versionName: '9.0.0',
          versionCode: 90000,
        ),
        sourcePreferences: _prefs(const <String, String>{}),
      );
      final rowA = find.byKey(
        const ValueKey<String>('auto_detail_source_packA'),
      );
      final rowB = find.byKey(
        const ValueKey<String>('auto_detail_source_packB'),
      );
      expect(rowA, findsOneWidget);
      expect(rowB, findsOneWidget);
      expect(tester.widget<InkWell>(rowA).onTap, isNotNull);
      expect(tester.widget<InkWell>(rowB).onTap, isNull);
      expect(
        find.textContaining(zh.autoRulesSourceVersionIncompatibleHint),
        findsOneWidget,
      );
      expect(
        find.textContaining(zh.autoRulesSourceVersionMatched),
        findsOneWidget,
      );
    },
  );

  testWidgets('single_package_version_unknown_not_false_disabled', (
    tester,
  ) async {
    final rules = FakeAutoRulesGateway(
      catalog: _fullCatalog(<RuleAppDto>[
        _subRuleApp(
          'packA',
          0,
          const <String>['com.tencent.mm'],
          scenes: <RuleSceneDto>[_versionedScene('sceneA')],
          hasVersionConstraints: true,
        ),
      ]),
      match: _matchInstalled(<String, InstalledAppStatus>{
        'wechat': _installed('wechat'),
      }),
    );
    final group = _groupByKey(
      buildAggregatedRuleApps(
        catalog: rules.catalog,
        entries: <SubscriptionEntry>[_entry('packA')],
        sourcePreferences: _prefs(const <String, String>{}),
        disabledKeys: const <String>{},
        match: rules.match,
      ),
      'wechat',
    );
    expect(group.hasExactSinglePackageVersion, isTrue);
    expect(group.allSources.single.installedVersionAvailable, isNull);
    expect(group.usableSources, hasLength(1));
    expect(group.packageSlots.single.effectiveSource?.packId, 'packA');

    await _pumpDetail(
      tester,
      rules: rules,
      group: group,
      installedStatus: _installed('wechat'),
      sourcePreferences: _prefs(const <String, String>{}),
    );
    expect(find.text(zh.autoRulesSourceVersionPending), findsOneWidget);
    expect(find.text(zh.autoRulesSourceVersionIncompatibleHint), findsNothing);
    expect(
      find.byKey(const ValueKey<String>('auto_scene_switch_sceneA')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_detail_empty')),
      findsNothing,
    );
  });

  testWidgets(
    'all_sources_version_incompatible_keeps_ignore_version_controls',
    (tester) async {
      final catalog = _fullCatalog(<RuleAppDto>[
        _subRuleApp(
          'packA',
          0,
          const <String>['com.tencent.mm'],
          scenes: <RuleSceneDto>[_versionedScene('sceneA')],
          hasVersionConstraints: true,
          versionGroups: <RuleVersionGroupDto>[
            versionGroupDto(
              id: _groupAId,
              kind: 'names',
              namesAny: const <String>['8.0.5'],
            ),
          ],
        ),
        _subRuleApp(
          'packB',
          0,
          const <String>['com.tencent.mm'],
          scenes: <RuleSceneDto>[_versionedScene('sceneB')],
          hasVersionConstraints: true,
          versionGroups: <RuleVersionGroupDto>[
            versionGroupDto(
              id: _groupAId,
              kind: 'names',
              namesAny: const <String>['8.0.5'],
            ),
          ],
        ),
      ]);
      final entries = <SubscriptionEntry>[
        _entry('packA', importedAtMs: 1000),
        _entry('packB', importedAtMs: 2000),
      ];
      final match = _matchInstalled(<String, InstalledAppStatus>{
        'wechat': _installed(
          'wechat',
          versionName: '9.0.0',
          versionCode: 90000,
        ),
      });
      final rules = FakeAutoRulesGateway(catalog: catalog, match: match);
      final group = _groupByKey(
        buildAggregatedRuleApps(
          catalog: catalog,
          entries: entries,
          sourcePreferences: _prefs(const <String, String>{}),
          disabledKeys: const <String>{},
          match: match,
        ),
        'wechat',
      );
      expect(group.hasEnabledRules, isTrue);
      expect(group.activeSources, hasLength(2));
      expect(group.usableSources, isEmpty);

      await _pumpDetail(
        tester,
        rules: rules,
        group: group,
        installedStatus: _installed(
          'wechat',
          versionName: '9.0.0',
          versionCode: 90000,
        ),
        sourcePreferences: _prefs(const <String, String>{}),
      );
      expect(
        find.byKey(const ValueKey<String>('auto_detail_empty')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey<String>('auto_detail_header')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('auto_detail_app_switch')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('auto_detail_version_card')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('auto_rules_ignore_version_switch')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('auto_detail_source_auto')),
        findsOneWidget,
      );
      expect(
        find.byKey(ValueKey<String>('auto_rules_version_group_$_groupAId')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('auto_detail_scene_sceneA')),
        findsOneWidget,
      );
      expect(
        tester
            .widget<InkWell>(
              find.byKey(const ValueKey<String>('auto_detail_source_packA')),
            )
            .onTap,
        isNull,
      );
      expect(
        tester
            .widget<InkWell>(
              find.byKey(const ValueKey<String>('auto_detail_source_packB')),
            )
            .onTap,
        isNull,
      );

      await tester.tap(
        find.byKey(const ValueKey<String>('auto_rules_ignore_version_switch')),
      );
      await tester.pumpAndSettle();
      expect(rules.writes.last.key, 'sub:packA:0');
      expect(rules.writes.last.ignoreVersion, isTrue);
      final afterIgnore = <RuleAppDto>[
        for (final app in rules.catalog.apps)
          if (app.key == 'sub:packA:0' || app.key == 'sub:packB:0') app,
      ];
      expect(afterIgnore, hasLength(2));
      expect(afterIgnore.every((RuleAppDto app) => app.ignoreVersion), isTrue);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey<String>('auto_detail_source_card')),
          matching: find.textContaining(zh.autoRulesSourceVersionMatched),
        ),
        findsNWidgets(2),
      );
      expect(
        find.byKey(
          const ValueKey<String>('auto_detail_priority_fallback_note'),
        ),
        findsOneWidget,
      );

      final rules2 = FakeAutoRulesGateway(catalog: catalog, match: match);
      final group2 = _groupByKey(
        buildAggregatedRuleApps(
          catalog: catalog,
          entries: entries,
          sourcePreferences: _prefs(const <String, String>{}),
          disabledKeys: const <String>{},
          match: match,
        ),
        'wechat',
      );
      await _pumpDetail(
        tester,
        rules: rules2,
        group: group2,
        installedStatus: _installed(
          'wechat',
          versionName: '9.0.0',
          versionCode: 90000,
        ),
        sourcePreferences: _prefs(const <String, String>{}),
      );
      await tester.tap(
        find.byKey(ValueKey<String>('auto_rules_version_group_$_groupAId')),
      );
      await tester.pumpAndSettle();
      expect(rules2.writes.last.key, 'sub:packA:0');
      expect(rules2.writes.last.versionGroup, _groupAId);
      final appA = rules2.catalog.apps.firstWhere(
        (RuleAppDto app) => app.key == 'sub:packA:0',
      );
      final appB = rules2.catalog.apps.firstWhere(
        (RuleAppDto app) => app.key == 'sub:packB:0',
      );
      expect(appA.selectedVersionGroup, _groupAId);
      expect(appB.selectedVersionGroup, isNull);
      expect(
        tester
            .widget<InkWell>(
              find.byKey(const ValueKey<String>('auto_detail_source_packA')),
            )
            .onTap,
        isNotNull,
      );
      expect(
        tester
            .widget<InkWell>(
              find.byKey(const ValueKey<String>('auto_detail_source_packB')),
            )
            .onTap,
        isNull,
      );
    },
  );

  testWidgets(
    'form_a_falls_back_to_usable_source_when_preferred_incompatible',
    (tester) async {
      final catalog = _fullCatalog(<RuleAppDto>[
        _subRuleApp('packA', 0, const <String>['com.tencent.mm']),
        _subRuleApp(
          'packB',
          0,
          const <String>['com.tencent.mm'],
          scenes: <RuleSceneDto>[_versionedScene('sceneB')],
          hasVersionConstraints: true,
        ),
      ]);
      final pref = _prefs(const <String, String>{'com.tencent.mm': 'packB'});
      final match = _matchInstalled(<String, InstalledAppStatus>{
        'wechat': _installed(
          'wechat',
          versionName: '9.0.0',
          versionCode: 90000,
        ),
      });
      final rules = FakeAutoRulesGateway(
        catalog: catalog,
        match: match,
        sourcePreferences: pref,
      );
      final group = _groupByKey(
        buildAggregatedRuleApps(
          catalog: catalog,
          entries: <SubscriptionEntry>[
            _entry('packA', importedAtMs: 1000),
            _entry('packB', importedAtMs: 2000),
          ],
          sourcePreferences: pref,
          disabledKeys: const <String>{},
          match: match,
        ),
        'wechat',
      );
      expect(group.packageSlots.first.preferredPackId, 'packB');
      expect(group.packageSlots.first.effectiveSource?.packId, 'packA');
      await _pumpDetail(
        tester,
        rules: rules,
        group: group,
        installedStatus: _installed(
          'wechat',
          versionName: '9.0.0',
          versionCode: 90000,
        ),
        sourcePreferences: pref,
      );
      expect(
        find.byKey(const ValueKey<String>('auto_detail_source_fallback_note')),
        findsOneWidget,
      );
      expect(
        find.text(zh.autoRulesSourceUnavailableFallback('Rules packB')),
        findsOneWidget,
      );
      expect(
        tester
            .widget<InkWell>(
              find.byKey(const ValueKey<String>('auto_detail_source_packA')),
            )
            .onTap,
        isNotNull,
      );
      expect(
        tester
            .widget<InkWell>(
              find.byKey(const ValueKey<String>('auto_detail_source_packB')),
            )
            .onTap,
        isNull,
      );
    },
  );

  testWidgets(
    'single_source_form_a_version_incompatible_shows_status_and_recovers_on_ignore_version',
    (tester) async {
      final catalog = _fullCatalog(<RuleAppDto>[
        _subRuleApp(
          'packA',
          0,
          const <String>['com.tencent.mm'],
          scenes: <RuleSceneDto>[_versionedScene('sceneA')],
          hasVersionConstraints: true,
        ),
      ]);
      final match = _matchInstalled(<String, InstalledAppStatus>{
        'wechat': _installed(
          'wechat',
          versionName: '9.0.0',
          versionCode: 90000,
        ),
      });
      final rules = FakeAutoRulesGateway(catalog: catalog, match: match);
      final group = _groupByKey(
        buildAggregatedRuleApps(
          catalog: catalog,
          entries: <SubscriptionEntry>[_entry('packA')],
          sourcePreferences: _prefs(const <String, String>{}),
          disabledKeys: const <String>{},
          match: match,
        ),
        'wechat',
      );
      await _pumpDetail(
        tester,
        rules: rules,
        group: group,
        installedStatus: _installed(
          'wechat',
          versionName: '9.0.0',
          versionCode: 90000,
        ),
        sourcePreferences: _prefs(const <String, String>{}),
      );
      expect(
        find.byKey(const ValueKey<String>('auto_detail_empty')),
        findsNothing,
      );
      expect(
        find.text(zh.autoRulesSourceVersionIncompatibleHint),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('auto_detail_version_card')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('auto_scene_switch_sceneA')),
        findsOneWidget,
      );
      await tester.tap(
        find.byKey(const ValueKey<String>('auto_rules_ignore_version_switch')),
      );
      await tester.pumpAndSettle();
      expect(rules.writes.last.key, 'sub:packA:0');
      expect(rules.writes.last.ignoreVersion, isTrue);
      expect(find.text(zh.autoRulesSourceVersionMatched), findsOneWidget);
      expect(
        find.text(zh.autoRulesSourceVersionIncompatibleHint),
        findsNothing,
      );
    },
  );

  testWidgets(
    'disabled_key_prefix_migration_partial_state_and_canonical_overlap',
    (tester) async {
      _tallSurface(tester);
      final catalog = _fullCatalog(<RuleAppDto>[
        _subRuleApp('packW', 0, const <String>['com.tencent.mm']),
        _subRuleApp('packJ', 0, const <String>[
          'com.jingdong.app.mall',
          'com.vendor.pay',
        ]),
        _subRuleApp('packP', 0, const <String>['com.example.']),
        _subRuleApp('packX', 0, const <String>['com.other.x']),
      ]);
      final entries = <SubscriptionEntry>[
        _entry('packW'),
        _entry('packJ'),
        _entry('packP'),
        _entry('packX'),
      ];
      final match = _matchInstalled(<String, InstalledAppStatus>{
        'wechat': _installed('wechat'),
        'jd': _installed('jd'),
        'custom:com.example.': _installed('custom:com.example.'),
        'custom:com.other.x': _installed('custom:com.other.x'),
      });
      final disabled = <String>{'wechat', 'jd', 'com.example.a', 'com.other.'};
      final rules = FakeAutoRulesGateway(
        catalog: catalog,
        match: match,
        disabledKeys: disabled,
      );
      final subs = FakeAutoSubscriptionGateway()..entries = entries;
      await tester.pumpWidget(
        _app(AutoRulesPage(rulesGateway: rules, subscriptionGateway: subs)),
      );
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<Switch>(
              find.byKey(const ValueKey<String>('auto_app_switch_wechat')),
            )
            .value,
        isFalse,
      );
      expect(
        tester
            .widget<Switch>(
              find.byKey(const ValueKey<String>('auto_app_switch_jd')),
            )
            .value,
        isFalse,
      );
      expect(
        tester
            .widget<Switch>(
              find.byKey(
                const ValueKey<String>('auto_app_switch_custom:com.example.'),
              ),
            )
            .value,
        isFalse,
      );
      expect(
        tester
            .widget<Switch>(
              find.byKey(
                const ValueKey<String>('auto_app_switch_custom:com.other.x'),
              ),
            )
            .value,
        isFalse,
      );
      expect(find.text(zh.autoRulesAppPartialDisabled), findsNWidgets(2));

      await tester.tap(
        find.byKey(const ValueKey<String>('auto_app_switch_jd')),
      );
      await tester.pumpAndSettle();
      expect(rules.disabledAppKeyWrites, hasLength(1));
      expect(rules.disabledAppKeyWrites.single.keys, <String>[
        'jd',
        'com.vendor.pay',
      ]);
      expect(rules.disabledAppKeyWrites.single.enabled, isTrue);
      expect(rules.disabledKeys, isNot(contains('jd')));
      expect(
        rules.disabledKeys,
        containsAll(<String>['wechat', 'com.example.a', 'com.other.']),
      );
      expect(rules.disabledKeys, isNot(contains('com.vendor.pay')));
      expect(
        tester
            .widget<Switch>(
              find.byKey(const ValueKey<String>('auto_app_switch_jd')),
            )
            .value,
        isTrue,
      );

      final partialGroup = _groupByKey(
        buildAggregatedRuleApps(
          catalog: catalog,
          entries: entries,
          sourcePreferences: _prefs(const <String, String>{}),
          disabledKeys: disabled,
          match: match,
        ),
        'jd',
      );
      final partialRules = FakeAutoRulesGateway(
        catalog: catalog,
        match: match,
        disabledKeys: disabled,
      );
      await _pumpDetail(
        tester,
        rules: partialRules,
        group: partialGroup,
        installedStatus: _installed('jd'),
        sourcePreferences: _prefs(const <String, String>{}),
        disabledKeys: disabled,
      );
      expect(
        find.byKey(const ValueKey<String>('auto_detail_partial_disabled_hint')),
        findsOneWidget,
      );
      expect(find.text(zh.autoRulesPartialDisabledDetail), findsOneWidget);
    },
  );

  testWidgets(
    'third_party_exact_package_switch_writes_exact_key_without_touching_siblings',
    (tester) async {
      _tallSurface(tester);
      final catalog = _fullCatalog(<RuleAppDto>[
        _subRuleApp(
          'vendor',
          0,
          const <String>['com.example.pay'],
          activeModes: const <RuleModeDto>[
            RuleModeDto.a11Y,
            RuleModeDto.notice,
            RuleModeDto.ocr,
          ],
        ),
        _subRuleApp('vendor2', 0, const <String>['com.example.other']),
      ]);
      final match = _matchInstalled(<String, InstalledAppStatus>{
        'custom:com.example.pay': _installed('custom:com.example.pay'),
        'custom:com.example.other': _installed('custom:com.example.other'),
      });
      final rules = FakeAutoRulesGateway(catalog: catalog, match: match);
      final subs = FakeAutoSubscriptionGateway()
        ..entries = <SubscriptionEntry>[
          _entry('vendor', appNames: const <String?>['Example Pay']),
          _entry('vendor2', appNames: const <String?>['Example Other']),
        ];
      await tester.pumpWidget(
        _app(AutoRulesPage(rulesGateway: rules, subscriptionGateway: subs)),
      );
      await tester.pumpAndSettle();

      const paySwitch = ValueKey<String>(
        'auto_app_switch_custom:com.example.pay',
      );
      const otherSwitch = ValueKey<String>(
        'auto_app_switch_custom:com.example.other',
      );
      expect(tester.widget<Switch>(find.byKey(paySwitch)).value, isTrue);
      expect(tester.widget<Switch>(find.byKey(otherSwitch)).value, isTrue);

      await tester.tap(find.byKey(paySwitch));
      await tester.pumpAndSettle();
      expect(rules.disabledAppKeyWrites, hasLength(1));
      expect(rules.disabledAppKeyWrites.single.keys, <String>[
        'com.example.pay',
      ]);
      expect(rules.disabledAppKeyWrites.single.enabled, isFalse);
      expect(rules.disabledKeys, contains('com.example.pay'));
      expect(tester.widget<Switch>(find.byKey(paySwitch)).value, isFalse);
      expect(
        tester.widget<Switch>(find.byKey(otherSwitch)).value,
        isTrue,
        reason: '精确第三方包禁用不得影响同前缀兄弟包',
      );

      await tester.tap(find.byKey(paySwitch));
      await tester.pumpAndSettle();
      expect(rules.disabledAppKeyWrites, hasLength(2));
      expect(rules.disabledAppKeyWrites.last.keys, <String>['com.example.pay']);
      expect(rules.disabledAppKeyWrites.last.enabled, isTrue);
      expect(rules.disabledKeys, isNot(contains('com.example.pay')));
      expect(tester.widget<Switch>(find.byKey(paySwitch)).value, isTrue);
    },
  );

  testWidgets('v1_exact_vs_canonical_prefix_and_shadowing_valid_and_stale', (
    tester,
  ) async {
    final catalog = _fullCatalog(<RuleAppDto>[
      _subRuleApp('packA', 0, const <String>['com.sankuai.meituan']),
      _subRuleApp('packB', 0, const <String>['com.sankuai.meituan']),
      _subRuleApp('packDeleted', 0, const <String>['com.sankuai.meituan']),
    ]);
    final pref = _prefs(const <String, String>{
      'com.sankuai.meituan': 'packA',
      'com.sankuai.': 'packB',
      'com.sankuai.meituan.': 'packDeleted',
    });
    final match = _matchInstalled(<String, InstalledAppStatus>{
      'meituan': _installed('meituan'),
    });
    final entries = <SubscriptionEntry>[
      _entry('packA', importedAtMs: 1000),
      _entry('packB', importedAtMs: 2000),
      _entry('packDeleted', importedAtMs: 3000, enabled: false),
    ];
    final rules = FakeAutoRulesGateway(
      catalog: catalog,
      match: match,
      sourcePreferences: pref,
    );
    final group = _groupByKey(
      buildAggregatedRuleApps(
        catalog: catalog,
        entries: entries,
        sourcePreferences: pref,
        disabledKeys: const <String>{},
        match: match,
      ),
      'meituan',
    );
    final exactSlot = group.packageSlots.firstWhere(
      (PackageSlot slot) => slot.pkgSpec == 'com.sankuai.meituan',
    );
    expect(exactSlot.preferredPackId, 'packA');
    final prefixSlot = group.packageSlots.firstWhere(
      (PackageSlot slot) => slot.pkgSpec == 'com.sankuai.',
    );
    expect(prefixSlot.preferredPackId, 'packB');
    expect(prefixSlot.shadowedMoreSpecificPrefs, <String>[
      'com.sankuai.meituan',
      'com.sankuai.meituan.',
    ]);
    await _pumpDetail(
      tester,
      rules: rules,
      group: group,
      installedStatus: _installed('meituan'),
      sourcePreferences: pref,
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_detail_client_tab_com.sankuai.')),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('auto_detail_shadowing_hint')),
      findsOneWidget,
    );
    expect(
      find.text(
        zh.autoRulesSourceShadowedValid(zh.autoClientMeituan, 'Rules packA'),
      ),
      findsOneWidget,
    );
    expect(
      find.text(
        zh.autoRulesSourceShadowedStale(
          zh.autoClientOtherApps(zh.autoAppMeituan),
        ),
      ),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_detail_clear_shadowing_btn')),
      findsOneWidget,
    );
    expect(find.text(zh.autoRulesClearShadowing), findsOneWidget);
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_detail_clear_shadowing_btn')),
    );
    await tester.pumpAndSettle();
    expect(
      rules.sourcePreferenceWrites.map(
        (({String pkgKey, String? packId}) w) => w.pkgKey,
      ),
      <String>['com.sankuai.meituan', 'com.sankuai.meituan.'],
    );
    expect(
      rules.sourcePreferenceWrites.every(
        (({String pkgKey, String? packId}) w) => w.packId == null,
      ),
      isTrue,
    );
    expect(
      rules.sourcePreferenceWrites.any(
        (({String pkgKey, String? packId}) w) => w.pkgKey == 'com.sankuai.',
      ),
      isFalse,
    );
    expect(
      rules.sourcePreferences.preferred.map((item) => item.pkgKey),
      <String>['com.sankuai.'],
    );
  });

  testWidgets('source_switch_overrides_sharing_and_isolation', (tester) async {
    final catalog = _fullCatalog(<RuleAppDto>[
      _subRuleApp(
        'packA',
        0,
        const <String>['com.tencent.mm'],
        scenes: <RuleSceneDto>[
          sceneDto(id: 'shared', name: '共享场景', source: 'subscription'),
        ],
        hasVersionConstraints: true,
        versionGroups: <RuleVersionGroupDto>[
          versionGroupDto(
            id: _groupAId,
            kind: 'names',
            namesAny: const <String>['8.0.5'],
          ),
        ],
      ),
      _subRuleApp(
        'packB',
        0,
        const <String>['com.tencent.mm'],
        scenes: <RuleSceneDto>[
          sceneDto(id: 'shared', name: '共享场景', source: 'subscription'),
        ],
        hasVersionConstraints: true,
        versionGroups: <RuleVersionGroupDto>[
          versionGroupDto(
            id: _groupAId,
            kind: 'names',
            namesAny: const <String>['8.0.5'],
          ),
        ],
      ),
    ]);
    final match = _matchInstalled(<String, InstalledAppStatus>{
      'wechat': _installed('wechat', versionName: '8.0.5', versionCode: 80005),
    });
    final rules = FakeAutoRulesGateway(catalog: catalog, match: match);
    final group = _groupByKey(
      buildAggregatedRuleApps(
        catalog: catalog,
        entries: <SubscriptionEntry>[
          _entry('packA', importedAtMs: 1000),
          _entry('packB', importedAtMs: 2000),
        ],
        sourcePreferences: _prefs(const <String, String>{}),
        disabledKeys: const <String>{},
        match: match,
      ),
      'wechat',
    );
    await _pumpDetail(
      tester,
      rules: rules,
      group: group,
      installedStatus: _installed(
        'wechat',
        versionName: '8.0.5',
        versionCode: 80005,
      ),
      sourcePreferences: _prefs(const <String, String>{}),
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_detail_source_packB')),
    );
    await tester.pumpAndSettle();
    expect(rules.sourcePreferenceWrites.last.packId, 'packB');
    final sharedSwitch = find.byKey(
      const ValueKey<String>('auto_scene_switch_shared'),
    );
    expect(sharedSwitch, findsOneWidget);
    expect(tester.widget<Switch>(sharedSwitch).value, isTrue);
    await tester.tap(sharedSwitch);
    await tester.pumpAndSettle();
    expect(rules.writes.last.key, 'sub:packB:0');
    expect(rules.writes.last.scenes['shared']?.enabled, isFalse);
    RuleAppDto appOf(String key) =>
        rules.catalog.apps.firstWhere((RuleAppDto app) => app.key == key);
    expect(appOf('sub:packA:0').scenes.single.enabled, isFalse);
    expect(appOf('sub:packB:0').scenes.single.enabled, isFalse);

    await tester.tap(
      find.byKey(const ValueKey<String>('auto_detail_source_packA')),
    );
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<Switch>(
            find.byKey(const ValueKey<String>('auto_scene_switch_shared')),
          )
          .value,
      isFalse,
    );
    await tester.tap(
      find.byKey(ValueKey<String>('auto_rules_version_group_$_groupAId')),
    );
    await tester.pumpAndSettle();
    expect(rules.writes.last.key, 'sub:packA:0');
    expect(rules.writes.last.versionGroup, _groupAId);
    expect(appOf('sub:packA:0').selectedVersionGroup, _groupAId);
    expect(appOf('sub:packB:0').selectedVersionGroup, isNull);

    await tester.tap(
      find.byKey(const ValueKey<String>('auto_rules_ignore_version_switch')),
    );
    await tester.pumpAndSettle();
    expect(rules.writes.last.key, 'sub:packA:0');
    expect(rules.writes.last.ignoreVersion, isTrue);
    expect(appOf('sub:packA:0').ignoreVersion, isTrue);
    expect(appOf('sub:packB:0').ignoreVersion, isTrue);
  });

  testWidgets('form_b_two_sources_shows_q1_fallback_note', (tester) async {
    final catalog = _fullCatalog(<RuleAppDto>[
      _subRuleApp('packA', 0, const <String>[
        'com.jingdong.app.mall',
        'com.jd.jrapp',
      ]),
      _subRuleApp('packB', 0, const <String>[
        'com.jingdong.app.mall',
        'com.jd.waimai',
      ]),
    ]);
    final match = _matchInstalled(<String, InstalledAppStatus>{
      'jd': _installed('jd'),
    });
    final rules = FakeAutoRulesGateway(catalog: catalog, match: match);
    final group = _groupByKey(
      buildAggregatedRuleApps(
        catalog: catalog,
        entries: <SubscriptionEntry>[
          _entry('packA', importedAtMs: 1000),
          _entry('packB', importedAtMs: 2000),
        ],
        sourcePreferences: _prefs(const <String, String>{}),
        disabledKeys: const <String>{},
        match: match,
      ),
      'jd',
    );
    await _pumpDetail(
      tester,
      rules: rules,
      group: group,
      installedStatus: _installed('jd'),
      sourcePreferences: _prefs(const <String, String>{}),
    );
    expect(
      find.byKey(const ValueKey<String>('auto_detail_priority_fallback_note')),
      findsOneWidget,
    );
    expect(find.text(zh.autoRulesPriorityFallbackNote), findsOneWidget);
  });

  testWidgets('search_filters_aggregated_apps_and_empty_state', (tester) async {
    _tallSurface(tester);
    final rules = FakeAutoRulesGateway(
      catalog: _fullCatalog(<RuleAppDto>[
        _subRuleApp('vendor', 0, const <String>['com.vendor.pay']),
      ]),
      match: _matchInstalled(<String, InstalledAppStatus>{
        'wechat': _installed('wechat'),
        'custom:com.vendor.pay': _installed('custom:com.vendor.pay'),
      }),
    );
    final subs = FakeAutoSubscriptionGateway()
      ..entries = <SubscriptionEntry>[
        _entry('vendor', appNames: const <String?>['VendorPay']),
      ];
    await tester.pumpWidget(
      _app(AutoRulesPage(rulesGateway: rules, subscriptionGateway: subs)),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_rules_search_btn')),
    );
    await tester.pumpAndSettle();
    final field = find.byKey(const ValueKey<String>('auto_rules_search_field'));
    expect(field, findsOneWidget);
    await tester.enterText(field, 'VendorPay');
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('auto_rule_app_custom:com.vendor.pay')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_rule_app_wechat')),
      findsNothing,
    );
    await tester.enterText(field, 'com.vendor.pay');
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('auto_rule_app_custom:com.vendor.pay')),
      findsOneWidget,
    );
    await tester.enterText(field, '账单');
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('auto_rule_app_custom:com.vendor.pay')),
      findsOneWidget,
    );
    await tester.enterText(field, 'no-such-app-xyz');
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('auto_rules_search_empty')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_rule_app_custom:com.vendor.pay')),
      findsNothing,
    );
  });

  testWidgets('narrow_320_and_2x_with_bottom_nav_no_overflow', (tester) async {
    _smallSurface(tester);
    final rules = FakeAutoRulesGateway(
      catalog: _fullCatalog(<RuleAppDto>[
        _subRuleApp('vendor', 0, const <String>['com.vendor.pay']),
        _subRuleApp('wechatPack', 0, const <String>['com.tencent.mm']),
      ]),
      match: _matchInstalled(<String, InstalledAppStatus>{
        'wechat': _installed('wechat', versionName: '8.0.50', versionCode: 100),
        'custom:com.vendor.pay': _installed('custom:com.vendor.pay'),
      }),
    );
    final subs = FakeAutoSubscriptionGateway()
      ..entries = <SubscriptionEntry>[
        _entry('vendor', appNames: const <String?>['一个非常非常非常非常非常长的第三方应用名称']),
        _entry('wechatPack', importedAtMs: 2000),
      ];
    await tester.pumpWidget(
      _app(
        AutoRulesPage(rulesGateway: rules, subscriptionGateway: subs),
        textScale: 2.0,
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.byType(NavigationBar), findsOneWidget);
    await tester.ensureVisible(
      find.byKey(const ValueKey<String>('auto_rule_app_wechat')),
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_rule_app_wechat')),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(
      find.byKey(const ValueKey<String>('auto_detail_header')),
      findsOneWidget,
    );
    Navigator.of(tester.element(find.byType(AutoRuleDetailPage))).pop();
    await tester.pumpAndSettle();

    await tester.tap(
      find.byKey(const ValueKey<String>('auto_rules_tab_subscriptions')),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.byType(NavigationBar), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('auto_sub_check_btn_file-vendor')),
      findsOneWidget,
    );
    expect(find.byTooltip(zh.rulesOfficialCheckUpdate), findsWidgets);
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_row_file-vendor')),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(
      find.byKey(const ValueKey<String>('auto_sub_detail_header')),
      findsOneWidget,
    );
    await tester.drag(find.byType(ListView).last, const Offset(0, -1200));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
  testWidgets('应用页签：加载失败可重试；检测失败全归未检测并显示横幅', (tester) async {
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
    expect(rules.iconCalls, hasLength(1));
    expect(rules.iconCalls.single.forceRefresh, isFalse);

    rules.catalog = catalogDto(const <RuleAppDto>[]);
    rules.match = const InstalledMatchResult();
    final loadsBefore = rules.loadCalls;
    final refreshState = tester.state<RefreshIndicatorState>(
      find.byType(RefreshIndicator).first,
    );
    // ignore: unawaited_futures
    refreshState.show();
    await tester.pumpAndSettle();
    expect(rules.loadCalls, loadsBefore + 1);
    expect(rules.forceRefreshCalls.length, greaterThanOrEqualTo(2));
    expect(rules.forceRefreshCalls.last, isTrue);
    expect(rules.iconCalls.last.forceRefresh, isTrue);
    expect(
      find.byKey(const ValueKey<String>('auto_rules_no_active_banner')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_rules_undetected_hint')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_rule_app_wechat')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_rule_app_pdd')),
      findsNothing,
    );
  });

  testWidgets('详情页：场景方式开关、至少保留一种与覆盖写入失败提示', (tester) async {
    final app = _subRuleApp(
      'packA',
      0,
      const <String>['com.tencent.mm'],
      hasVersionConstraints: true,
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
    final catalog = _fullCatalog(<RuleAppDto>[app]);
    final match = _matchInstalled(<String, InstalledAppStatus>{
      'wechat': _installed('wechat', versionName: '8.0.50', versionCode: 100),
    });
    final rules = FakeAutoRulesGateway(catalog: catalog, match: match);
    final group = _groupByKey(
      buildAggregatedRuleApps(
        catalog: catalog,
        entries: <SubscriptionEntry>[_entry('packA')],
        sourcePreferences: _prefs(const <String, String>{}),
        disabledKeys: const <String>{},
        match: match,
      ),
      'wechat',
    );
    await _pumpDetail(
      tester,
      rules: rules,
      group: group,
      installedStatus: _installed(
        'wechat',
        versionName: '8.0.50',
        versionCode: 100,
      ),
      sourcePreferences: _prefs(const <String, String>{}),
    );

    expect(find.text(zh.autoSceneWechatPaySuccess), findsOneWidget);
    expect(find.text(zh.autoSceneWechatBillDetail), findsOneWidget);
    expect(find.text(zh.autoRulesAliases('账单, 明细')), findsOneWidget);
    expect(
      find.text(zh.autoRulesVersionLine('wechat.ocr.pay_detail', '8.0.*')),
      findsOneWidget,
    );
    expect(
      find.text(zh.autoRulesIgnoreVersionHint('8.0.*, 8.1.*', '8.0.50')),
      findsOneWidget,
    );

    await tester.tap(
      find.byKey(const ValueKey<String>('auto_rules_ignore_version_switch')),
    );
    await tester.pumpAndSettle();
    expect(rules.writes, hasLength(1));
    expect(rules.writes.last.key, 'sub:packA:0');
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
    final lastMode = find.byKey(
      const ValueKey<String>('auto_scene_mode_wechat.pay_success_a11y'),
    );
    expect(tester.widget<InkWell>(lastMode).onTap, isNull);
    expect(
      find.descendant(
        of: lastMode,
        matching: find.byKey(
          const ValueKey<String>(
            'auto_scene_mode_check_wechat.pay_success_a11y',
          ),
        ),
      ),
      findsOneWidget,
    );
    expect(find.byType(Checkbox), findsNothing);
    expect(rules.writes, hasLength(2));

    await tester.tap(
      find.byKey(
        const ValueKey<String>('auto_scene_switch_wechat.bill_detail'),
      ),
    );
    await tester.pumpAndSettle();
    expect(rules.writes, hasLength(3));
    expect(rules.writes.last.scenes['wechat.bill_detail']!.enabled, isFalse);
    final disabledMode = find.byKey(
      const ValueKey<String>('auto_scene_mode_wechat.bill_detail_a11y'),
    );
    expect(tester.widget<InkWell>(disabledMode).onTap, isNull);
    expect(
      find.descendant(
        of: disabledMode,
        matching: find.byKey(
          const ValueKey<String>(
            'auto_scene_mode_check_wechat.bill_detail_a11y',
          ),
        ),
      ),
      findsOneWidget,
    );
    expect(find.byType(Checkbox), findsNothing);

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

  testWidgets('详情页：版本卡隐藏、忽略版本三态提示与未知版本提示', (tester) async {
    final hiddenCatalog = _fullCatalog(<RuleAppDto>[
      _subRuleApp('packHidden', 0, const <String>['com.tencent.mm']),
    ]);
    final hiddenMatch = _matchInstalled(<String, InstalledAppStatus>{
      'wechat': _installed('wechat'),
    });
    final hiddenRules = FakeAutoRulesGateway(
      catalog: hiddenCatalog,
      match: hiddenMatch,
    );
    final hiddenGroup = _groupByKey(
      buildAggregatedRuleApps(
        catalog: hiddenCatalog,
        entries: <SubscriptionEntry>[_entry('packHidden')],
        sourcePreferences: _prefs(const <String, String>{}),
        disabledKeys: const <String>{},
        match: hiddenMatch,
      ),
      'wechat',
    );
    await _pumpDetail(
      tester,
      rules: hiddenRules,
      group: hiddenGroup,
      installedStatus: _installed('wechat'),
      sourcePreferences: _prefs(const <String, String>{}),
    );
    expect(
      find.byKey(const ValueKey<String>('auto_detail_version_card')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_rules_ignore_version_switch')),
      findsNothing,
    );

    final noneCatalog = _fullCatalog(<RuleAppDto>[
      _subRuleApp(
        'packNone',
        0,
        const <String>['com.tencent.mm'],
        hasVersionConstraints: false,
        versionGroups: <RuleVersionGroupDto>[
          versionGroupDto(
            id: _groupAId,
            kind: 'names',
            namesAny: const <String>['8.0.5'],
          ),
          versionGroupDto(id: _groupBId, kind: 'prefix', prefix: '8.0.'),
        ],
      ),
    ]);
    final noneMatch = _matchInstalled(<String, InstalledAppStatus>{
      'wechat': _installed('wechat'),
    });
    final noneRules = FakeAutoRulesGateway(
      catalog: noneCatalog,
      match: noneMatch,
    );
    final noneGroup = _groupByKey(
      buildAggregatedRuleApps(
        catalog: noneCatalog,
        entries: <SubscriptionEntry>[_entry('packNone')],
        sourcePreferences: _prefs(const <String, String>{}),
        disabledKeys: const <String>{},
        match: noneMatch,
      ),
      'wechat',
    );
    await _pumpDetail(
      tester,
      rules: noneRules,
      group: noneGroup,
      installedStatus: _installed('wechat'),
      sourcePreferences: _prefs(const <String, String>{}),
    );
    expect(
      find.byKey(const ValueKey<String>('auto_detail_version_card')),
      findsOneWidget,
    );
    expect(find.text(zh.autoRulesIgnoreVersionHintNone), findsOneWidget);
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_rules_ignore_version_switch')),
    );
    await tester.pumpAndSettle();
    expect(noneRules.writes, hasLength(1));
    expect(noneRules.writes.last.key, 'sub:packNone:0');
    expect(noneRules.writes.last.ignoreVersion, isTrue);
    expect(find.text(zh.autoRulesIgnoreVersionHintNone), findsOneWidget);

    final constrainedApp = _subRuleApp(
      'packA',
      0,
      const <String>['com.tencent.mm'],
      hasVersionConstraints: true,
      scenes: <RuleSceneDto>[
        sceneDto(
          id: 'packA.pay',
          name: '支付',
          source: 'subscription',
          versions: <RuleVersionDto>[
            versionDto(
              ruleId: 'r1',
              mode: RuleModeDto.a11Y,
              kind: 'prefix',
              prefix: '8.0.',
              summaryKey: 'ruleVersionPrefix',
              summaryArg: '8.0.',
            ),
          ],
        ),
      ],
    );
    final wechatCatalog = _fullCatalog(<RuleAppDto>[constrainedApp]);
    final knownMatch = _matchInstalled(<String, InstalledAppStatus>{
      'wechat': _installed('wechat', versionName: '8.0.50', versionCode: 100),
    });
    final knownRules = FakeAutoRulesGateway(
      catalog: wechatCatalog,
      match: knownMatch,
    );
    final knownGroup = _groupByKey(
      buildAggregatedRuleApps(
        catalog: wechatCatalog,
        entries: <SubscriptionEntry>[_entry('packA')],
        sourcePreferences: _prefs(const <String, String>{}),
        disabledKeys: const <String>{},
        match: knownMatch,
      ),
      'wechat',
    );
    await _pumpDetail(
      tester,
      rules: knownRules,
      group: knownGroup,
      installedStatus: _installed(
        'wechat',
        versionName: '8.0.50',
        versionCode: 100,
      ),
      sourcePreferences: _prefs(const <String, String>{}),
    );
    expect(
      find.text(zh.autoRulesIgnoreVersionHint('8.0.*', '8.0.50')),
      findsOneWidget,
    );
    expect(
      find.byKey(
        const ValueKey<String>('auto_rules_version_group_unknown_hint'),
      ),
      findsNothing,
    );

    await _pumpDetail(
      tester,
      rules: knownRules,
      group: knownGroup,
      installedStatus: _installed('wechat'),
      sourcePreferences: _prefs(const <String, String>{}),
    );
    expect(
      find.text(zh.autoRulesIgnoreVersionHintUnknown('8.0.*')),
      findsOneWidget,
    );
    expect(
      find.byKey(
        const ValueKey<String>('auto_rules_version_group_unknown_hint'),
      ),
      findsOneWidget,
    );
    expect(find.text(zh.autoRulesVersionGroupUnknownHint), findsOneWidget);

    await _pumpDetail(
      tester,
      rules: knownRules,
      group: knownGroup,
      installed: false,
      sourcePreferences: _prefs(const <String, String>{}),
    );
    expect(
      find.byKey(
        const ValueKey<String>('auto_rules_version_group_unknown_hint'),
      ),
      findsNothing,
    );
  });

  testWidgets('详情页：版本组选择/自动清除/ignore 禁用/fallback 与 stale orphan', (
    tester,
  ) async {
    _tallSurface(tester);
    const namesId = _groupAId;
    const prefixId = _groupBId;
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
    }) => _subRuleApp(
      'packA',
      0,
      const <String>['com.tencent.mm'],
      hasVersionConstraints: true,
      ignoreVersion: ignore,
      versionGroups: versionGroups,
      selectedVersionGroup: selected,
      versionGroupFallback: fallback,
    );
    FakeAutoRulesGateway gatewayFor(RuleAppDto app) =>
        FakeAutoRulesGateway(catalog: _fullCatalog(<RuleAppDto>[app]));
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
      final status =
          installed ??
          _installed('wechat', versionName: '8.0.50', versionCode: 100);
      final match = _matchInstalled(<String, InstalledAppStatus>{
        'wechat': status,
      });
      final group = _groupByKey(
        buildAggregatedRuleApps(
          catalog: gateway.catalog,
          entries: <SubscriptionEntry>[_entry('packA')],
          sourcePreferences: _prefs(const <String, String>{}),
          disabledKeys: const <String>{},
          match: match,
        ),
        'wechat',
      );
      await _pumpDetail(
        tester,
        rules: gateway,
        group: group,
        installedStatus: status,
        sourcePreferences: _prefs(const <String, String>{}),
      );
    }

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

    await tester.tap(find.byKey(prefixKey));
    await tester.pumpAndSettle();
    expect(rules.writes, hasLength(1));
    expect(rules.writes.last.key, 'sub:packA:0');
    expect(rules.writes.last.ignoreVersion, isFalse);
    expect(rules.writes.last.versionGroup, prefixId);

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

    await tester.tap(find.byKey(autoKey));
    await tester.pumpAndSettle();
    expect(rules.writes, hasLength(3));
    expect(rules.writes.last.versionGroup, 'auto');
    expect(rules.writes.last.ignoreVersion, isTrue);
    expect(find.byKey(ignoreNoteKey), findsOneWidget);
    expect(tester.widget<InkWell>(find.byKey(autoKey)).onTap, isNull);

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
  });

  testWidgets('总开关写入失败：列表与详情均提示 autoActionFailed 且保持原状态', (tester) async {
    _tallSurface(tester);
    final catalog = _fullCatalog(<RuleAppDto>[
      _subRuleApp('packA', 0, const <String>['com.tencent.mm']),
    ]);
    final match = _matchInstalled(<String, InstalledAppStatus>{
      'wechat': _installed('wechat'),
    });
    final rules = FakeAutoRulesGateway(catalog: catalog, match: match)
      ..disabledAppKeysWriteError = StateError('failed');
    final subs = FakeAutoSubscriptionGateway()
      ..entries = <SubscriptionEntry>[_entry('packA')];
    await tester.pumpWidget(
      _app(AutoRulesPage(rulesGateway: rules, subscriptionGateway: subs)),
    );
    await tester.pumpAndSettle();
    final listSwitch = find.byKey(
      const ValueKey<String>('auto_app_switch_wechat'),
    );
    expect(tester.widget<Switch>(listSwitch).value, isTrue);
    await tester.tap(listSwitch);
    await tester.pumpAndSettle();
    expect(find.text(zh.autoActionFailed), findsOneWidget);
    expect(tester.widget<Switch>(listSwitch).value, isTrue);
    expect(rules.disabledAppKeyWrites, hasLength(1));

    final group = _groupByKey(
      buildAggregatedRuleApps(
        catalog: catalog,
        entries: <SubscriptionEntry>[_entry('packA')],
        sourcePreferences: _prefs(const <String, String>{}),
        disabledKeys: const <String>{},
        match: match,
      ),
      'wechat',
    );
    final detailRules = FakeAutoRulesGateway(catalog: catalog, match: match)
      ..disabledAppKeysWriteError = StateError('failed');
    await _pumpDetail(
      tester,
      rules: detailRules,
      group: group,
      installedStatus: _installed('wechat'),
      sourcePreferences: _prefs(const <String, String>{}),
    );
    final detailSwitch = find.byKey(
      const ValueKey<String>('auto_detail_app_switch'),
    );
    expect(tester.widget<Switch>(detailSwitch).value, isTrue);
    await tester.tap(detailSwitch);
    await tester.pumpAndSettle();
    expect(find.text(zh.autoActionFailed), findsOneWidget);
    expect(tester.widget<Switch>(detailSwitch).value, isTrue);
    expect(detailRules.disabledAppKeyWrites, hasLength(1));
    expect(
      find.byKey(const ValueKey<String>('auto_detail_disabled_hint')),
      findsNothing,
    );
  });

  testWidgets('详情页：来源偏好写入失败提示并保持原选择', (tester) async {
    final catalog = _fullCatalog(<RuleAppDto>[
      _subRuleApp('packA', 0, const <String>['com.tencent.mm']),
      _subRuleApp('packB', 0, const <String>['com.tencent.mm']),
    ]);
    final match = _matchInstalled(<String, InstalledAppStatus>{
      'wechat': _installed('wechat'),
    });
    final rules = FakeAutoRulesGateway(
      catalog: catalog,
      match: match,
      sourcePreferences: _prefs(const <String, String>{}),
    )..sourcePreferenceWriteError = const AutoSubException('invalid_pkg_key');
    final group = _groupByKey(
      buildAggregatedRuleApps(
        catalog: catalog,
        entries: <SubscriptionEntry>[
          _entry('packA', importedAtMs: 1000),
          _entry('packB', importedAtMs: 2000),
        ],
        sourcePreferences: _prefs(const <String, String>{}),
        disabledKeys: const <String>{},
        match: match,
      ),
      'wechat',
    );
    await _pumpDetail(
      tester,
      rules: rules,
      group: group,
      installedStatus: _installed('wechat'),
      sourcePreferences: _prefs(const <String, String>{}),
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_detail_source_packA')),
    );
    await tester.pumpAndSettle();
    expect(find.text(zh.autoRulesSourceWriteFailed), findsOneWidget);
    expect(rules.sourcePreferences.preferred, isEmpty);
    expect(rules.sourcePreferenceWrites, hasLength(1));
  });

  testWidgets('详情页：来源偏好多槽写入失败逆序回滚', (tester) async {
    final catalog = _fullCatalog(<RuleAppDto>[
      _subRuleApp('packA', 0, const <String>[
        'com.jingdong.app.mall',
        'com.jd.jrapp',
        'com.jd.waimai',
      ]),
      _subRuleApp('packB', 0, const <String>[
        'com.jingdong.app.mall',
        'com.jd.jrapp',
        'com.jd.waimai',
      ]),
    ]);
    final match = _matchInstalled(<String, InstalledAppStatus>{
      'jd': _installed('jd'),
    });
    final rules = FakeAutoRulesGateway(
      catalog: catalog,
      match: match,
      sourcePreferences: _prefs(const <String, String>{}),
    );
    final prefs = <String, String>{};
    var calls = 0;
    rules.onSetSourcePreference = (String pkgKey, String? packId) async {
      calls++;
      if (calls == 3) throw const AutoSubException('storage_error');
      if (packId == null) {
        prefs.remove(pkgKey);
      } else {
        prefs[pkgKey] = packId;
      }
      return RuleSourcePreferenceDto(
        preferred: <RuleSourcePreferenceItemDto>[
          for (final item in prefs.entries)
            RuleSourcePreferenceItemDto(pkgKey: item.key, packId: item.value),
        ],
        warnings: const <String>[],
      );
    };
    final entries = <SubscriptionEntry>[
      _entry('packA', importedAtMs: 1000),
      _entry('packB', importedAtMs: 2000),
    ];
    final group = _groupByKey(
      buildAggregatedRuleApps(
        catalog: catalog,
        entries: entries,
        sourcePreferences: _prefs(const <String, String>{}),
        disabledKeys: const <String>{},
        match: match,
      ),
      'jd',
    );
    expect(group.packageSlots.map((PackageSlot slot) => slot.pkgSpec), <String>[
      'com.jingdong.app.mall',
      'com.jd.jrapp',
      'com.jd.waimai',
    ]);
    await _pumpDetail(
      tester,
      rules: rules,
      group: group,
      installedStatus: _installed('jd'),
      sourcePreferences: _prefs(const <String, String>{}),
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_detail_source_packA')),
    );
    await tester.pumpAndSettle();
    expect(find.text(zh.autoRulesSourceWriteFailed), findsOneWidget);
    expect(rules.sourcePreferenceWrites, <({String pkgKey, String? packId})>[
      (pkgKey: 'com.jingdong.app.mall', packId: 'packA'),
      (pkgKey: 'com.jd.jrapp', packId: 'packA'),
      (pkgKey: 'com.jd.waimai', packId: 'packA'),
      (pkgKey: 'com.jd.jrapp', packId: null),
      (pkgKey: 'com.jingdong.app.mall', packId: null),
    ]);
    expect(rules.sourcePreferences.preferred, isEmpty);
    expect(prefs, isEmpty);
  });

  testWidgets('详情页：来源偏好损坏告警与未知失效来源通用名', (tester) async {
    final catalog = _fullCatalog(<RuleAppDto>[
      _subRuleApp('packA', 0, const <String>['com.tencent.mm']),
      _subRuleApp('packB', 0, const <String>['com.tencent.mm']),
    ]);
    final entries = <SubscriptionEntry>[
      _entry('packA', importedAtMs: 1000),
      _entry('packB', importedAtMs: 2000),
    ];
    final pref = _prefs(
      const <String, String>{'com.tencent.mm': 'pack.deleted'},
      warnings: const <String>['source_priority_invalid_json'],
    );
    final match = _matchInstalled(<String, InstalledAppStatus>{
      'wechat': _installed('wechat'),
    });
    final rules = FakeAutoRulesGateway(
      catalog: catalog,
      match: match,
      sourcePreferences: pref,
    );
    final group = _groupByKey(
      buildAggregatedRuleApps(
        catalog: catalog,
        entries: entries,
        sourcePreferences: pref,
        disabledKeys: const <String>{},
        match: match,
      ),
      'wechat',
    );
    await _pumpDetail(
      tester,
      rules: rules,
      group: group,
      installedStatus: _installed('wechat'),
      sourcePreferences: pref,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_rules_source_warning')),
      findsOneWidget,
    );
    expect(find.text(zh.autoRulesSourceWarning), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('auto_detail_source_fallback_note')),
      findsOneWidget,
    );
    expect(find.text(zh.autoRulesSourceUnavailableUnknown), findsOneWidget);
    expect(find.textContaining('pack.deleted'), findsNothing);
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_detail_source_auto')),
    );
    await tester.pumpAndSettle();
    expect(rules.sourcePreferences.preferred, isEmpty);
    expect(
      find.byKey(const ValueKey<String>('auto_detail_source_fallback_note')),
      findsNothing,
    );
  });

  testWidgets('详情页：单来源 Form A 残留偏好失效显示回退说明且不泄露 packId', (tester) async {
    final catalog = _fullCatalog(<RuleAppDto>[
      _subRuleApp('packA', 0, const <String>['com.tencent.mm']),
      _subRuleApp('packB', 0, const <String>['com.tencent.mm']),
    ]);
    final match = _matchInstalled(<String, InstalledAppStatus>{
      'wechat': _installed('wechat'),
    });
    final pref = _prefs(const <String, String>{
      'com.tencent.mm': 'pack.deleted',
    });
    final rules = FakeAutoRulesGateway(
      catalog: catalog,
      match: match,
      sourcePreferences: pref,
    );
    final group = _groupByKey(
      buildAggregatedRuleApps(
        catalog: catalog,
        entries: <SubscriptionEntry>[_entry('packA')],
        sourcePreferences: pref,
        disabledKeys: const <String>{},
        match: match,
      ),
      'wechat',
    );
    expect(group.activeSources, hasLength(1));
    await _pumpDetail(
      tester,
      rules: rules,
      group: group,
      installedStatus: _installed('wechat'),
      sourcePreferences: pref,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_detail_source_fallback_note')),
      findsOneWidget,
    );
    expect(find.text(zh.autoRulesSourceUnavailableUnknown), findsOneWidget);
    expect(find.textContaining('pack.deleted'), findsNothing);
    expect(
      find.byKey(const ValueKey<String>('auto_detail_priority_fallback_note')),
      findsNothing,
    );

    final disabledPref = _prefs(const <String, String>{
      'com.tencent.mm': 'packB',
    });
    final disabledEntries = <SubscriptionEntry>[
      _entry('packA', importedAtMs: 1000),
      _entry('packB', importedAtMs: 2000, enabled: false),
    ];
    final disabledRules = FakeAutoRulesGateway(
      catalog: catalog,
      match: match,
      sourcePreferences: disabledPref,
    );
    final disabledGroup = _groupByKey(
      buildAggregatedRuleApps(
        catalog: catalog,
        entries: disabledEntries,
        sourcePreferences: disabledPref,
        disabledKeys: const <String>{},
        match: match,
      ),
      'wechat',
    );
    expect(disabledGroup.activeSources, hasLength(1));
    await _pumpDetail(
      tester,
      rules: disabledRules,
      group: disabledGroup,
      installedStatus: _installed('wechat'),
      sourcePreferences: disabledPref,
    );
    expect(
      find.text(zh.autoRulesSourceUnavailableFallback('Rules packB')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_detail_source_fallback_note')),
      findsOneWidget,
    );
  });

  testWidgets('Form B：来源偏好损坏告警显示', (tester) async {
    final catalog = _fullCatalog(<RuleAppDto>[
      _subRuleApp('packA', 0, const <String>[
        'com.jingdong.app.mall',
        'com.jd.jrapp',
      ]),
      _subRuleApp('packB', 0, const <String>[
        'com.jingdong.app.mall',
        'com.jd.waimai',
      ]),
    ]);
    final match = _matchInstalled(<String, InstalledAppStatus>{
      'jd': _installed('jd'),
    });
    final pref = _prefs(
      const <String, String>{},
      warnings: const <String>['source_priority_invalid_json'],
    );
    final rules = FakeAutoRulesGateway(
      catalog: catalog,
      match: match,
      sourcePreferences: pref,
    );
    final group = _groupByKey(
      buildAggregatedRuleApps(
        catalog: catalog,
        entries: <SubscriptionEntry>[
          _entry('packA', importedAtMs: 1000),
          _entry('packB', importedAtMs: 2000),
        ],
        sourcePreferences: pref,
        disabledKeys: const <String>{},
        match: match,
      ),
      'jd',
    );
    expect(group.hasUniformCoverage, isFalse);
    await _pumpDetail(
      tester,
      rules: rules,
      group: group,
      installedStatus: _installed('jd'),
      sourcePreferences: pref,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_rules_source_warning')),
      findsOneWidget,
    );
    expect(find.text(zh.autoRulesSourceWarning), findsOneWidget);
  });

  testWidgets('详情页改版：顺序、语义胶囊、元信息与轻量订阅入口', (tester) async {
    final updatedAtMs = DateTime(2026, 12, 30, 9, 5).millisecondsSinceEpoch;
    final scenes = <RuleSceneDto>[
      sceneDto(
        id: 'packA.pay',
        name: '支付',
        aliases: const <String>['账单', '付款'],
        enabled: true,
        modes: const <RuleModeStateDto>[
          RuleModeStateDto(mode: RuleModeDto.a11Y, enabled: true),
          RuleModeStateDto(mode: RuleModeDto.notice, enabled: true),
        ],
        versions: <RuleVersionDto>[
          versionDto(
            ruleId: 'packA.ocr.pay',
            mode: RuleModeDto.ocr,
            kind: 'prefix',
            prefix: '8.0.',
            summaryKey: 'ruleVersionPrefix',
            summaryArg: '8.0.',
          ),
        ],
      ),
      sceneDto(
        id: 'packA.bill',
        name: '账单明细',
        enabled: true,
        modes: const <RuleModeStateDto>[
          RuleModeStateDto(mode: RuleModeDto.a11Y, enabled: true),
        ],
      ),
    ];
    final catalog = _fullCatalog(<RuleAppDto>[
      _subRuleApp(
        'packA',
        0,
        const <String>['com.tencent.mm'],
        scenes: scenes,
        hasVersionConstraints: true,
      ),
    ]);
    final installed = _installed(
      'wechat',
      versionName: '8.0.50',
      versionCode: 80050,
    );
    final match = _matchInstalled(<String, InstalledAppStatus>{
      'wechat': installed,
    });
    final rules = FakeAutoRulesGateway(catalog: catalog, match: match);
    final entry = _entry('packA', version: 4, updatedAtMs: updatedAtMs);
    final group = _groupByKey(
      buildAggregatedRuleApps(
        catalog: catalog,
        entries: <SubscriptionEntry>[entry],
        sourcePreferences: _prefs(const <String, String>{}),
        disabledKeys: const <String>{},
        match: match,
      ),
      'wechat',
    );
    SubscriptionEntry? opened;
    await _pumpDetail(
      tester,
      rules: rules,
      group: group,
      installedStatus: installed,
      sourcePreferences: _prefs(const <String, String>{}),
      onOpenSubscriptionDetail: (SubscriptionEntry item) async {
        opened = item;
      },
    );

    expect(find.byType(OutlinedButton), findsNothing);
    expect(find.text('适配'), findsNothing);
    expect(find.text(zh.autoRulesSourceVersionMatched), findsOneWidget);
    expect(find.text(zh.autoRulesSourceThirdPartyTag), findsOneWidget);
    expect(find.text(zh.autoSubOfficialTag), findsNothing);
    expect(find.text('${zh.autoRulesViewSubscription} ›'), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('auto_detail_third_party_tag_packA')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_detail_source_status_packA')),
      findsOneWidget,
    );

    final headerY = tester
        .getTopLeft(find.byKey(const ValueKey<String>('auto_detail_header')))
        .dy;
    final sourceHeaderY = tester
        .getTopLeft(
          find.byKey(const ValueKey<String>('auto_detail_source_header')),
        )
        .dy;
    final versionHeaderY = tester
        .getTopLeft(
          find.byKey(const ValueKey<String>('auto_detail_version_header')),
        )
        .dy;
    final scenesHeaderY = tester
        .getTopLeft(
          find.byKey(const ValueKey<String>('auto_detail_scenes_header')),
        )
        .dy;
    expect(headerY, lessThan(sourceHeaderY));
    expect(sourceHeaderY, lessThan(versionHeaderY));
    expect(versionHeaderY, lessThan(scenesHeaderY));

    final expectedMeta =
        '${zh.autoRulesSourceVersion(4)} · '
        '${zh.autoRulesSceneSummary(2, 2)} · '
        '${zh.autoRulesSourceUpdatedAt(formatSubscriptionTimestamp(updatedAtMs))}';
    expect(find.text(expectedMeta), findsOneWidget);

    final infoCenter = tester.getCenter(
      find.byKey(const ValueKey<String>('auto_scene_info_packA.pay')),
    );
    final switchCenter = tester.getCenter(
      find.byKey(const ValueKey<String>('auto_scene_switch_packA.pay')),
    );
    expect(switchCenter.dy, closeTo(infoCenter.dy, 0.5));

    final sceneCard = find.byKey(
      const ValueKey<String>('auto_detail_scene_packA.pay'),
    );
    final titleFinder = find.descendant(
      of: sceneCard,
      matching: find.text('支付'),
    );
    final checkboxFinder = find.byKey(
      const ValueKey<String>('auto_scene_mode_check_packA.pay_a11y'),
    );
    expect(
      tester.getTopLeft(checkboxFinder).dx,
      closeTo(tester.getTopLeft(titleFinder).dx, 0.5),
    );
    expect(
      tester
          .getSize(
            find.byKey(
              const ValueKey<String>('auto_scene_mode_packA.pay_a11y'),
            ),
          )
          .height,
      greaterThanOrEqualTo(48),
    );
    expect(
      tester
          .widget<Icon>(
            find.descendant(of: checkboxFinder, matching: find.byType(Icon)),
          )
          .icon,
      Icons.check_box,
    );
    expect(find.text(zh.autoRulesSceneSingleMode), findsOneWidget);

    await tester.tap(
      find.byKey(const ValueKey<String>('auto_detail_open_sub_packA')),
    );
    await tester.pumpAndSettle();
    expect(identical(opened, entry), isTrue);

    await tester.tap(
      find.byKey(const ValueKey<String>('auto_scene_mode_packA.pay_notice')),
    );
    await tester.pumpAndSettle();
    expect(rules.writes, hasLength(1));
    expect(find.text(zh.autoRulesSceneKeepOneMode), findsOneWidget);
    final lastMode = find.byKey(
      const ValueKey<String>('auto_scene_mode_packA.pay_a11y'),
    );
    expect(tester.widget<InkWell>(lastMode).onTap, isNull);
    await tester.tap(lastMode);
    await tester.pumpAndSettle();
    expect(rules.writes, hasLength(1));
  });

  testWidgets('详情页改版：多源来源行、切换与场景标题联动、图标不触发切换', (tester) async {
    const officialId = kOfficialPackId;
    const vendorId = 'vendor';
    final catalog = _fullCatalog(<RuleAppDto>[
      _subRuleApp(
        officialId,
        0,
        const <String>['com.tencent.mm'],
        scenes: <RuleSceneDto>[
          sceneDto(id: 'official.scene', name: '官方场景', source: 'subscription'),
        ],
      ),
      _subRuleApp(
        vendorId,
        0,
        const <String>['com.tencent.mm'],
        scenes: <RuleSceneDto>[
          sceneDto(id: 'vendor.scene', name: '第三方场景', source: 'subscription'),
        ],
      ),
    ]);
    final match = _matchInstalled(<String, InstalledAppStatus>{
      'wechat': _installed('wechat'),
    });
    final officialUpdatedAt = DateTime(2026, 12, 29, 10).millisecondsSinceEpoch;
    final vendorUpdatedAt = DateTime(
      2026,
      12,
      30,
      11,
      30,
    ).millisecondsSinceEpoch;
    final entries = <SubscriptionEntry>[
      _entry(
        officialId,
        displayName: kOfficialPackDisplayName,
        importedAtMs: 1000,
        updatedAtMs: officialUpdatedAt,
        version: 4,
      ),
      _entry(
        vendorId,
        importedAtMs: 2000,
        updatedAtMs: vendorUpdatedAt,
        version: 3,
      ),
    ];
    final rules = FakeAutoRulesGateway(catalog: catalog, match: match);
    final group = _groupByKey(
      buildAggregatedRuleApps(
        catalog: catalog,
        entries: entries,
        sourcePreferences: _prefs(const <String, String>{}),
        disabledKeys: const <String>{},
        match: match,
      ),
      'wechat',
    );
    SubscriptionEntry? opened;
    await _pumpDetail(
      tester,
      rules: rules,
      group: group,
      installedStatus: _installed('wechat'),
      sourcePreferences: _prefs(const <String, String>{}),
      onOpenSubscriptionDetail: (SubscriptionEntry item) async {
        opened = item;
      },
    );

    const autoKey = ValueKey<String>('auto_detail_source_auto');
    final officialRowKey = ValueKey<String>('auto_detail_source_$officialId');
    final vendorRowKey = ValueKey<String>('auto_detail_source_$vendorId');
    expect(find.byKey(autoKey), findsOneWidget);
    expect(find.byKey(officialRowKey), findsOneWidget);
    expect(find.byKey(vendorRowKey), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('auto_detail_priority_fallback_note')),
      findsOneWidget,
    );
    expect(find.text(zh.autoRulesPriorityFallbackNote), findsOneWidget);
    expect(zh.autoRulesPriorityFallbackNote, '优先使用所选来源，匹配不到时自动回退其他已启用来源');
    expect(find.text(zh.autoRulesSourceThirdPartyTag), findsOneWidget);
    expect(find.text(zh.autoSubOfficialTag), findsOneWidget);
    expect(
      find.byKey(ValueKey<String>('auto_detail_official_tag_$officialId')),
      findsOneWidget,
    );
    expect(
      find.byKey(ValueKey<String>('auto_detail_third_party_tag_$vendorId')),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(
          ValueKey<String>('auto_detail_source_status_$officialId'),
        ),
        matching: find.text(zh.autoRulesSourceVersionMatched),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(ValueKey<String>('auto_detail_source_status_$vendorId')),
        matching: find.text(zh.autoRulesSourceVersionMatched),
      ),
      findsOneWidget,
    );
    final officialMeta =
        '${zh.autoRulesSourceVersion(4)} · '
        '${zh.autoRulesSceneSummary(1, 1)} · '
        '${zh.autoRulesSourceUpdatedAt(formatSubscriptionTimestamp(officialUpdatedAt))}';
    final vendorMeta =
        '${zh.autoRulesSourceVersion(3)} · '
        '${zh.autoRulesSceneSummary(1, 1)} · '
        '${zh.autoRulesSourceUpdatedAt(formatSubscriptionTimestamp(vendorUpdatedAt))}';
    expect(find.text(officialMeta), findsOneWidget);
    expect(find.text(vendorMeta), findsOneWidget);
    expect(find.byIcon(Icons.open_in_new), findsNWidgets(2));
    expect(
      find.descendant(
        of: find.byKey(vendorRowKey),
        matching: find.byIcon(Icons.radio_button_unchecked),
      ),
      findsOneWidget,
    );

    Color? rowBackground(Key rowKey) {
      final inks = tester.widgetList<Ink>(
        find.ancestor(of: find.byKey(rowKey), matching: find.byType(Ink)),
      );
      for (final ink in inks) {
        final decoration = ink.decoration;
        if (decoration is BoxDecoration) return decoration.color;
      }
      return null;
    }

    final scheme = Theme.of(tester.element(find.byType(AutoRuleDetailPage)))
        .colorScheme;
    final selectedBackground = scheme.primary.withValues(
      alpha: Tokens.alphaSoft,
    );
    expect(rowBackground(autoKey), selectedBackground);
    expect(rowBackground(vendorRowKey), isNot(selectedBackground));
    expect(
      find.descendant(
        of: find.byKey(autoKey),
        matching: find.byIcon(Icons.radio_button_checked),
      ),
      findsOneWidget,
    );

    final initialPackId = group.packageSlots.first.effectiveSource!.packId;
    final initialName = initialPackId == officialId
        ? kOfficialPackDisplayName
        : 'Rules $initialPackId';
    expect(
      find.text(zh.autoRulesScenesCurrentSource(initialName)),
      findsOneWidget,
    );

    expect(rules.sourcePreferenceWrites, isEmpty);
    await tester.tap(
      find.byKey(ValueKey<String>('auto_detail_open_sub_$vendorId')),
    );
    await tester.pumpAndSettle();
    expect(opened?.id, vendorId);
    expect(rules.sourcePreferenceWrites, isEmpty);
    expect(
      find.descendant(
        of: find.byKey(autoKey),
        matching: find.byIcon(Icons.radio_button_checked),
      ),
      findsOneWidget,
    );

    await tester.tap(find.byKey(vendorRowKey));
    await tester.pumpAndSettle();
    expect(rules.sourcePreferenceWrites.last.pkgKey, 'com.tencent.mm');
    expect(rules.sourcePreferenceWrites.last.packId, vendorId);
    expect(
      find.text(zh.autoRulesScenesCurrentSource('Rules $vendorId')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_detail_scene_vendor.scene')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_detail_scene_official.scene')),
      findsNothing,
    );
    expect(rowBackground(vendorRowKey), selectedBackground);
    expect(rowBackground(autoKey), isNot(selectedBackground));
    expect(
      find.descendant(
        of: find.byKey(vendorRowKey),
        matching: find.byIcon(Icons.radio_button_checked),
      ),
      findsOneWidget,
    );

    await tester.tap(find.byKey(autoKey));
    await tester.pumpAndSettle();
    expect(rules.sourcePreferenceWrites.last.packId, isNull);
    expect(
      find.text(zh.autoRulesScenesCurrentSource(initialName)),
      findsOneWidget,
    );
    expect(rowBackground(autoKey), selectedBackground);

    await _pumpDetail(
      tester,
      rules: rules,
      group: group,
      installedStatus: _installed('wechat'),
      sourcePreferences: _prefs(const <String, String>{}),
      fromSubDetail: true,
      onOpenSubscriptionDetail: (SubscriptionEntry item) async {},
    );
    expect(
      find.byKey(ValueKey<String>('auto_detail_open_sub_$vendorId')),
      findsNothing,
    );
    expect(
      find.byKey(ValueKey<String>('auto_detail_open_sub_$officialId')),
      findsNothing,
    );
  });

  testWidgets('详情页改版：Form B 共享来源行与图标入口', (tester) async {
    final catalog = _fullCatalog(<RuleAppDto>[
      _subRuleApp('packA', 0, const <String>[
        'com.jingdong.app.mall',
        'com.jd.jrapp',
      ]),
      _subRuleApp('packB', 0, const <String>[
        'com.jingdong.app.mall',
        'com.jd.waimai',
      ]),
    ]);
    final match = _matchInstalled(<String, InstalledAppStatus>{
      'jd': _installed('jd'),
    });
    final entries = <SubscriptionEntry>[
      _entry(
        'packA',
        importedAtMs: 1000,
        updatedAtMs: DateTime(2026, 12, 28, 8).millisecondsSinceEpoch,
      ),
      _entry(
        'packB',
        importedAtMs: 2000,
        updatedAtMs: DateTime(2026, 12, 29, 8).millisecondsSinceEpoch,
      ),
    ];
    final rules = FakeAutoRulesGateway(catalog: catalog, match: match);
    final group = _groupByKey(
      buildAggregatedRuleApps(
        catalog: catalog,
        entries: entries,
        sourcePreferences: _prefs(const <String, String>{}),
        disabledKeys: const <String>{},
        match: match,
      ),
      'jd',
    );
    expect(group.hasUniformCoverage, isFalse);
    SubscriptionEntry? opened;
    await _pumpDetail(
      tester,
      rules: rules,
      group: group,
      installedStatus: _installed('jd'),
      sourcePreferences: _prefs(const <String, String>{}),
      onOpenSubscriptionDetail: (SubscriptionEntry item) async {
        opened = item;
      },
    );
    expect(
      find.byKey(const ValueKey<String>('auto_detail_source_packA')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_detail_source_packB')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_detail_open_sub_packA')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_detail_open_sub_packB')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_detail_source_meta_packA')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_detail_source_meta_packB')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_detail_third_party_tag_packA')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_detail_third_party_tag_packB')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_detail_source_status_packA')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_detail_source_status_packB')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_detail_priority_fallback_note')),
      findsOneWidget,
    );

    await tester.tap(
      find.byKey(const ValueKey<String>('auto_detail_open_sub_packB')),
    );
    await tester.pumpAndSettle();
    expect(opened?.id, 'packB');
    expect(rules.sourcePreferenceWrites, isEmpty);

    await tester.tap(
      find.byKey(const ValueKey<String>('auto_detail_source_packB')),
    );
    await tester.pumpAndSettle();
    expect(rules.sourcePreferenceWrites.last.pkgKey, 'com.jingdong.app.mall');
    expect(rules.sourcePreferenceWrites.last.packId, 'packB');
    expect(
      find.text(zh.autoRulesScenesCurrentSource('Rules packB')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_detail_scene_packB.pay')),
      findsOneWidget,
    );
  });

  testWidgets('详情页改版：失效优先来源回退提示与写失败保持原选择', (tester) async {
    final catalog = _fullCatalog(<RuleAppDto>[
      _subRuleApp('packA', 0, const <String>['com.tencent.mm']),
      _subRuleApp('packB', 0, const <String>['com.tencent.mm']),
    ]);
    final match = _matchInstalled(<String, InstalledAppStatus>{
      'wechat': _installed('wechat'),
    });
    final pref = _prefs(const <String, String>{
      'com.tencent.mm': 'pack.deleted',
    });
    final rules = FakeAutoRulesGateway(
      catalog: catalog,
      match: match,
      sourcePreferences: pref,
    )..sourcePreferenceWriteError = const AutoSubException('storage_error');
    final group = _groupByKey(
      buildAggregatedRuleApps(
        catalog: catalog,
        entries: <SubscriptionEntry>[
          _entry('packA', importedAtMs: 1000),
          _entry('packB', importedAtMs: 2000),
        ],
        sourcePreferences: pref,
        disabledKeys: const <String>{},
        match: match,
      ),
      'wechat',
    );
    await _pumpDetail(
      tester,
      rules: rules,
      group: group,
      installedStatus: _installed('wechat'),
      sourcePreferences: pref,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_detail_source_fallback_note')),
      findsOneWidget,
    );
    expect(find.text(zh.autoRulesSourceUnavailableUnknown), findsOneWidget);
    const autoKey = ValueKey<String>('auto_detail_source_auto');
    expect(
      find.descendant(
        of: find.byKey(autoKey),
        matching: find.byIcon(Icons.radio_button_checked),
      ),
      findsOneWidget,
    );

    await tester.tap(
      find.byKey(const ValueKey<String>('auto_detail_source_packA')),
    );
    await tester.pumpAndSettle();
    expect(find.text(zh.autoRulesSourceWriteFailed), findsOneWidget);
    expect(rules.sourcePreferenceWrites, hasLength(1));
    expect(rules.sourcePreferences.preferred.single.packId, 'pack.deleted');
    expect(
      find.descendant(
        of: find.byKey(autoKey),
        matching: find.byIcon(Icons.radio_button_checked),
      ),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_detail_source_fallback_note')),
      findsOneWidget,
    );
  });

  testWidgets('详情页改版：320/380/600dp 与 2.0x 无溢出', (tester) async {
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final longAlias = '一个非常非常非常非常非常长的别名用于测试窄屏换行';
    final scenes = <RuleSceneDto>[
      sceneDto(
        id: 'vendor.pay',
        name: '一个非常非常非常非常长的场景名称',
        aliases: <String>[longAlias],
        enabled: true,
        modes: const <RuleModeStateDto>[
          RuleModeStateDto(mode: RuleModeDto.a11Y, enabled: true),
          RuleModeStateDto(mode: RuleModeDto.notice, enabled: true),
        ],
        versions: <RuleVersionDto>[
          versionDto(
            ruleId: 'vendor.ocr.pay',
            mode: RuleModeDto.ocr,
            kind: 'prefix',
            prefix: '8.0.',
            summaryKey: 'ruleVersionPrefix',
            summaryArg: '8.0.',
          ),
        ],
      ),
      sceneDto(
        id: 'vendor.bill',
        name: '账单明细',
        enabled: true,
        modes: const <RuleModeStateDto>[
          RuleModeStateDto(mode: RuleModeDto.a11Y, enabled: true),
        ],
      ),
    ];
    final catalog = _fullCatalog(<RuleAppDto>[
      _subRuleApp(
        kOfficialPackId,
        0,
        const <String>['com.tencent.mm'],
        scenes: scenes,
        hasVersionConstraints: true,
      ),
      _subRuleApp(
        'vendor',
        0,
        const <String>['com.tencent.mm'],
        scenes: scenes,
        hasVersionConstraints: true,
      ),
    ]);
    final installed = _installed(
      'wechat',
      versionName: '8.0.50',
      versionCode: 80050,
    );
    final match = _matchInstalled(<String, InstalledAppStatus>{
      'wechat': installed,
    });
    final entries = <SubscriptionEntry>[
      _entry(
        kOfficialPackId,
        displayName: '一个非常非常非常非常长的官方订阅名称',
        importedAtMs: 1000,
        updatedAtMs: DateTime(2026, 12, 28, 8).millisecondsSinceEpoch,
      ),
      _entry(
        'vendor',
        displayName: '一个非常非常非常非常长的第三方订阅名称',
        importedAtMs: 2000,
        updatedAtMs: DateTime(2026, 12, 29, 8).millisecondsSinceEpoch,
      ),
    ];
    final group = _groupByKey(
      buildAggregatedRuleApps(
        catalog: catalog,
        entries: entries,
        sourcePreferences: _prefs(const <String, String>{}),
        disabledKeys: const <String>{},
        match: match,
      ),
      'wechat',
    );
    for (final size in const <Size>[
      Size(320, 640),
      Size(380, 800),
      Size(600, 900),
    ]) {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1.0;
      final rules = FakeAutoRulesGateway(catalog: catalog, match: match);
      await tester.pumpWidget(
        _app(
          key: UniqueKey(),
          AutoRuleDetailPage(
            key: UniqueKey(),
            gateway: rules,
            group: group,
            installed: true,
            installedStatus: installed,
            sourcePreferences: _prefs(const <String, String>{}),
            disabledKeys: const <String>{},
            onOpenSubscriptionDetail: (SubscriptionEntry item) async {},
          ),
          textScale: 2.0,
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: 'size $size initial');
      for (var i = 0; i < 6; i++) {
        await tester.drag(find.byType(ListView), const Offset(0, -500));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull, reason: 'size $size scroll $i');
      }
    }

    final singleCatalog = _fullCatalog(<RuleAppDto>[
      _subRuleApp(
        'packA',
        0,
        const <String>['com.tencent.mm'],
        scenes: scenes,
        hasVersionConstraints: true,
      ),
    ]);
    final singleGroup = _groupByKey(
      buildAggregatedRuleApps(
        catalog: singleCatalog,
        entries: <SubscriptionEntry>[
          _entry(
            'packA',
            displayName: '一个非常非常非常非常长的第三方订阅名称',
            importedAtMs: 1000,
            updatedAtMs: DateTime(2026, 12, 29, 8).millisecondsSinceEpoch,
          ),
        ],
        sourcePreferences: _prefs(const <String, String>{}),
        disabledKeys: const <String>{},
        match: match,
      ),
      'wechat',
    );
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1.0;
    await tester.pumpWidget(
      _app(
        key: UniqueKey(),
        AutoRuleDetailPage(
          key: UniqueKey(),
          gateway: FakeAutoRulesGateway(catalog: singleCatalog, match: match),
          group: singleGroup,
          installed: true,
          installedStatus: installed,
          sourcePreferences: _prefs(const <String, String>{}),
          disabledKeys: const <String>{},
          onOpenSubscriptionDetail: (SubscriptionEntry item) async {},
        ),
        textScale: 2.0,
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull, reason: 'single initial');
    for (var i = 0; i < 6; i++) {
      await tester.drag(find.byType(ListView), const Offset(0, -500));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: 'single scroll $i');
    }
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
    await _openAddFile(tester);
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
    await _openAddFile(tester);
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
    await _openAddLink(tester);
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
    await _openAddLink(tester);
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
    await _openAddLink(tester);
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
    await _openAddLink(tester);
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
      expect(find.text('com.example.app'), findsOneWidget);
      expect(mem.disk.official.seedBootstrapDone, isTrue);
      expect(mem.disk.official.importedVersion, kOfficialSeedVersion);
    });

    testWidgets('initialTab=1：种子安装后订阅页签显示官方 v4', (tester) async {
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
      expect(
        find.byKey(ValueKey<String>('auto_sub_official_tag_$officialFileKey')),
        findsOneWidget,
      );
      expect(
        find.text(zh.autoSubRowSummary(kOfficialSeedVersion, 1, 1)),
        findsOneWidget,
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
      await tester.tap(
        find.byKey(const ValueKey<String>('auto_sub_row_third-key')),
      );
      await tester.pumpAndSettle();
      final before = rules.loadCalls;
      await tester.tap(
        find.byKey(const ValueKey<String>('auto_sub_detail_enable_switch')),
      );
      await tester.pumpAndSettle();
      Navigator.of(tester.element(find.byType(AutoSubscriptionDetailPage)))
          .pop();
      await tester.pumpAndSettle();
      expect(rules.loadCalls, greaterThan(before));
      expect(rules.forceRefreshCalls.last, isTrue);
      expect(
        tester.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex,
        1,
      );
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
      expect(find.text('com.example.app'), findsOneWidget);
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
