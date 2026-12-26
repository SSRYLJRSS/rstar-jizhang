// 规则管理网关：覆盖写回/回滚、已装匹配候选、分组排序（ADR-0082 §5.6/§5.7）。
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/pages/auto/auto_feed_defaults.dart';
import 'package:rstar_flutter/src/pages/auto/auto_rules_gateway.dart';
import 'package:rstar_flutter/src/pages/auto/auto_rules_overrides_file.dart';
import 'package:rstar_flutter/src/pages/auto/auto_subscription_gateway.dart';
import 'package:rstar_flutter/src/pages/auto/auto_subscription_parser.dart';
import 'package:rstar_flutter/src/pages/auto/rules_update_state.dart';
import 'package:rstar_flutter/src/platform/channel.dart';
import 'package:rstar_flutter/src/rust/api.dart';

const zh = RstarStringsZh();

RuleCatalogDto _catalog(List<RuleAppDto> apps, {String? warning}) =>
    RuleCatalogDto(
      schemaVersion: 1,
      apps: apps,
      overrides: OverridesStatusDto(loaded: warning == null, warning: warning),
    );

RuleAppDto _app({
  required String key,
  List<String> packages = const <String>['com.example.app'],
  List<String> probePackages = const <String>['com.example.app'],
  List<String> overrideKeys = const <String>['com.example.app'],
  bool visible = true,
  bool hasVersionConstraints = false,
  bool ignoreVersion = false,
  bool builtin = true,
  String? displayName,
  List<RuleModeDto> activeModes = const <RuleModeDto>[RuleModeDto.a11Y],
  List<RuleSceneDto> scenes = const <RuleSceneDto>[],
}) => RuleAppDto(
  key: key,
  packages: packages,
  probePackages: probePackages,
  overrideKeys: overrideKeys,
  watched: true,
  visibleInAppTab: visible,
  activeModes: activeModes,
  hasVersionConstraints: hasVersionConstraints,
  ignoreVersion: ignoreVersion,
  builtin: builtin,
  displayName: displayName,
  versionGroups: const <RuleVersionGroupDto>[],
  versionGroupFallback: false,
  scenes: scenes,
);

void main() {
  test('writeAppOverride 写文件 → 失效缓存 → 读回目录；保留旧注释', () async {
    final dir = await Directory.systemTemp.createTemp('rstar-gw-ov-');
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });
    final file = AutoOverridesFile(rulesDir: dir.path);
    await File(file.path).writeAsString('# keep me\n[meta]\nschema = 1\n');

    final events = <String>[];
    final nextCatalog = _catalog(<RuleAppDto>[_app(key: 'wechat')]);
    final gateway = BridgeAutoRulesGateway(
      rulesDirProvider: () async => dir.path,
      cacheInvalidator: () async {
        events.add('invalidate');
        return nextCatalog;
      },
      catalogLoader: () async {
        events.add('catalog');
        return nextCatalog;
      },
    );
    final app = _app(
      key: 'wechat',
      overrideKeys: const <String>['com.tencent.mm'],
      hasVersionConstraints: true,
    );
    final result = await gateway.writeAppOverride(
      app: app,
      ignoreVersion: true,
      scenes: <String, SceneOverrideValue>{
        'wechat.pay_success': SceneOverrideValue(
          enabled: false,
          modesOff: <RuleModeDto>{RuleModeDto.notice},
        ),
      },
    );
    expect(result, nextCatalog);
    expect(events, <String>['invalidate', 'catalog']);
    final text = await File(file.path).readAsString();
    expect(text, startsWith('[meta]\nschema = 1\n'));
    expect(text, contains('# keep me'));
    expect(text, contains('[app:com.tencent.mm]\nignore_version = 1'));
    expect(
      text,
      contains(
        '[scene:com.tencent.mm:wechat.pay_success]\nenabled = 0\nmodes_off = notice',
      ),
    );
  });

  test('无版本约束应用写 ignore_version=1 到全部 overrideKeys，关闭后清除', () async {
    final dir = await Directory.systemTemp.createTemp('rstar-gw-ov-none-');
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });
    final file = AutoOverridesFile(rulesDir: dir.path);
    final gateway = BridgeAutoRulesGateway(
      rulesDirProvider: () async => dir.path,
      cacheInvalidator: () async => _catalog(const <RuleAppDto>[]),
      catalogLoader: () async => _catalog(const <RuleAppDto>[]),
    );
    final app = _app(
      key: 'alipay',
      packages: const <String>['com.eg.android.AlipayGphone'],
      overrideKeys: const <String>[
        'com.eg.android.AlipayGphone',
        'com.alipay.alt',
      ],
      hasVersionConstraints: false,
    );
    await gateway.writeAppOverride(
      app: app,
      ignoreVersion: true,
      scenes: const <String, SceneOverrideValue>{},
    );
    final on = await File(file.path).readAsString();
    expect(
      on,
      contains('[app:com.eg.android.AlipayGphone]\nignore_version = 1'),
    );
    expect(on, contains('[app:com.alipay.alt]\nignore_version = 1'));

    await gateway.writeAppOverride(
      app: app,
      ignoreVersion: false,
      scenes: const <String, SceneOverrideValue>{},
    );
    final off = await File(file.path).readAsString();
    expect(off, '[meta]\nschema = 1\n');
  });

  test('writeAppOverride 写后失效/读回失败恢复旧文件；原无文件则删除', () async {
    final dir = await Directory.systemTemp.createTemp('rstar-gw-rb-');
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });
    final file = AutoOverridesFile(rulesDir: dir.path);
    await File(file.path).writeAsString('# old\n[meta]\nschema = 1\n');
    final oldBytes = await File(file.path).readAsBytes();

    var invalidateCalls = 0;
    var catalogCalls = 0;
    final failing = BridgeAutoRulesGateway(
      rulesDirProvider: () async => dir.path,
      cacheInvalidator: () async {
        invalidateCalls++;
        throw StateError('invalidate failed');
      },
      catalogLoader: () async {
        catalogCalls++;
        return _catalog(const <RuleAppDto>[]);
      },
    );
    await expectLater(
      failing.writeAppOverride(
        app: _app(
          key: 'wechat',
          overrideKeys: const <String>['com.tencent.mm'],
        ),
        ignoreVersion: true,
        scenes: const <String, SceneOverrideValue>{},
      ),
      throwsStateError,
    );
    expect(invalidateCalls, 1);
    expect(catalogCalls, 0);
    expect(await File(file.path).readAsBytes(), oldBytes);

    // 读回失败同样回滚（走 invalidate 成功 + catalog 失败）。
    final readFail = BridgeAutoRulesGateway(
      rulesDirProvider: () async => dir.path,
      cacheInvalidator: () async => _catalog(const <RuleAppDto>[]),
      catalogLoader: () async => throw StateError('catalog failed'),
    );
    await expectLater(
      readFail.writeAppOverride(
        app: _app(
          key: 'wechat',
          overrideKeys: const <String>['com.tencent.mm'],
        ),
        ignoreVersion: true,
        scenes: const <String, SceneOverrideValue>{},
      ),
      throwsStateError,
    );
    expect(await File(file.path).readAsBytes(), oldBytes);

    // 原来没有文件：失败后不留新文件。
    await File(file.path).delete();
    await expectLater(
      failing.writeAppOverride(
        app: _app(
          key: 'wechat',
          overrideKeys: const <String>['com.tencent.mm'],
        ),
        ignoreVersion: true,
        scenes: const <String, SceneOverrideValue>{},
      ),
      throwsStateError,
    );
    expect(await File(file.path).exists(), isFalse);
  });

  test('writeAppOverride 收到 BridgeError(RULE_ERR:...) 时回滚覆盖文件并透传错误', () async {
    final dir = await Directory.systemTemp.createTemp('rstar-gw-rule-err-');
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });
    final file = AutoOverridesFile(rulesDir: dir.path);
    await File(file.path).writeAsString('# orig\n[meta]\nschema = 1\n');
    final oldBytes = await File(file.path).readAsBytes();

    final failing = BridgeAutoRulesGateway(
      rulesDirProvider: () async => dir.path,
      cacheInvalidator: () async =>
          throw const BridgeError(message: 'RULE_ERR: invalid override'),
      catalogLoader: () async => _catalog(const <RuleAppDto>[]),
    );
    await expectLater(
      failing.writeAppOverride(
        app: _app(
          key: 'wechat',
          overrideKeys: const <String>['com.tencent.mm'],
        ),
        ignoreVersion: true,
        scenes: const <String, SceneOverrideValue>{},
      ),
      throwsA(
        isA<BridgeError>().having(
          (e) => e.message,
          'message',
          startsWith('RULE_ERR:'),
        ),
      ),
    );
    expect(await File(file.path).readAsBytes(), oldBytes);
  });

  test('writeAppOverride 写入本身失败不调用失效/读回', () async {
    final dir = await Directory.systemTemp.createTemp('rstar-gw-err-');
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });
    final blocker = File('${dir.path}${Platform.pathSeparator}blocked');
    await blocker.writeAsString('x');
    var called = 0;
    final gateway = BridgeAutoRulesGateway(
      rulesDirProvider: () async => blocker.path,
      cacheInvalidator: () async {
        called++;
        return _catalog(const <RuleAppDto>[]);
      },
      catalogLoader: () async {
        called++;
        return _catalog(const <RuleAppDto>[]);
      },
    );
    await expectLater(
      gateway.writeAppOverride(
        app: _app(
          key: 'wechat',
          overrideKeys: const <String>['com.tencent.mm'],
        ),
        ignoreVersion: true,
        scenes: const <String, SceneOverrideValue>{},
      ),
      throwsA(
        isA<AutoOverridesException>().having(
          (e) => e.code,
          'code',
          'storage_error',
        ),
      ),
    );
    expect(called, 0);
  });

  test(
    'matchInstalledApps：只送 visible 且 key 去重候选，probe 包与回退，forceRefresh 透传',
    () async {
      List<Map<String, Object?>>? sent;
      bool? sentForce;
      final gateway = BridgeAutoRulesGateway(
        installedMatcher: (apps, force) async {
          sent = apps;
          sentForce = force;
          return const InstalledAppsMatch(
            order: <String>['wechat', 'alipay'],
            apps: <InstalledAppStatus>[
              InstalledAppStatus(
                key: 'wechat',
                installed: true,
                versionName: '8.0.50',
                versionCode: 2800,
              ),
              InstalledAppStatus(key: 'alipay', installed: false),
            ],
            warning: 'truncated_by_native',
          );
        },
      );
      final catalog = _catalog(<RuleAppDto>[
        _app(
          key: 'wechat',
          probePackages: const <String>['com.tencent.mm'],
          packages: const <String>['com.tencent.mm'],
        ),
        // 重复 key 只保留第一个。
        _app(key: 'wechat', probePackages: const <String>['com.other']),
        _app(
          key: 'alipay',
          probePackages: const <String>['com.eg.android.AlipayGphone'],
        ),
        // probe_packages 为空：回退 packages 中的精确包名，跳过前缀 spec。
        _app(
          key: 'meituan',
          probePackages: const <String>[],
          packages: const <String>[
            'com.sankuai.',
            'com.sankuai.meituan',
            'com.sankuai.meituan',
          ],
        ),
        _app(key: 'hidden', visible: false),
      ]);
      final result = await gateway.matchInstalledApps(
        catalog: catalog,
        strings: zh,
        forceRefresh: true,
      );
      expect(sentForce, isTrue);
      expect(sent, isNotNull);
      expect(sent!.map((e) => e['key']).toList(), <String>[
        'wechat',
        'alipay',
        'meituan',
      ]);
      expect(sent!.first['probePackages'], <String>['com.tencent.mm']);
      expect(sent![1]['name'], isNotEmpty);
      expect(sent![2]['probePackages'], <String>['com.sankuai.meituan']);
      expect(result.failed, isFalse);
      expect(result.isInstalled('wechat'), isTrue);
      expect(result.isInstalled('alipay'), isFalse);
      expect(result.isInstalled('missing'), isFalse);
      expect(result.versionNameOf('wechat'), '8.0.50');
      expect(result.versionNameOf('alipay'), isNull);
      expect(result.warning, 'truncated_by_native');
      expect(result.truncated, isFalse);
    },
  );

  test('matchInstalledApps：原生失败/抛异常均返回失败结果，候选超 50 截断并告警', () async {
    var sentCount = 0;
    final failed = BridgeAutoRulesGateway(
      installedMatcher: (apps, force) async {
        sentCount = apps.length;
        return const InstalledAppsMatch(error: 'installed_apps_failed');
      },
    );
    final r1 = await failed.matchInstalledApps(
      catalog: _catalog(<RuleAppDto>[_app(key: 'wechat')]),
      strings: zh,
    );
    expect(r1.failed, isTrue);
    expect(r1.error, 'installed_apps_failed');
    expect(sentCount, 1);

    final thrown = BridgeAutoRulesGateway(
      installedMatcher: (apps, force) async => throw StateError('boom'),
    );
    final r2 = await thrown.matchInstalledApps(
      catalog: _catalog(<RuleAppDto>[_app(key: 'wechat')]),
      strings: zh,
    );
    expect(r2.failed, isTrue);
    expect(r2.error, 'installed_apps_failed');

    List<Map<String, Object?>>? sent;
    final many = BridgeAutoRulesGateway(
      installedMatcher: (apps, force) async {
        sent = apps;
        return const InstalledAppsMatch();
      },
    );
    final apps = <RuleAppDto>[
      for (var i = 54; i >= 0; i--)
        _app(key: 'k${i.toString().padLeft(2, '0')}'),
    ];
    final r3 = await many.matchInstalledApps(
      catalog: _catalog(apps),
      strings: zh,
    );
    expect(r3.failed, isFalse);
    expect(r3.truncated, isTrue);
    expect(sent, hasLength(50));
    expect(sent!.first['key'], 'k00');
    expect(sent!.last['key'], 'k49');
  });

  test(
    'loadAppIcons：只送 visible 且已装 key，probe 精确包名去重/跳 spec，forceRefresh 透传',
    () async {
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
      final catalog = _catalog(<RuleAppDto>[
        _app(key: 'wechat', probePackages: const <String>['com.tencent.mm']),
        _app(key: 'wechat', probePackages: const <String>['com.other']),
        _app(
          key: 'alipay',
          probePackages: const <String>['com.eg.android.AlipayGphone'],
        ),
        _app(key: 'hidden', visible: false),
        _app(
          key: 'meituan',
          probePackages: const <String>[
            'com.sankuai.',
            'com.sankuai.meituan',
            'com.sankuai.meituan',
            'bad pkg',
          ],
        ),
      ]);
      const match = InstalledMatchResult(
        apps: <String, InstalledAppStatus>{
          'wechat': InstalledAppStatus(key: 'wechat', installed: true),
          'alipay': InstalledAppStatus(key: 'alipay', installed: false),
          'hidden': InstalledAppStatus(key: 'hidden', installed: true),
          'meituan': InstalledAppStatus(key: 'meituan', installed: true),
        },
      );
      final icons = await gateway.loadAppIcons(
        catalog: catalog,
        match: match,
        forceRefresh: true,
      );
      expect(sentForce, isTrue);
      expect(sent!.map((e) => e['key']).toList(), <String>[
        'wechat',
        'meituan',
      ]);
      expect(sent!.first['probePackages'], <String>['com.tencent.mm']);
      expect(sent![1]['probePackages'], <String>['com.sankuai.meituan']);
      expect(icons['wechat'], <int>[9]);
    },
  );

  test('loadAppIcons：异常返回空 map；无已装候选不调用原生', () async {
    var calls = 0;
    final thrown = BridgeAutoRulesGateway(
      loadAppIcons: (items, force) async {
        calls++;
        throw StateError('boom');
      },
    );
    final catalog = _catalog(<RuleAppDto>[_app(key: 'wechat')]);
    const installed = InstalledMatchResult(
      apps: <String, InstalledAppStatus>{
        'wechat': InstalledAppStatus(key: 'wechat', installed: true),
      },
    );
    expect(
      await thrown.loadAppIcons(catalog: catalog, match: installed),
      isEmpty,
    );
    expect(calls, 1);
    expect(
      await thrown.loadAppIcons(
        catalog: catalog,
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
        catalog: catalog,
        match: const InstalledMatchResult(error: 'installed_apps_failed'),
      ),
      isEmpty,
    );
    expect(calls, 1);
  });

  test('groupRuleApps：可见过滤/去重/已装在前/原生 order 排序/缺失稳定', () {
    final catalog = _catalog(<RuleAppDto>[
      _app(key: 'a'),
      _app(key: 'hidden', visible: false),
      _app(key: 'b'),
      _app(key: 'a'),
      _app(key: 'c'),
      _app(key: 'd'),
      _app(key: 'e'),
    ]);
    const match = InstalledMatchResult(
      order: <String>['e', 'b', 'a', 'd'],
      apps: <String, InstalledAppStatus>{
        'a': InstalledAppStatus(key: 'a', installed: true),
        'b': InstalledAppStatus(key: 'b', installed: false),
        'c': InstalledAppStatus(key: 'c', installed: true),
        'd': InstalledAppStatus(key: 'd', installed: false),
        'e': InstalledAppStatus(key: 'e', installed: true),
      },
    );
    final grouped = groupRuleApps(catalog, match);
    // 已装：e(order0) → a(order2) → c(缺失原生顺序，排后按目录序)。
    expect(grouped.installed.map((e) => e.key).toList(), <String>[
      'e',
      'a',
      'c',
    ]);
    // 未装：b(order1) → d(order3)。
    expect(grouped.notInstalled.map((e) => e.key).toList(), <String>['b', 'd']);
  });

  test('groupRuleApps：检测失败时全部归未检测并保持目录顺序', () {
    final catalog = _catalog(<RuleAppDto>[
      _app(key: 'a'),
      _app(key: 'b'),
      _app(key: 'hidden', visible: false),
      _app(key: 'c'),
    ]);
    const match = InstalledMatchResult(
      error: 'installed_apps_failed',
      order: <String>['c', 'b', 'a'],
      apps: <String, InstalledAppStatus>{
        'a': InstalledAppStatus(key: 'a', installed: true),
      },
    );
    final grouped = groupRuleApps(catalog, match);
    expect(grouped.installed, isEmpty);
    expect(grouped.notInstalled.map((e) => e.key).toList(), <String>[
      'a',
      'b',
      'c',
    ]);
  });

  test('catalogHasActiveRules：系统空壳行不算规则，仅可见且有场景和活动方式的订阅行生效；场景全关仍可进详情', () {
    const keys = <String>[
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
    final systemRows = <RuleAppDto>[
      for (final key in keys)
        _app(key: key, activeModes: const <RuleModeDto>[]),
    ];
    expect(catalogHasActiveRules(_catalog(systemRows)), isFalse);
    expect(systemRows.every((app) => !appHasActiveRules(app)), isTrue);

    const scene = RuleSceneDto(
      id: 'example.pay',
      aliases: <String>[],
      enabled: true,
      modes: <RuleModeStateDto>[
        RuleModeStateDto(mode: RuleModeDto.a11Y, enabled: true),
      ],
      versions: <RuleVersionDto>[],
      name: '示例支付',
      source: 'subscription',
    );
    final hidden = _app(
      key: 'hidden.sub',
      visible: false,
      builtin: false,
      scenes: <RuleSceneDto>[scene],
    );
    expect(catalogHasActiveRules(_catalog(<RuleAppDto>[hidden])), isFalse);

    final active = _app(
      key: 'visible.sub',
      builtin: false,
      scenes: <RuleSceneDto>[scene],
    );
    expect(appHasActiveRules(active), isTrue);
    expect(catalogHasActiveRules(_catalog(<RuleAppDto>[active])), isTrue);

    const offScene = RuleSceneDto(
      id: 'example.pay.off',
      aliases: <String>[],
      enabled: false,
      modes: <RuleModeStateDto>[
        RuleModeStateDto(mode: RuleModeDto.a11Y, enabled: true),
      ],
      versions: <RuleVersionDto>[],
      name: '示例支付（已关闭）',
      source: 'subscription',
    );
    final allScenesOff = _app(
      key: 'visible.sub.off',
      builtin: false,
      activeModes: const <RuleModeDto>[],
      scenes: <RuleSceneDto>[offScene],
    );
    expect(appHasActiveRules(allScenesOff), isFalse);
    expect(
      catalogHasActiveRules(_catalog(<RuleAppDto>[allScenesOff])),
      isFalse,
    );
    expect(appHasScenes(allScenesOff), isTrue);
    expect(
      appHasScenes(_app(key: 'shell.off', activeModes: const <RuleModeDto>[])),
      isFalse,
    );
  });

  test('loadAutoApps / setAppEnabled 透传，disabledAutoAppKeys 收集关闭项', () async {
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
  test('writeAppOverride 转发 appKey/versionGroup 三态；内置不管理 version 段', () async {
    final dir = await Directory.systemTemp.createTemp('rstar-gw-vg-');
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });
    final file = AutoOverridesFile(rulesDir: dir.path);
    const appKey = 'sub:example.pack:0';
    const a =
        'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
    const b =
        'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
    final nextCatalog = _catalog(<RuleAppDto>[
      _app(
        key: appKey,
        packages: const <String>['com.example.pay'],
        overrideKeys: const <String>['com.example.pay'],
        builtin: false,
        hasVersionConstraints: true,
      ),
    ]);
    final gateway = BridgeAutoRulesGateway(
      rulesDirProvider: () async => dir.path,
      cacheInvalidator: () async => nextCatalog,
      catalogLoader: () async => nextCatalog,
    );
    final subApp = _app(
      key: appKey,
      packages: const <String>['com.example.pay'],
      overrideKeys: const <String>['com.example.pay'],
      builtin: false,
      hasVersionConstraints: true,
    );
    await File(file.path).writeAsString(
      '[meta]\nschema = 1\n[app:com.example.pay]\nignore_version = 1\n'
      '[version:$appKey]\nversion_group = $a\n',
    );
    // null：切换 ignore 时原样保留版本选择段。
    await gateway.writeAppOverride(
      app: subApp,
      ignoreVersion: false,
      scenes: const <String, SceneOverrideValue>{},
      versionGroup: null,
    );
    var content = await File(file.path).readAsString();
    expect(content, contains('[version:$appKey]\nversion_group = $a'));
    expect(content, isNot(contains('[app:com.example.pay]')));
    // 64hex：删除旧段并在末尾写规范段。
    await gateway.writeAppOverride(
      app: subApp,
      ignoreVersion: true,
      scenes: const <String, SceneOverrideValue>{},
      versionGroup: b,
    );
    content = await File(file.path).readAsString();
    expect(content, isNot(contains('version_group = $a')));
    expect(content, endsWith('[version:$appKey]\nversion_group = $b\n'));
    expect(content, contains('[app:com.example.pay]\nignore_version = 1'));
    // auto：删除目标段。
    await gateway.writeAppOverride(
      app: subApp,
      ignoreVersion: false,
      scenes: const <String, SceneOverrideValue>{},
      versionGroup: 'auto',
    );
    content = await File(file.path).readAsString();
    expect(content, '[meta]\nschema = 1\n');

    // 内置应用即使收到 versionGroup 也不管理/删除任何 version 段。
    await File(file.path).writeAsString(
      '# keep\n[meta]\nschema = 1\n[version:$appKey]\nversion_group = $a\n',
    );
    final builtin = _app(
      key: 'wechat',
      packages: const <String>['com.tencent.mm'],
      overrideKeys: const <String>['com.tencent.mm'],
      builtin: true,
      hasVersionConstraints: true,
    );
    await gateway.writeAppOverride(
      app: builtin,
      ignoreVersion: true,
      scenes: const <String, SceneOverrideValue>{},
      versionGroup: 'auto',
    );
    content = await File(file.path).readAsString();
    expect(content, contains('# keep'));
    expect(content, contains('[version:$appKey]\nversion_group = $a'));
    expect(content, contains('[app:com.tencent.mm]\nignore_version = 1'));
  });

  test('BridgeAutoRulesGateway 来源偏好读写转发 bridge 回调', () async {
    const prefDto = RuleSourcePreferenceDto(
      preferred: <RuleSourcePreferenceItemDto>[
        RuleSourcePreferenceItemDto(
          pkgKey: 'com.example.pay',
          packId: 'pack.a',
        ),
      ],
      warnings: <String>[],
    );
    var loadCalls = 0;
    final setCalls = <({String pkgKey, String? packId})>[];
    final gateway = BridgeAutoRulesGateway(
      sourcePreferenceLoader: () async {
        loadCalls++;
        return prefDto;
      },
      sourcePreferenceSetter: ({required String pkgKey, String? packId}) async {
        setCalls.add((pkgKey: pkgKey, packId: packId));
        return prefDto;
      },
    );
    expect(await gateway.loadSourcePreferences(), prefDto);
    expect(loadCalls, 1);
    expect(
      await gateway.setSourcePreference(
        pkgKey: 'com.example.pay',
        packId: 'pack.a',
      ),
      prefDto,
    );
    await gateway.setSourcePreference(pkgKey: 'com.example.pay', packId: null);
    expect(setCalls, <({String pkgKey, String? packId})>[
      (pkgKey: 'com.example.pay', packId: 'pack.a'),
      (pkgKey: 'com.example.pay', packId: null),
    ]);
  });

  test('BridgeAutoSubscriptionGateway 官方归档列表/恢复写状态', () async {
    const dto = RuleSubscriptionDto(
      id: kOfficialPackId,
      fileKey: 'official-key',
      displayName: kOfficialPackDisplayName,
      packName: 'Official Rules',
      version: 2,
      enabled: true,
      valid: true,
      errorCode: null,
      sourceKind: 'link',
      sourceUrl: officialUrl,
      sourceFileName: null,
      updateBaseUrl: null,
      importedAtMs: 100,
      updatedAtMs: 200,
      appCount: 1,
      ruleCount: 1,
    );
    const archiveDto = RuleSubscriptionArchiveDto(
      version: 2,
      packName: 'Official Rules',
      packSha256:
          'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
      appCount: 1,
      ruleCount: 1,
    );
    final store = _MemoryStore(
      RulesUpdateState.defaults()
        ..official.installed = true
        ..official.importedVersion = 3
        ..subscriptions[kOfficialPackId] = const SubscriptionUpdateState(
          autoUpdate: true,
        ),
    );
    final listCalls = <String>[];
    final restoreCalls = <({String packId, int version})>[];
    var reloadCalls = 0;
    final gateway = BridgeAutoSubscriptionGateway(
      rulesDirProvider: () async => 'C:/synthetic/rules',
      archivesLister: ({required String packId}) async {
        listCalls.add(packId);
        return <RuleSubscriptionArchiveDto>[archiveDto];
      },
      archiveRestorer: ({required String packId, required int version}) async {
        restoreCalls.add((packId: packId, version: version));
        return dto;
      },
      reloader: () async {
        reloadCalls++;
        return SubscriptionsReloadDto(
          snapshotVersion: BigInt.from(9),
          packCount: 1,
          watch: const <String>[],
          notice: const <String>[],
          ocr: const <String>[],
          warnings: const <String>['file 1: warning'],
        );
      },
      updateStateStoreOverride: store,
    );

    final archives = await gateway.listOfficialSubscriptionArchives(
      packId: kOfficialPackId,
    );
    expect(listCalls, <String>[kOfficialPackId]);
    expect(archives, <RuleSubscriptionArchiveDto>[archiveDto]);

    final restored = await gateway.restoreOfficialSubscriptionArchive(
      packId: kOfficialPackId,
      version: 2,
    );
    expect(restoreCalls.single, (packId: kOfficialPackId, version: 2));
    expect(restored.snapshotVersion, 9);
    final state = store.state;
    expect(state.official.installed, isTrue);
    expect(state.official.firstImportPending, isFalse);
    expect(state.official.importedVersion, 2);
    expect(state.subscriptionFor(kOfficialPackId).autoUpdate, isFalse);
    expect(state.official.updateHistory.last.result, 'restored');
    expect(state.official.updateHistory.last.version, 2);
    expect(reloadCalls, 1);
  });

  test('P2-2: 同版本归档恢复不关闭自动更新且不追加 restored 历史', () async {
    const dto = RuleSubscriptionDto(
      id: kOfficialPackId,
      fileKey: 'official-key',
      displayName: kOfficialPackDisplayName,
      packName: 'Official Rules',
      version: 3,
      enabled: true,
      valid: true,
      errorCode: null,
      sourceKind: 'link',
      sourceUrl: officialUrl,
      sourceFileName: null,
      updateBaseUrl: null,
      importedAtMs: 100,
      updatedAtMs: 200,
      appCount: 1,
      ruleCount: 1,
    );
    final store = _MemoryStore(
      RulesUpdateState.defaults()
        ..official.installed = true
        ..official.importedVersion = 3
        ..subscriptions[kOfficialPackId] = const SubscriptionUpdateState(
          autoUpdate: true,
        ),
    );
    final gateway = BridgeAutoSubscriptionGateway(
      rulesDirProvider: () async => 'C:/synthetic/rules',
      archiveRestorer: ({required String packId, required int version}) async =>
          dto,
      reloader: () async => SubscriptionsReloadDto(
        snapshotVersion: BigInt.from(10),
        packCount: 1,
        watch: const <String>[],
        notice: const <String>[],
        ocr: const <String>[],
        warnings: const <String>[],
      ),
      updateStateStoreOverride: store,
    );
    final res = await gateway.restoreOfficialSubscriptionArchive(
      packId: kOfficialPackId,
      version: 3,
    );
    expect(res.snapshotVersion, 10);
    expect(store.state.subscriptionFor(kOfficialPackId).autoUpdate, isTrue);
    expect(store.state.official.updateHistory, isEmpty);
  });

  test('BridgeAutoSubscriptionGateway 恢复/归档错误码透传', () async {
    final gateway = BridgeAutoSubscriptionGateway(
      rulesDirProvider: () async => 'C:/synthetic/rules',
      archivesLister: ({required String packId}) async =>
          throw const BridgeError(message: 'RULE_ERR:archive_corrupt'),
      archiveRestorer: ({required String packId, required int version}) async =>
          throw const BridgeError(message: 'RULE_ERR:archive_corrupt'),
      updateStateStoreOverride: _MemoryStore(RulesUpdateState.defaults()),
    );
    await expectLater(
      gateway.listOfficialSubscriptionArchives(packId: kOfficialPackId),
      throwsA(
        isA<AutoSubException>().having(
          (AutoSubException e) => e.code,
          'code',
          'archive_corrupt',
        ),
      ),
    );
    await expectLater(
      gateway.restoreOfficialSubscriptionArchive(
        packId: kOfficialPackId,
        version: 2,
      ),
      throwsA(
        isA<AutoSubException>().having(
          (AutoSubException e) => e.code,
          'code',
          'archive_corrupt',
        ),
      ),
    );
  });
}

class _MemoryStore extends RulesUpdateStateStore {
  _MemoryStore(this.state);

  RulesUpdateState state;

  @override
  Future<String> stateFilePath() async => 'memory://rules_update_state.json';

  @override
  Future<RulesUpdateLoadResult> load() async =>
      RulesUpdateLoadResult(state: state.copy());

  @override
  Future<void> save(RulesUpdateState next) async {
    state = next.copy();
  }
}
