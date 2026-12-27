import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/pages/auto/auto_app_aggregator.dart';
import 'package:rstar_flutter/src/pages/auto/auto_app_names.dart';
import 'package:rstar_flutter/src/pages/auto/auto_rules_gateway.dart';
import 'package:rstar_flutter/src/pages/auto/auto_subscription_models.dart';
import 'package:rstar_flutter/src/platform/channel.dart';
import 'package:rstar_flutter/src/rust/api.dart';

import 'support/auto_rules_fakes.dart';

RuleAppDto _canonicalApp(String key, {List<RuleSceneDto> scenes = const []}) =>
    ruleAppDto(
      key: key,
      packages: canonicalPackagesForApp(key),
      probePackages: canonicalProbePackagesForApp(key),
      overrideKeys: canonicalPackagesForApp(key),
      builtin: true,
      scenes: scenes,
    );

List<String> _exact(List<String> packages) =>
    packages.where((String spec) => !spec.endsWith('.')).toList();

RuleAppDto _subApp(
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
  bool ignoreVersion = false,
}) => ruleAppDto(
  key: 'sub:$packId:$index',
  packages: packages,
  probePackages: _exact(packages),
  overrideKeys: overrideKeys ?? _exact(packages),
  builtin: false,
  subscriptionId: packId,
  hasVersionConstraints: hasVersionConstraints,
  versionGroups: versionGroups,
  selectedVersionGroup: selectedVersionGroup,
  ignoreVersion: ignoreVersion,
  activeModes: activeModes,
  scenes: scenes ?? <RuleSceneDto>[sceneDto(id: 'pay', source: 'subscription')],
);

SubscriptionEntry _entry(
  String packId, {
  int importedAtMs = 1000,
  bool enabled = true,
  bool valid = true,
  String? id,
  List<String?> appNames = const <String?>[],
}) => subscriptionEntry(
  fileKey: 'file-$packId',
  id: id ?? packId,
  displayName: 'Subscription $packId',
  importedAtMs: importedAtMs,
  enabled: enabled,
  valid: valid,
  meta: SubscriptionPackMeta(appNamesByIndex: appNames),
);

RuleCatalogDto _catalog(
  List<RuleAppDto> extra, {
  List<String> canonicalKeys = kCanonicalAppKeys,
}) => catalogDto(<RuleAppDto>[
  for (final key in canonicalKeys) _canonicalApp(key),
  ...extra,
]);

RuleSourcePreferenceDto _prefs(Map<String, String> values) =>
    RuleSourcePreferenceDto(
      preferred: <RuleSourcePreferenceItemDto>[
        for (final entry in values.entries)
          RuleSourcePreferenceItemDto(pkgKey: entry.key, packId: entry.value),
      ],
      warnings: const <String>[],
    );

InstalledMatchResult _match(Map<String, InstalledAppStatus> apps) =>
    InstalledMatchResult(order: apps.keys.toList(), apps: apps);

List<RuleSceneDto> _offScene(String id) => <RuleSceneDto>[
  sceneDto(id: id, enabled: false, source: 'subscription'),
];

void main() {
  test('packageSpecContains 与大小写口径', () {
    expect(packageSpecContains('com.example.', 'com.example.a'), isTrue);
    expect(packageSpecContains('com.example.', 'com.example.'), isTrue);
    expect(packageSpecContains('com.example.a', 'com.example.'), isFalse);
    expect(packageSpecContains('com.Example.', 'com.example.a'), isFalse);
  });

  test('10 canonical 全建组且 primaryPkg 不用于 canonical 展示', () {
    final groups = buildAggregatedRuleApps(
      catalog: _catalog(const <RuleAppDto>[]),
      entries: const <SubscriptionEntry>[],
      sourcePreferences: _prefs(const <String, String>{}),
      disabledKeys: const <String>{},
    );
    expect(
      groups.where((AggregatedRuleApp group) => group.builtinApp),
      hasLength(10),
    );
    expect(
      groups.take(10).map((AggregatedRuleApp group) => group.appKey),
      kCanonicalAppKeys,
    );
    expect(
      groups.every((AggregatedRuleApp group) => group.primaryPkg.isEmpty),
      isTrue,
    );
  });

  test('primaryPkg 第三方最小精确包最小前缀且回退不暴露 custom 前缀', () {
    final entries = <SubscriptionEntry>[
      _entry('a', appNames: const <String?>[null, '  Alpha rules  ', 'Later']),
      _entry('b'),
    ];
    final groups = buildAggregatedRuleApps(
      catalog: _catalog(<RuleAppDto>[
        _subApp('a', 1, const <String>['com.zeta.pay', 'com.alpha.pay']),
        _subApp('b', 0, const <String>['com.vendor.']),
      ]),
      entries: entries,
      sourcePreferences: _prefs(const <String, String>{}),
      disabledKeys: const <String>{},
    );
    final exactGroup = groups.firstWhere(
      (AggregatedRuleApp group) => group.appKey == 'custom:com.alpha.pay',
    );
    expect(exactGroup.primaryPkg, 'com.alpha.pay');
    expect(exactGroup.customDisplayName, 'Alpha rules');
    expect(exactGroup.customDisplayName, isNot(startsWith('custom:')));
    expect(exactGroup.packages, <String>['com.zeta.pay', 'com.alpha.pay']);

    final prefixGroup = groups.firstWhere(
      (AggregatedRuleApp group) => group.appKey == 'custom:com.vendor.',
    );
    expect(prefixGroup.primaryPkg, 'com.vendor.');
    expect(prefixGroup.customDisplayName, isNull);
  });

  test('switchKeys 三例与最小反链', () {
    final prefixExact =
        buildAggregatedRuleApps(
          catalog: _catalog(<RuleAppDto>[
            _subApp('p1', 0, const <String>['com.example.', 'com.example.a']),
          ]),
          entries: <SubscriptionEntry>[_entry('p1')],
          sourcePreferences: _prefs(const <String, String>{}),
          disabledKeys: const <String>{},
        ).firstWhere(
          (AggregatedRuleApp group) => group.appKey == 'custom:com.example.a',
        );
    expect(prefixExact.switchKeys, <String>['com.example.']);

    final meituan = buildAggregatedRuleApps(
      catalog: _catalog(<RuleAppDto>[
        _subApp('mt', 0, const <String>[
          'com.sankuai.',
          'com.sankuai.meituan',
          'com.dianping.v1',
        ]),
      ]),
      entries: <SubscriptionEntry>[_entry('mt')],
      sourcePreferences: _prefs(const <String, String>{}),
      disabledKeys: const <String>{},
    ).firstWhere((AggregatedRuleApp group) => group.appKey == 'meituan');
    expect(meituan.switchKeys, <String>['meituan']);

    final wechat = buildAggregatedRuleApps(
      catalog: _catalog(<RuleAppDto>[
        _subApp('wx', 0, const <String>['com.tencent.mm', 'com.vendor.']),
      ]),
      entries: <SubscriptionEntry>[_entry('wx')],
      sourcePreferences: _prefs(const <String, String>{}),
      disabledKeys: const <String>{},
    ).firstWhere((AggregatedRuleApp group) => group.appKey == 'wechat');
    expect(wechat.switchKeys, <String>['wechat', 'com.vendor.']);
  });

  test('packageSlots 构造顺序与全量 label', () {
    final s = stringsOfCurrentLocale();
    final groups = buildAggregatedRuleApps(
      catalog: _catalog(<RuleAppDto>[
        _subApp('tao', 0, const <String>[
          'com.taobao.taobao',
          'com.tmall.wireless',
        ]),
        _subApp('mt', 0, const <String>[
          'com.sankuai.meituan',
          'com.dianping.v1',
        ]),
        _subApp('jd', 0, const <String>[
          'com.jingdong.app.mall',
          'com.jd.jrapp',
          'com.jd.waimai',
        ]),
        _subApp('dy', 0, const <String>['com.ss.android.ugc.aweme']),
      ]),
      entries: <SubscriptionEntry>[
        _entry('tao'),
        _entry('mt'),
        _entry('jd'),
        _entry('dy'),
      ],
      sourcePreferences: _prefs(const <String, String>{}),
      disabledKeys: const <String>{},
    );
    Map<String, String> labels(String key) => <String, String>{
      for (final slot
          in groups
              .firstWhere((AggregatedRuleApp group) => group.appKey == key)
              .packageSlots)
        slot.pkgSpec: slot.label,
    };
    expect(labels('taobao')['com.taobao.taobao'], s.autoClientTaobao);
    expect(labels('taobao')['com.tmall.wireless'], s.autoClientTmall);
    expect(labels('meituan')['com.sankuai.meituan'], s.autoClientMeituan);
    expect(labels('meituan')['com.dianping.v1'], s.autoClientDianping);
    expect(labels('meituan')['com.sankuai.'], s.autoClientMeituanOther);
    expect(labels('jd')['com.jingdong.app.mall'], s.autoAppJd);
    expect(labels('jd')['com.jd.jrapp'], s.autoClientJdJr);
    expect(labels('jd')['com.jd.waimai'], s.autoClientJdWaimai);
    expect(labels('douyin')['com.ss.android.ugc.aweme'], s.autoAppDouyin);
    expect(labels('douyin')['com.ss.android.ugc.'], s.autoClientDouyinOther);
    expect(labels('taobao')['com.taobao.taobao'], isNot(contains('custom:')));
  });

  test('shadowedMoreSpecificPrefs 更长前缀遮蔽较短前缀', () {
    final group = buildAggregatedRuleApps(
      catalog: _catalog(<RuleAppDto>[
        _subApp('mt', 0, const <String>['com.sankuai.meituan']),
      ]),
      entries: <SubscriptionEntry>[_entry('mt')],
      sourcePreferences: _prefs(<String, String>{'com.sankuai.meituan.': 'mt'}),
      disabledKeys: const <String>{},
    ).firstWhere((AggregatedRuleApp group) => group.appKey == 'meituan');
    final prefixSpecs = group.packageSlots
        .where((PackageSlot slot) => slot.isPrefixFallback)
        .map((PackageSlot slot) => slot.pkgSpec)
        .toList();
    expect(prefixSpecs, <String>['com.sankuai.meituan.', 'com.sankuai.']);
    final narrow = group.packageSlots.firstWhere(
      (PackageSlot slot) => slot.pkgSpec == 'com.sankuai.meituan.',
    );
    final wide = group.packageSlots.firstWhere(
      (PackageSlot slot) => slot.pkgSpec == 'com.sankuai.',
    );
    expect(narrow.preferredPackId, 'mt');
    expect(wide.preferredPackId, isNull);
    expect(wide.shadowedMoreSpecificPrefs, <String>['com.sankuai.meituan.']);
  });

  test('有效订阅含停用按统一订阅序排列且 activeSources 排除停用', () {
    final groups = buildAggregatedRuleApps(
      catalog: _catalog(<RuleAppDto>[
        _subApp('b', 0, const <String>['com.tencent.mm']),
        _subApp('a', 0, const <String>['com.tencent.mm']),
        _subApp('off', 0, const <String>['com.tencent.mm']),
      ]),
      entries: <SubscriptionEntry>[
        _entry('b', importedAtMs: 1000),
        _entry('a', importedAtMs: 1000),
        _entry('off', importedAtMs: 1000, enabled: false),
      ],
      sourcePreferences: _prefs(const <String, String>{}),
      disabledKeys: const <String>{},
    );
    final wechat = groups.firstWhere(
      (AggregatedRuleApp group) => group.appKey == 'wechat',
    );
    expect(
      wechat.allSources.map((AggregatedRuleSource source) => source.packId),
      <String>['a', 'b', 'off'],
    );
    expect(
      wechat.activeSources.map((AggregatedRuleSource source) => source.packId),
      <String>['a', 'b'],
    );
    expect(wechat.hasEnabledRules, isTrue);
  });

  test('same_timestamp_pack_id_tie_break', () {
    final groups = buildAggregatedRuleApps(
      catalog: _catalog(<RuleAppDto>[
        _subApp('b', 0, const <String>['com.tencent.mm']),
        _subApp('a', 1, const <String>['com.tencent.mm']),
        _subApp('a', 0, const <String>['com.tencent.mm']),
        _subApp('c', 0, const <String>['com.tencent.mm']),
      ]),
      entries: <SubscriptionEntry>[
        _entry('c', importedAtMs: 500),
        _entry('b', importedAtMs: 1000),
        _entry('a', importedAtMs: 1000),
      ],
      sourcePreferences: _prefs(const <String, String>{}),
      disabledKeys: const <String>{},
    );
    final wechat = groups.firstWhere(
      (AggregatedRuleApp group) => group.appKey == 'wechat',
    );
    expect(
      wechat.allSources.map(
        (AggregatedRuleSource source) => '${source.packId}:${source.appIndex}',
      ),
      <String>['c:0', 'a:0', 'a:1', 'b:0'],
    );
  });

  test(
    'prefix_bridged_third_party_sources_all_in_all_sources_frozen_order',
    () {
      final groups = buildAggregatedRuleApps(
        catalog: _catalog(<RuleAppDto>[
          _subApp('A', 0, const <String>['com.vendor.a']),
          _subApp('B', 0, const <String>['com.vendor.']),
          _subApp('C', 0, const <String>['com.vendor.b']),
        ]),
        entries: <SubscriptionEntry>[
          _entry('A', importedAtMs: 300),
          _entry('B', importedAtMs: 100),
          _entry('C', importedAtMs: 200),
        ],
        sourcePreferences: _prefs(const <String, String>{}),
        disabledKeys: const <String>{},
      );
      final group = groups.firstWhere(
        (AggregatedRuleApp item) => item.appKey == 'custom:com.vendor.a',
      );
      expect(
        group.allSources.map((AggregatedRuleSource source) => source.packId),
        <String>['B', 'C', 'A'],
      );
      expect(group.packages, <String>[
        'com.vendor.',
        'com.vendor.b',
        'com.vendor.a',
      ]);
    },
  );

  test(
    'canonical_group_extra_third_party_package_in_active_sources_and_form_b',
    () {
      final groups = buildAggregatedRuleApps(
        catalog: _catalog(<RuleAppDto>[
          _subApp('jd-extra', 0, const <String>[
            'com.jingdong.app.mall',
            'com.vendor.pay',
          ]),
        ]),
        entries: <SubscriptionEntry>[_entry('jd-extra')],
        sourcePreferences: _prefs(const <String, String>{}),
        disabledKeys: const <String>{},
      );
      final jd = groups.firstWhere(
        (AggregatedRuleApp group) => group.appKey == 'jd',
      );
      expect(jd.activeSources, hasLength(1));
      expect(jd.activeSources.single.packId, 'jd-extra');
      expect(jd.hasUniformCoverage, isFalse);
      expect(
        jd.packageSlots.any(
          (PackageSlot slot) => slot.pkgSpec == 'com.vendor.pay',
        ),
        isTrue,
      );
      final vendorSlot = jd.packageSlots.firstWhere(
        (PackageSlot slot) => slot.pkgSpec == 'com.vendor.pay',
      );
      expect(vendorSlot.effectiveSource?.packId, 'jd-extra');
    },
  );

  test('hasUniformCoverage 单前缀加精确子包进 Form B 与 0 来源为 false', () {
    final groups = buildAggregatedRuleApps(
      catalog: _catalog(<RuleAppDto>[
        _subApp('wide', 0, const <String>['com.vendor.']),
        _subApp('child', 0, const <String>['com.vendor.a']),
      ]),
      entries: <SubscriptionEntry>[_entry('wide'), _entry('child')],
      sourcePreferences: _prefs(const <String, String>{}),
      disabledKeys: const <String>{},
    );
    final custom = groups.firstWhere(
      (AggregatedRuleApp group) => !group.builtinApp,
    );
    expect(
      custom.packageSlots.map((PackageSlot slot) => slot.pkgSpec),
      <String>['com.vendor.a', 'com.vendor.'],
    );
    expect(custom.activeSources, hasLength(2));
    expect(custom.hasUniformCoverage, isFalse);

    final none = buildAggregatedRuleApps(
      catalog: _catalog(const <RuleAppDto>[]),
      entries: const <SubscriptionEntry>[],
      sourcePreferences: _prefs(const <String, String>{}),
      disabledKeys: const <String>{},
    ).first;
    expect(none.hasEnabledRules, isFalse);
    expect(none.hasUniformCoverage, isFalse);
  });

  test('全部场景关闭保留 activeSources 与 usableSources 且不算无规则', () {
    final groups = buildAggregatedRuleApps(
      catalog: _catalog(<RuleAppDto>[
        _subApp(
          'off-scenes',
          0,
          const <String>['com.tencent.mm'],
          scenes: _offScene('pay'),
          activeModes: const <RuleModeDto>[],
        ),
      ]),
      entries: <SubscriptionEntry>[_entry('off-scenes')],
      sourcePreferences: _prefs(const <String, String>{}),
      disabledKeys: const <String>{},
    );
    final wechat = groups.firstWhere(
      (AggregatedRuleApp group) => group.appKey == 'wechat',
    );
    expect(wechat.activeSources, hasLength(1));
    expect(wechat.usableSources, hasLength(1));
    expect(wechat.hasEnabledRules, isTrue);
    expect(wechat.packageSlots.single.effectiveSource?.packId, 'off-scenes');
    expect(appHasActiveRules(wechat.activeSources.single.ruleApp), isFalse);
  });

  test('有效来源停用无效或被 canonical 覆盖的边界', () {
    final groups = buildAggregatedRuleApps(
      catalog: _catalog(<RuleAppDto>[
        _subApp('ok', 0, const <String>['com.tencent.mm']),
        _subApp('disabled', 0, const <String>['com.tencent.mm']),
        _subApp('invalid', 0, const <String>['com.tencent.mm']),
        _subApp('empty-scenes', 0, const <String>[
          'com.tencent.mm',
        ], scenes: const <RuleSceneDto>[]),
      ]),
      entries: <SubscriptionEntry>[
        _entry('ok'),
        _entry('disabled', enabled: false),
        _entry('invalid', valid: false),
        _entry('empty-scenes'),
      ],
      sourcePreferences: _prefs(const <String, String>{}),
      disabledKeys: const <String>{},
    );
    final wechat = groups.firstWhere(
      (AggregatedRuleApp group) => group.appKey == 'wechat',
    );
    expect(
      wechat.allSources.map((AggregatedRuleSource source) => source.packId),
      <String>['disabled', 'empty-scenes', 'ok'],
    );
    expect(
      wechat.activeSources.map((AggregatedRuleSource source) => source.packId),
      <String>['ok'],
    );
  });

  test('AppDisabledState 全矩阵与 canonical 加额外第三方包三态', () {
    AggregatedRuleApp wechatGroup(Set<String> disabled) =>
        buildAggregatedRuleApps(
          catalog: _catalog(<RuleAppDto>[
            _subApp('wx', 0, const <String>['com.tencent.mm']),
          ]),
          entries: <SubscriptionEntry>[_entry('wx')],
          sourcePreferences: _prefs(const <String, String>{}),
          disabledKeys: disabled,
        ).firstWhere((AggregatedRuleApp group) => group.appKey == 'wechat');
    expect(
      wechatGroup(<String>{'wechat'}).disabledState,
      AppDisabledState.disabled,
    );

    AggregatedRuleApp meituanGroup(Set<String> disabled) =>
        buildAggregatedRuleApps(
          catalog: _catalog(<RuleAppDto>[
            _subApp('mt', 0, const <String>['com.sankuai.meituan']),
          ]),
          entries: <SubscriptionEntry>[_entry('mt')],
          sourcePreferences: _prefs(const <String, String>{}),
          disabledKeys: disabled,
        ).firstWhere((AggregatedRuleApp group) => group.appKey == 'meituan');
    expect(
      meituanGroup(<String>{'meituan'}).disabledState,
      AppDisabledState.disabled,
    );

    AggregatedRuleApp prefixGroup(Set<String> disabled) =>
        buildAggregatedRuleApps(
          catalog: _catalog(<RuleAppDto>[
            _subApp('p', 0, const <String>['com.example.']),
          ]),
          entries: <SubscriptionEntry>[_entry('p')],
          sourcePreferences: _prefs(const <String, String>{}),
          disabledKeys: disabled,
        ).firstWhere((AggregatedRuleApp group) => !group.builtinApp);
    expect(
      prefixGroup(<String>{'com.example.'}).disabledState,
      AppDisabledState.disabled,
    );
    expect(
      prefixGroup(<String>{'com.example.a'}).disabledState,
      AppDisabledState.partial,
    );

    AggregatedRuleApp exactGroup(Set<String> disabled) =>
        buildAggregatedRuleApps(
          catalog: _catalog(<RuleAppDto>[
            _subApp('p', 0, const <String>['com.example.a']),
          ]),
          entries: <SubscriptionEntry>[_entry('p')],
          sourcePreferences: _prefs(const <String, String>{}),
          disabledKeys: disabled,
        ).firstWhere((AggregatedRuleApp group) => !group.builtinApp);
    expect(
      exactGroup(<String>{'com.example.'}).disabledState,
      AppDisabledState.disabled,
    );
    expect(exactGroup(<String>{}).disabledState, AppDisabledState.enabled);

    AggregatedRuleApp mixed(Set<String> disabled) => buildAggregatedRuleApps(
      catalog: _catalog(<RuleAppDto>[
        _subApp('mixed', 0, const <String>['com.tencent.mm', 'com.vendor.']),
      ]),
      entries: <SubscriptionEntry>[_entry('mixed')],
      sourcePreferences: _prefs(const <String, String>{}),
      disabledKeys: disabled,
    ).firstWhere((AggregatedRuleApp group) => group.appKey == 'wechat');
    expect(mixed(<String>{}).disabledState, AppDisabledState.enabled);
    expect(mixed(<String>{'wechat'}).disabledState, AppDisabledState.partial);
    expect(
      mixed(<String>{'wechat', 'com.vendor.'}).disabledState,
      AppDisabledState.disabled,
    );
  });

  test('sourceVersionUsable 单包已知不匹配禁用而多包与未知不禁用', () {
    final single = buildAggregatedRuleApps(
      catalog: _catalog(<RuleAppDto>[
        _subApp(
          'single',
          0,
          const <String>['com.tencent.mm'],
          hasVersionConstraints: true,
          scenes: <RuleSceneDto>[
            sceneDto(
              id: 'pay',
              source: 'subscription',
              versions: <RuleVersionDto>[
                versionDto(kind: 'names', namesAny: const <String>['8.0.*']),
              ],
            ),
          ],
        ),
      ]),
      entries: <SubscriptionEntry>[_entry('single')],
      sourcePreferences: _prefs(const <String, String>{}),
      disabledKeys: const <String>{},
      match: _match(<String, InstalledAppStatus>{
        'wechat': const InstalledAppStatus(
          key: 'wechat',
          installed: true,
          versionName: '9.0.0',
          versionCode: 90000,
        ),
      }),
    ).firstWhere((AggregatedRuleApp group) => group.appKey == 'wechat');
    expect(single.hasExactSinglePackageVersion, isTrue);
    expect(single.allSources.single.installedVersionAvailable, isFalse);
    expect(single.allSources.single.versionUsable, isFalse);
    expect(single.usableSources, isEmpty);
    expect(single.packageSlots.single.effectiveSource, isNull);
    expect(
      sourceVersionUsable(
        single,
        single.allSources.single,
        installed: true,
        versionName: '9.0.0',
        versionCode: 90000,
        singlePackageVersionKnown: false,
      ),
      isTrue,
    );

    final multi =
        buildAggregatedRuleApps(
          catalog: _catalog(<RuleAppDto>[
            _subApp(
              'multi',
              0,
              const <String>['com.vendor.a', 'com.vendor.b'],
              hasVersionConstraints: true,
              scenes: <RuleSceneDto>[
                sceneDto(
                  id: 'pay',
                  source: 'subscription',
                  versions: <RuleVersionDto>[
                    versionDto(
                      kind: 'names',
                      namesAny: const <String>['8.0.*'],
                    ),
                  ],
                ),
              ],
            ),
          ]),
          entries: <SubscriptionEntry>[_entry('multi')],
          sourcePreferences: _prefs(const <String, String>{}),
          disabledKeys: const <String>{},
          match: _match(<String, InstalledAppStatus>{
            'custom:com.vendor.a': const InstalledAppStatus(
              key: 'custom:com.vendor.a',
              installed: true,
              versionName: '9.0.0',
              versionCode: 90000,
            ),
          }),
        ).firstWhere(
          (AggregatedRuleApp group) => group.appKey == 'custom:com.vendor.a',
        );
    expect(multi.hasExactSinglePackageVersion, isFalse);
    expect(multi.allSources.single.installedVersionAvailable, isNull);
    expect(multi.usableSources, hasLength(1));
  });

  test('effectiveSource 按覆盖偏好订阅序并在失效偏好时回退首可用', () {
    final groups = buildAggregatedRuleApps(
      catalog: _catalog(<RuleAppDto>[
        _subApp('first', 0, const <String>['com.tencent.mm']),
        _subApp('second', 0, const <String>['com.tencent.mm']),
        _subApp('third', 0, const <String>['com.tencent.mm']),
      ]),
      entries: <SubscriptionEntry>[
        _entry('first', importedAtMs: 1000),
        _entry('second', importedAtMs: 2000),
        _entry('third', importedAtMs: 3000, enabled: false),
      ],
      sourcePreferences: _prefs(<String, String>{
        'com.tencent.mm': 'third',
        'com.vendor.other': 'first',
      }),
      disabledKeys: const <String>{},
    );
    final wechat = groups.firstWhere(
      (AggregatedRuleApp group) => group.appKey == 'wechat',
    );
    final slot = wechat.packageSlots.firstWhere(
      (PackageSlot item) => item.pkgSpec == 'com.tencent.mm',
    );
    expect(slot.preferredPackId, 'third');
    expect(slot.effectiveSource?.packId, 'first');
  });
}
