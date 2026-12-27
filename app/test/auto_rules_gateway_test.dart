import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/pages/auto/auto_app_aggregator.dart';
import 'package:rstar_flutter/src/pages/auto/auto_app_names.dart';
import 'package:rstar_flutter/src/pages/auto/auto_rules_gateway.dart';
import 'package:rstar_flutter/src/pages/auto/auto_rules_overrides_file.dart';
import 'package:rstar_flutter/src/platform/channel.dart';
import 'package:rstar_flutter/src/rust/api.dart';

const zh = RstarStringsZh();

RuleCatalogDto _catalog(List<RuleAppDto> apps) => RuleCatalogDto(
  schemaVersion: 1,
  apps: apps,
  overrides: const OverridesStatusDto(loaded: true),
);

RuleAppDto _app({
  required String key,
  List<String> packages = const <String>['com.example.app'],
  List<String> probePackages = const <String>['com.example.app'],
  List<String> overrideKeys = const <String>['com.example.app'],
  bool builtin = false,
  String? subscriptionId,
  String? displayName,
  List<RuleSceneDto> scenes = const <RuleSceneDto>[],
}) => RuleAppDto(
  key: key,
  packages: packages,
  probePackages: probePackages,
  overrideKeys: overrideKeys,
  watched: true,
  visibleInAppTab: true,
  activeModes: const <RuleModeDto>[RuleModeDto.a11Y],
  hasVersionConstraints: false,
  ignoreVersion: false,
  builtin: builtin,
  subscriptionId: subscriptionId,
  displayName: displayName,
  versionGroups: const <RuleVersionGroupDto>[],
  versionGroupFallback: false,
  scenes: scenes,
);

RuleSceneDto _scene(String id) => RuleSceneDto(
  id: id,
  aliases: const <String>[],
  enabled: true,
  modes: const <RuleModeStateDto>[
    RuleModeStateDto(mode: RuleModeDto.a11Y, enabled: true),
  ],
  versions: const <RuleVersionDto>[],
  source: 'subscription',
);

AggregatedRuleApp _canonicalGroup(String key) => AggregatedRuleApp(
  appKey: key,
  primaryPkg: '',
  builtinApp: true,
  customDisplayName: null,
  packages: canonicalPackagesForApp(key),
  probePackages: canonicalProbePackagesForApp(key),
  switchKeys: <String>[key],
  disabledState: AppDisabledState.enabled,
  packageSlots: const <PackageSlot>[],
  allSources: const <AggregatedRuleSource>[],
);

AggregatedRuleApp _customGroup(
  String pkg, {
  String? displayName,
  List<String>? probePackages,
}) => AggregatedRuleApp(
  appKey: 'custom:$pkg',
  primaryPkg: pkg,
  builtinApp: false,
  customDisplayName: displayName,
  packages: <String>[pkg],
  probePackages: probePackages ?? <String>[pkg],
  switchKeys: <String>[pkg],
  disabledState: AppDisabledState.enabled,
  packageSlots: const <PackageSlot>[],
  allSources: const <AggregatedRuleSource>[],
);

void main() {
  test('writeAppOverride 写文件、失效缓存并读回最新目录', () async {
    final dir = await Directory.systemTemp.createTemp('rstar-gw-ov-');
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });
    final file = AutoOverridesFile(rulesDir: dir.path);
    await File(file.path).writeAsString('# keep me\n[meta]\nschema = 1\n');
    final events = <String>[];
    final next = _catalog(<RuleAppDto>[
      _app(
        key: 'sub:p:0',
        packages: const <String>['com.tencent.mm'],
        overrideKeys: const <String>['com.tencent.mm'],
        subscriptionId: 'p',
      ),
    ]);
    final gateway = BridgeAutoRulesGateway(
      rulesDirProvider: () async => dir.path,
      cacheInvalidator: () async {
        events.add('invalidate');
        return next;
      },
      catalogLoader: () async {
        events.add('catalog');
        return next;
      },
    );
    final result = await gateway.writeAppOverride(
      app: next.apps.single,
      ignoreVersion: true,
      scenes: <String, SceneOverrideValue>{
        'pay': SceneOverrideValue(
          enabled: false,
          modesOff: <RuleModeDto>{RuleModeDto.notice},
        ),
      },
      versionGroup:
          'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
    );
    expect(result, same(next));
    expect(events, <String>['invalidate', 'catalog']);
    final text = await File(file.path).readAsString();
    expect(text, contains('# keep me'));
    expect(text, contains('[app:com.tencent.mm]\nignore_version = 1'));
    expect(
      text,
      contains('[scene:com.tencent.mm:pay]\nenabled = 0\nmodes_off = notice'),
    );
    expect(
      text,
      contains(
        '[version:sub:p:0]\nversion_group = '
        'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
      ),
    );
  });

  test('writeAppOverride 读回失败恢复旧覆盖文件', () async {
    final dir = await Directory.systemTemp.createTemp('rstar-gw-rb-');
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });
    final file = AutoOverridesFile(rulesDir: dir.path);
    await File(file.path).writeAsString('# old\n[meta]\nschema = 1\n');
    final oldBytes = await File(file.path).readAsBytes();
    final gateway = BridgeAutoRulesGateway(
      rulesDirProvider: () async => dir.path,
      cacheInvalidator: () async => throw StateError('invalidate failed'),
      catalogLoader: () async => _catalog(const <RuleAppDto>[]),
    );
    await expectLater(
      gateway.writeAppOverride(
        app: _app(key: 'sub:p:0', subscriptionId: 'p'),
        ignoreVersion: true,
        scenes: const <String, SceneOverrideValue>{},
      ),
      throwsA(isA<StateError>()),
    );
    expect(await File(file.path).readAsBytes(), oldBytes);
  });

  test('matchInstalledApps 新签名发送 canonical 名称、第三方显示名与完整 probe', () async {
    List<Map<String, Object?>>? sent;
    bool? sentForce;
    final longProbes = <String>[
      for (var i = 0; i < 24; i++) 'com.vendor.pkg$i',
    ];
    final gateway = BridgeAutoRulesGateway(
      installedMatcher: (apps, force) async {
        sent = apps;
        sentForce = force;
        return const InstalledAppsMatch(
          order: <String>['wechat', 'custom:com.vendor.demo'],
          apps: <InstalledAppStatus>[
            InstalledAppStatus(
              key: 'wechat',
              installed: true,
              versionName: '8.0.50',
              versionCode: 2800,
            ),
            InstalledAppStatus(key: 'custom:com.vendor.demo', installed: true),
          ],
          warning: 'native_warning',
        );
      },
    );
    final groups = <AggregatedRuleApp>[
      _customGroup(
        'com.vendor.demo',
        displayName: 'Demo client',
        probePackages: <String>['com.vendor.', ...longProbes],
      ),
      _canonicalGroup('wechat'),
      _customGroup('com.vendor.noname'),
    ];
    final result = await gateway.matchInstalledApps(
      groups: groups,
      strings: zh,
      forceRefresh: true,
    );
    expect(sentForce, isTrue);
    expect(sent!.map((Map<String, Object?> item) => item['key']), <String>[
      'wechat',
      'custom:com.vendor.demo',
      'custom:com.vendor.noname',
    ]);
    expect(sent![0]['name'], zh.autoAppWechat);
    expect(sent![0]['probePackages'], <String>['com.tencent.mm']);
    expect(sent![1]['name'], 'Demo client');
    expect(sent![1]['probePackages'], longProbes);
    expect(sent![2]['name'], 'com.vendor.noname');
    expect(sent![2]['name'].toString(), isNot(startsWith('custom:')));
    expect(result.isInstalled('wechat'), isTrue);
    expect(result.versionNameOf('wechat'), '8.0.50');
    expect(result.warning, 'native_warning');
    expect(result.truncated, isFalse);
  });

  test('match_installed_apps_over_50_keeps_all_ten_canonicals_and_truncates_third_party_lexicographically', () async {
    List<Map<String, Object?>>? sent;
    final gateway = BridgeAutoRulesGateway(
      installedMatcher: (apps, force) async {
        sent = apps;
        return const InstalledAppsMatch();
      },
    );
    final groups = <AggregatedRuleApp>[
      for (var i = 54; i >= 0; i--)
        _customGroup('com.vendor.${i.toString().padLeft(3, '0')}'),
      for (final key in kCanonicalAppKeys.reversed) _canonicalGroup(key),
    ]..shuffle();
    final result = await gateway.matchInstalledApps(
      groups: groups,
      strings: zh,
    );
    expect(result.truncated, isTrue);
    expect(sent, hasLength(50));
    expect(
      sent!.take(10).map((Map<String, Object?> item) => item['key']),
      kCanonicalAppKeys,
    );
    expect(
      sent!.skip(10).map((Map<String, Object?> item) => item['key']),
      <String>[
        for (var i = 0; i < 40; i++)
          'custom:com.vendor.${i.toString().padLeft(3, '0')}',
      ],
    );
  });

  test('matchInstalledApps 原生失败与抛异常均收敛为失败结果', () async {
    var sentCount = 0;
    final failed = BridgeAutoRulesGateway(
      installedMatcher: (apps, force) async {
        sentCount = apps.length;
        return const InstalledAppsMatch(error: 'installed_apps_failed');
      },
    );
    final r1 = await failed.matchInstalledApps(
      groups: <AggregatedRuleApp>[_canonicalGroup('wechat')],
      strings: zh,
    );
    expect(r1.failed, isTrue);
    expect(r1.error, 'installed_apps_failed');
    expect(sentCount, 1);

    final thrown = BridgeAutoRulesGateway(
      installedMatcher: (apps, force) async => throw StateError('boom'),
    );
    final r2 = await thrown.matchInstalledApps(
      groups: <AggregatedRuleApp>[_canonicalGroup('wechat')],
      strings: zh,
    );
    expect(r2.failed, isTrue);
    expect(r2.error, 'installed_apps_failed');
  });

  test('loadAppIcons 仅送已装 App 并限制每 App 20 精确包、128 key 与跳前缀', () async {
    List<Map<String, Object?>>? sent;
    bool? sentForce;
    final gateway = BridgeAutoRulesGateway(
      loadAppIcons: (items, force) async {
        sent = items;
        sentForce = force;
        return <String, Uint8List>{
          'wechat': Uint8List.fromList(<int>[9]),
        };
      },
    );
    final probes = <String>[
      'com.vendor.',
      'com.vendor.pkg0',
      'com.vendor.pkg0',
      'bad pkg',
      'com.vendor.${'x' * 130}',
      for (var i = 1; i < 24; i++) 'com.vendor.pkg$i',
    ];
    final oversizedKey = 'custom:${'a' * 122}';
    final groups = <AggregatedRuleApp>[
      _customGroup('com.vendor.oversized', probePackages: probes),
      _customGroup('com.vendor.installed', probePackages: probes),
      _customGroup('com.vendor.not-installed'),
      _canonicalGroup('wechat'),
    ];
    final oversized = AggregatedRuleApp(
      appKey: oversizedKey,
      primaryPkg: 'com.vendor.oversized',
      builtinApp: false,
      customDisplayName: null,
      packages: const <String>['com.vendor.oversized'],
      probePackages: const <String>['com.vendor.oversized'],
      switchKeys: const <String>['com.vendor.oversized'],
      disabledState: AppDisabledState.enabled,
      packageSlots: const <PackageSlot>[],
      allSources: const <AggregatedRuleSource>[],
    );
    final match = InstalledMatchResult(
      apps: <String, InstalledAppStatus>{
        oversizedKey: InstalledAppStatus(key: oversizedKey, installed: true),
        'custom:com.vendor.installed': const InstalledAppStatus(
          key: 'custom:com.vendor.installed',
          installed: true,
        ),
        'custom:com.vendor.not-installed': const InstalledAppStatus(
          key: 'custom:com.vendor.not-installed',
          installed: false,
        ),
        'wechat': const InstalledAppStatus(key: 'wechat', installed: true),
      },
    );
    groups.add(oversized);
    final icons = await gateway.loadAppIcons(
      groups: groups,
      match: match,
      forceRefresh: true,
    );
    expect(sentForce, isTrue);
    expect(sent!.map((Map<String, Object?> item) => item['key']), <String>[
      'wechat',
      'custom:com.vendor.installed',
    ]);
    expect(sent![0]['probePackages'], <String>['com.tencent.mm']);
    final installedProbes = sent![1]['probePackages']! as List<String>;
    expect(installedProbes, hasLength(20));
    expect(installedProbes, isNot(contains('com.vendor.')));
    expect(installedProbes, isNot(contains('bad pkg')));
    expect(installedProbes.toSet(), hasLength(20));
    expect(icons['wechat'], <int>[9]);
  });

  test('loadAppIcons 异常返回空 map 且无可装项不调用原生', () async {
    var calls = 0;
    final thrown = BridgeAutoRulesGateway(
      loadAppIcons: (items, force) async {
        calls++;
        throw StateError('boom');
      },
    );
    final groups = <AggregatedRuleApp>[_canonicalGroup('wechat')];
    expect(
      await thrown.loadAppIcons(
        groups: groups,
        match: const InstalledMatchResult(
          apps: <String, InstalledAppStatus>{
            'wechat': InstalledAppStatus(key: 'wechat', installed: true),
          },
        ),
      ),
      isEmpty,
    );
    expect(calls, 1);
    expect(
      await thrown.loadAppIcons(
        groups: groups,
        match: const InstalledMatchResult(
          apps: <String, InstalledAppStatus>{
            'wechat': InstalledAppStatus(key: 'wechat', installed: false),
          },
        ),
      ),
      isEmpty,
    );
    expect(
      await thrown.loadAppIcons(
        groups: groups,
        match: const InstalledMatchResult(error: 'installed_apps_failed'),
      ),
      isEmpty,
    );
    expect(calls, 1);
  });

  test('BridgeAutoRulesGateway 禁用集读写转发 bridge 回调', () async {
    final calls = <({List<String> keys, bool enabled})>[];
    final gateway = BridgeAutoRulesGateway(
      disabledAppKeysLoader: () async => const <String>[
        'wechat',
        'com.vendor.',
      ],
      appKeysEnabledSetter:
          ({required List<String> keys, required bool enabled}) async {
            calls.add((keys: keys, enabled: enabled));
            return const <String>['meituan'];
          },
    );
    expect(await gateway.loadDisabledAppKeys(), <String>[
      'wechat',
      'com.vendor.',
    ]);
    expect(
      await gateway.setAppKeysEnabled(
        keys: const <String>['wechat'],
        enabled: false,
      ),
      <String>['meituan'],
    );
    expect(calls, <({List<String> keys, bool enabled})>[
      (keys: const <String>['wechat'], enabled: false),
    ]);
  });

  test('旧 loadAutoApps / setAppEnabled 签名保留并转发', () async {
    String? setKey;
    bool? setEnabled;
    final gateway = BridgeAutoRulesGateway(
      autoAppsLoader: () async => const <AutoAppDto>[
        AutoAppDto(
          key: 'wechat',
          pkgs: <String>['com.tencent.mm'],
          enabled: true,
        ),
        AutoAppDto(key: 'jd', pkgs: <String>['com.jd'], enabled: false),
      ],
      appEnabledSetter: (key, enabled) async {
        setKey = key;
        setEnabled = enabled;
      },
    );
    final apps = await gateway.loadAutoApps();
    expect(disabledAutoAppKeys(apps), <String>{'jd'});
    await gateway.setAppEnabled(key: 'jd', enabled: true);
    expect(setKey, 'jd');
    expect(setEnabled, isTrue);
  });

  test('来源偏好读写与旧渠道辅助函数保持行为', () async {
    const prefs = RuleSourcePreferenceDto(
      preferred: <RuleSourcePreferenceItemDto>[
        RuleSourcePreferenceItemDto(
          pkgKey: 'com.example.pay',
          packId: 'pack.a',
        ),
      ],
      warnings: <String>[],
    );
    final writes = <({String pkgKey, String? packId})>[];
    final gateway = BridgeAutoRulesGateway(
      sourcePreferenceLoader: () async => prefs,
      sourcePreferenceSetter: ({required String pkgKey, String? packId}) async {
        writes.add((pkgKey: pkgKey, packId: packId));
        return prefs;
      },
    );
    expect(await gateway.loadSourcePreferences(), prefs);
    await gateway.setSourcePreference(
      pkgKey: 'com.example.pay',
      packId: 'pack.a',
    );
    await gateway.setSourcePreference(pkgKey: 'com.example.pay', packId: null);
    expect(writes, <({String pkgKey, String? packId})>[
      (pkgKey: 'com.example.pay', packId: 'pack.a'),
      (pkgKey: 'com.example.pay', packId: null),
    ]);

    final off = _app(
      key: 'sub:p:0',
      subscriptionId: 'p',
      scenes: const <RuleSceneDto>[],
    );
    expect(appHasScenes(off), isFalse);
    expect(appHasActiveRules(off), isFalse);
    final withScene = _app(
      key: 'sub:p:0',
      subscriptionId: 'p',
      scenes: <RuleSceneDto>[_scene('pay')],
    );
    expect(appHasScenes(withScene), isTrue);
    expect(appHasActiveRules(withScene), isTrue);
  });
}
