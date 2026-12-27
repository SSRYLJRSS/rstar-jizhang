// 应用页聚合模型：把规则目录、订阅列表、来源偏好与禁用集折叠成
// 每个 App 一行，并作为应用页与 App 二级页共享的只读快照。
library;

import 'dart:ui' show PlatformDispatcher;

import '../../l10n.dart';
import '../../platform/channel.dart';
import '../../rust/api.dart';
import 'auto_app_names.dart';
import 'auto_rules_gateway.dart';
import 'auto_subscription_models.dart';

/// 10 个 canonical App 的固定包名事实（与 Rust 规则目录一致）。
const Map<String, List<String>> kCanonicalPackages = <String, List<String>>{
  'alipay': <String>['com.eg.android.AlipayGphone'],
  'wechat': <String>['com.tencent.mm'],
  'jd': <String>['com.jingdong.app.mall', 'com.jd.jrapp', 'com.jd.waimai'],
  'taobao': <String>['com.taobao.taobao', 'com.tmall.wireless'],
  'meituan': <String>['com.sankuai.', 'com.dianping.v1'],
  'pdd': <String>['com.xunmeng.pinduoduo'],
  'dcep': <String>['cn.gov.pbc.dcep'],
  'unionpay': <String>['com.unionpay'],
  'douyin': <String>['com.ss.android.ugc.'],
  'mybank': <String>['com.mybank.android.phone'],
};

/// 10 个 canonical App 的完整探测包事实。
const Map<String, List<String>> kCanonicalProbePackages =
    <String, List<String>>{
      'alipay': <String>['com.eg.android.AlipayGphone'],
      'wechat': <String>['com.tencent.mm'],
      'jd': <String>['com.jingdong.app.mall', 'com.jd.jrapp', 'com.jd.waimai'],
      'taobao': <String>['com.taobao.taobao', 'com.tmall.wireless'],
      'meituan': <String>[
        'com.sankuai.meituan',
        'com.sankuai.meituan.takeoutnew',
        'com.dianping.v1',
        'com.sankuai.youxuan',
      ],
      'pdd': <String>['com.xunmeng.pinduoduo'],
      'dcep': <String>['cn.gov.pbc.dcep'],
      'unionpay': <String>['com.unionpay'],
      'douyin': <String>['com.ss.android.ugc.aweme'],
      'mybank': <String>['com.mybank.android.phone'],
    };

/// 取 canonical App 的默认包名列表（供测试替身与缺省目录使用）。
List<String> canonicalPackagesForApp(String appKey) =>
    kCanonicalPackages[appKey] ?? const <String>[];

/// 取 canonical App 的默认探测包列表。
List<String> canonicalProbePackagesForApp(String appKey) =>
    kCanonicalProbePackages[appKey] ?? const <String>[];

/// 与 Rust `package_spec_contains` 同口径：相等，或 outer 为 `.` 结尾前缀。
bool packageSpecContains(String outer, String inner) {
  if (outer == inner) return true;
  return outer.endsWith('.') && inner.startsWith(outer);
}

/// 应用总开关状态（与运行时禁用集严格等价）。
enum AppDisabledState { enabled, partial, disabled }

/// 详情页返回意图。
enum AppDetailResult { none, openSubscriptions }

/// 聚合后的单个规则来源切片。
class AggregatedRuleSource {
  /// 创建来源切片。
  const AggregatedRuleSource({
    required this.entry,
    required this.packId,
    required this.appIndex,
    required this.ruleApp,
    required this.packages,
    required this.enabled,
    required this.valid,
    required this.importedAtMs,
    this.installedVersionAvailable,
  });

  /// 对应订阅条目。
  final SubscriptionEntry entry;

  /// 订阅 pack id。
  final String packId;

  /// 包内应用下标。
  final int appIndex;

  /// 目录切片（`sub:<packId>:<appIndex>`）。
  final RuleAppDto ruleApp;

  /// 切片声明的包名 spec。
  final List<String> packages;

  /// 订阅是否启用。
  final bool enabled;

  /// 订阅是否有效。
  final bool valid;

  /// 首次导入时间（UTC 毫秒）。
  final int importedAtMs;

  /// 单包已知匹配=true / 不匹配=false / 未装或版本未知=null。
  final bool? installedVersionAvailable;

  /// 单包已知版本不匹配时为 false；未检测或多包/前缀族(null)视为可用。
  bool get versionUsable => installedVersionAvailable != false;
}

/// Form B 的一个客户端槽位。
class PackageSlot {
  /// 创建槽位。
  const PackageSlot({
    required this.pkgSpec,
    required this.isPrefixFallback,
    required this.label,
    required this.preferredPackId,
    required this.shadowedMoreSpecificPrefs,
    required this.effectiveSource,
  });

  /// 槽位对应的精确包或 `.` 结尾前缀。
  final String pkgSpec;

  /// 是否前缀兜底槽位。
  final bool isPrefixFallback;

  /// 用户可读槽位名。
  final String label;

  /// 该槽位解析出的首选来源 pack id。
  final String? preferredPackId;

  /// 被此前缀遮蔽的更具体偏好 key（精确包或更长前缀）。
  final List<String> shadowedMoreSpecificPrefs;

  /// 仅从可用来源中选出的生效来源。
  final AggregatedRuleSource? effectiveSource;
}

/// 按 App 聚合后的单行模型。
class AggregatedRuleApp {
  /// 创建聚合行。
  const AggregatedRuleApp({
    required this.appKey,
    required this.primaryPkg,
    required this.builtinApp,
    required this.customDisplayName,
    required this.packages,
    required this.probePackages,
    required this.switchKeys,
    required this.disabledState,
    required this.packageSlots,
    required this.allSources,
  });

  /// canonical key 或 `custom:<primaryPkg>`。
  final String appKey;

  /// 第三方组字典序最小精确包（无精确则最小前缀）；canonical 为空串。
  final String primaryPkg;

  /// 是否 10 个 canonical App 之一。
  final bool builtinApp;

  /// 第三方自定义显示名；空时由展示层回落到 [primaryPkg]。
  final String? customDisplayName;

  /// canonical 包在前 + 全部有效订阅 spec 按订阅序去重保序。
  final List<String> packages;

  /// canonical 全量探测包；第三方精确包（非 `.` 结尾）。
  final List<String> probePackages;

  /// 写入禁用集的键集合。
  final List<String> switchKeys;

  /// 应用总开关状态。
  final AppDisabledState disabledState;

  /// 客户端槽位。
  final List<PackageSlot> packageSlots;

  /// 全部有效订阅覆盖切片（含停用），按订阅序排序。
  final List<AggregatedRuleSource> allSources;

  /// 全部已启用、有效且含场景定义的来源（含场景全关）。
  List<AggregatedRuleSource> get activeSources => allSources
      .where(
        (AggregatedRuleSource s) =>
            s.enabled && s.valid && appHasScenes(s.ruleApp),
      )
      .toList(growable: false);

  /// 当前版本下可用的活跃来源。
  List<AggregatedRuleSource> get usableSources => activeSources
      .where((AggregatedRuleSource s) => s.versionUsable)
      .toList(growable: false);

  /// 是否存在已启用且含场景定义的来源。
  bool get hasEnabledRules => activeSources.isNotEmpty;

  /// 全部活跃来源统一覆盖全部槽位且无遮蔽。
  bool get hasUniformCoverage =>
      activeSources.isNotEmpty &&
      packageSlots.isNotEmpty &&
      packageSlots.every(
        (PackageSlot slot) => slot.shadowedMoreSpecificPrefs.isEmpty,
      ) &&
      activeSources.every(
        (AggregatedRuleSource src) => packageSlots.every(
          (PackageSlot slot) => src.packages.any(
            (String p) => packageSpecContains(p, slot.pkgSpec),
          ),
        ),
      ) &&
      packageSlots.map((PackageSlot s) => s.preferredPackId).toSet().length <=
          1;

  /// 单精确包且可可靠使用探测版本（允许单值版本约束判定）。
  bool get hasExactSinglePackageVersion =>
      packages.length == 1 &&
      !packages.first.endsWith('.') &&
      probePackages.length <= 1 &&
      packageSlots.length == 1;
}

/// 唯一版本可用性判定：未检测或单包版本未知返回 null→true；单包已知不匹配 false。
bool sourceVersionUsable(
  AggregatedRuleApp group,
  AggregatedRuleSource source, {
  required bool installed,
  String? versionName,
  int? versionCode,
  bool? singlePackageVersionKnown,
}) =>
    installedVersionAvailableForApp(
      source.ruleApp,
      installed: installed,
      versionName: versionName,
      versionCode: versionCode,
      singlePackageVersionKnown:
          singlePackageVersionKnown ?? group.hasExactSinglePackageVersion,
    ) !=
    false;

/// 聚合全部 App 行；[match] 为 null 时所有来源版本适配保持 null。
List<AggregatedRuleApp> buildAggregatedRuleApps({
  required RuleCatalogDto catalog,
  required List<SubscriptionEntry> entries,
  required RuleSourcePreferenceDto sourcePreferences,
  required Set<String> disabledKeys,
  InstalledMatchResult? match,
}) {
  final slicesByPack = _slicesByPack(catalog);
  final rawSources = <AggregatedRuleSource>[];
  for (final entry in entries) {
    final packId = entry.id;
    if (!entry.valid || packId == null) continue;
    final slices = slicesByPack[packId] ?? const <_IndexedSlice>[];
    for (final slice in slices) {
      rawSources.add(
        AggregatedRuleSource(
          entry: entry,
          packId: packId,
          appIndex: slice.appIndex,
          ruleApp: slice.ruleApp,
          packages: List<String>.unmodifiable(slice.ruleApp.packages),
          enabled: entry.enabled,
          valid: entry.valid,
          importedAtMs: entry.importedAtMs,
        ),
      );
    }
  }
  rawSources.sort(_compareSources);

  final canonicalSlices = <String, RuleAppDto>{
    for (final app in catalog.apps)
      if (app.builtin && kCanonicalAppKeys.contains(app.key)) app.key: app,
  };
  final canonicalPackagesByKey = <String, List<String>>{
    for (final key in kCanonicalAppKeys)
      key: _canonicalSelfPackages(key, canonicalSlices[key]),
  };
  final canonicalProbesByKey = <String, List<String>>{
    for (final key in kCanonicalAppKeys)
      key: _canonicalSelfProbes(key, canonicalSlices[key]),
  };

  final assignedToCanonical = <String>{
    for (final source in rawSources)
      if (_canonicalOwners(source.packages, canonicalSlices).isNotEmpty)
        _sourceIdentity(source),
  };
  final thirdPartySources = rawSources
      .where(
        (AggregatedRuleSource s) =>
            !assignedToCanonical.contains(_sourceIdentity(s)),
      )
      .toList(growable: false);
  final thirdPartyGroups = _unionThirdParty(thirdPartySources);

  final groups = <AggregatedRuleApp>[];
  for (final key in kCanonicalAppKeys) {
    final sources = rawSources
        .where(
          (AggregatedRuleSource s) =>
              _canonicalOwners(s.packages, canonicalSlices).contains(key),
        )
        .toList(growable: false);
    groups.add(
      _assembleGroup(
        appKey: key,
        primaryPkg: '',
        builtinApp: true,
        customDisplayName: null,
        basePackages: canonicalPackagesByKey[key]!,
        baseProbes: canonicalProbesByKey[key]!,
        sources: sources,
        sourcePreferences: sourcePreferences,
        disabledKeys: disabledKeys,
        match: match,
        canonicalSlices: canonicalSlices,
      ),
    );
  }

  for (final sources in thirdPartyGroups) {
    final packages = _dedupe(
      sources.expand((AggregatedRuleSource s) => s.packages),
    );
    final primaryPkg = _primaryPackage(packages);
    final displayName = _customDisplayName(sources);
    groups.add(
      _assembleGroup(
        appKey: 'custom:$primaryPkg',
        primaryPkg: primaryPkg,
        builtinApp: false,
        customDisplayName: displayName,
        basePackages: const <String>[],
        baseProbes: const <String>[],
        sources: sources,
        sourcePreferences: sourcePreferences,
        disabledKeys: disabledKeys,
        match: match,
        canonicalSlices: canonicalSlices,
      ),
    );
  }

  final orderedThirdParty =
      groups
          .where((AggregatedRuleApp g) => !g.builtinApp)
          .toList(growable: false)
        ..sort(
          (AggregatedRuleApp a, AggregatedRuleApp b) =>
              a.appKey.compareTo(b.appKey),
        );
  return List<AggregatedRuleApp>.unmodifiable(<AggregatedRuleApp>[
    ...groups.where((AggregatedRuleApp g) => g.builtinApp),
    ...orderedThirdParty,
  ]);
}

/// 详情页内刷新：用最新目录/偏好/禁用集重算版本适配与生效来源。
AggregatedRuleApp refreshAggregatedRuleApp({
  required AggregatedRuleApp group,
  RuleCatalogDto? updatedCatalog,
  required RuleSourcePreferenceDto sourcePreferences,
  required Set<String> disabledKeys,
  required bool installed,
  InstalledAppStatus? installedStatus,
}) {
  final canonicalSlices = <String, RuleAppDto>{
    if (updatedCatalog != null)
      for (final app in updatedCatalog.apps)
        if (app.builtin && kCanonicalAppKeys.contains(app.key)) app.key: app,
  };
  final sources = <AggregatedRuleSource>[];
  for (final source in group.allSources) {
    RuleAppDto? updated;
    if (updatedCatalog != null) {
      for (final app in updatedCatalog.apps) {
        if (app.key == source.ruleApp.key) {
          updated = app;
          break;
        }
      }
    }
    final ruleApp = updated ?? source.ruleApp;
    sources.add(
      AggregatedRuleSource(
        entry: source.entry,
        packId: source.packId,
        appIndex: source.appIndex,
        ruleApp: ruleApp,
        packages: List<String>.unmodifiable(ruleApp.packages),
        enabled: source.enabled,
        valid: source.valid,
        importedAtMs: source.importedAtMs,
        installedVersionAvailable: source.installedVersionAvailable,
      ),
    );
  }
  sources.sort(_compareSources);
  final canonicalApp = canonicalSlices[group.appKey];
  final basePackages = group.builtinApp
      ? (canonicalApp?.packages ?? group.packages)
      : const <String>[];
  final baseProbes = group.builtinApp
      ? (canonicalApp?.probePackages ?? group.probePackages)
      : const <String>[];
  return _assembleGroup(
    appKey: group.appKey,
    primaryPkg: group.primaryPkg,
    builtinApp: group.builtinApp,
    customDisplayName: group.customDisplayName,
    basePackages: basePackages,
    baseProbes: baseProbes,
    sources: sources,
    sourcePreferences: sourcePreferences,
    disabledKeys: disabledKeys,
    match: null,
    installedOverride: installed,
    installedStatusOverride: installedStatus,
    canonicalSlices: canonicalSlices,
  );
}

/// 一次页面加载的聚合快照。
class AutoRulesSnapshot {
  /// 创建快照。
  const AutoRulesSnapshot({
    required this.catalog,
    required this.groups,
    required this.match,
    required this.sourcePreferences,
    required this.disabledKeys,
  });

  /// 规则目录。
  final RuleCatalogDto catalog;

  /// 聚合后的应用组。
  final List<AggregatedRuleApp> groups;

  /// 已装探测结果。
  final InstalledMatchResult match;

  /// 来源偏好。
  final RuleSourcePreferenceDto sourcePreferences;

  /// 归一后的禁用集。
  final Set<String> disabledKeys;
}

class _IndexedSlice {
  const _IndexedSlice(this.appIndex, this.ruleApp);
  final int appIndex;
  final RuleAppDto ruleApp;
}

class _SlotMeta {
  const _SlotMeta({
    required this.pkgSpec,
    required this.isPrefixFallback,
    required this.label,
    required this.preferredPackId,
    required this.shadowedMoreSpecificPrefs,
  });

  final String pkgSpec;
  final bool isPrefixFallback;
  final String label;
  final String? preferredPackId;
  final List<String> shadowedMoreSpecificPrefs;
}

Map<String, List<_IndexedSlice>> _slicesByPack(RuleCatalogDto catalog) {
  final byPack =
      <String, List<({int catalogIndex, int appIndex, RuleAppDto app})>>{};
  for (var i = 0; i < catalog.apps.length; i++) {
    final app = catalog.apps[i];
    final packId = app.subscriptionId;
    if (packId == null || packId.isEmpty) continue;
    final parsed = _appIndexFromKey(app.key, packId);
    byPack
        .putIfAbsent(
          packId,
          () => <({int catalogIndex, int appIndex, RuleAppDto app})>[],
        )
        .add((catalogIndex: i, appIndex: parsed ?? i, app: app));
  }
  final out = <String, List<_IndexedSlice>>{};
  for (final entry in byPack.entries) {
    final list = entry.value
      ..sort((a, b) {
        final byIndex = a.appIndex.compareTo(b.appIndex);
        if (byIndex != 0) return byIndex;
        return a.catalogIndex.compareTo(b.catalogIndex);
      });
    out[entry.key] = <_IndexedSlice>[
      for (final item in list) _IndexedSlice(item.appIndex, item.app),
    ];
  }
  return out;
}

int? _appIndexFromKey(String key, String packId) {
  final prefix = 'sub:$packId:';
  if (!key.startsWith(prefix)) return null;
  return int.tryParse(key.substring(prefix.length));
}

int _compareSources(AggregatedRuleSource a, AggregatedRuleSource b) {
  final byTime = a.importedAtMs.compareTo(b.importedAtMs);
  if (byTime != 0) return byTime;
  final byPack = a.packId.compareTo(b.packId);
  if (byPack != 0) return byPack;
  return a.appIndex.compareTo(b.appIndex);
}

String _sourceIdentity(AggregatedRuleSource s) => '${s.packId}:${s.appIndex}';

List<RuleAppDto> _canonicalCatalogSlices(Map<String, RuleAppDto> slices) =>
    <RuleAppDto>[
      for (final key in kCanonicalAppKeys)
        if (slices[key] != null) slices[key]!,
    ];

List<String> _canonicalSelfPackages(String key, RuleAppDto? slice) {
  final packages = slice?.packages;
  if (packages != null && packages.isNotEmpty) return List<String>.of(packages);
  return List<String>.of(kCanonicalPackages[key] ?? const <String>[]);
}

List<String> _canonicalSelfProbes(String key, RuleAppDto? slice) {
  final probes = slice?.probePackages;
  if (probes != null && probes.isNotEmpty) return List<String>.of(probes);
  return List<String>.of(kCanonicalProbePackages[key] ?? const <String>[]);
}

String? _canonicalOwnerForSpec(
  String spec,
  Map<String, RuleAppDto> canonicalSlices,
) {
  for (final key in kCanonicalAppKeys) {
    final packages = kCanonicalPackages[key] ?? const <String>[];
    if (packages.any((String c) => packageSpecContains(c, spec))) return key;
  }
  for (final slice in _canonicalCatalogSlices(canonicalSlices)) {
    if (slice.packages.any((String c) => packageSpecContains(c, spec))) {
      return slice.key;
    }
  }
  return null;
}

Set<String> _canonicalOwners(
  List<String> specs,
  Map<String, RuleAppDto> canonicalSlices,
) {
  final owners = <String>{};
  for (final spec in specs) {
    final owner = _canonicalOwnerForSpec(spec, canonicalSlices);
    if (owner != null) owners.add(owner);
  }
  return owners;
}

bool _coveredByAnyCanonicalSpec(
  String spec,
  Map<String, RuleAppDto> canonicalSlices,
) {
  for (final key in kCanonicalAppKeys) {
    final packages = kCanonicalPackages[key] ?? const <String>[];
    if (packages.any((String c) => packageSpecContains(c, spec))) return true;
  }
  for (final slice in _canonicalCatalogSlices(canonicalSlices)) {
    if (slice.packages.any((String c) => packageSpecContains(c, spec))) {
      return true;
    }
  }
  return false;
}

List<List<AggregatedRuleSource>> _unionThirdParty(
  List<AggregatedRuleSource> sources,
) {
  if (sources.isEmpty) return const <List<AggregatedRuleSource>>[];
  final parent = List<int>.generate(sources.length, (int i) => i);
  int find(int x) {
    var r = x;
    while (parent[r] != r) {
      r = parent[r];
    }
    var c = x;
    while (parent[c] != c) {
      final next = parent[c];
      parent[c] = r;
      c = next;
    }
    return r;
  }

  void union(int a, int b) {
    final ra = find(a);
    final rb = find(b);
    if (ra != rb) parent[rb] = ra;
  }

  for (var i = 0; i < sources.length; i++) {
    for (var j = i + 1; j < sources.length; j++) {
      var overlaps = false;
      for (final a in sources[i].packages) {
        for (final b in sources[j].packages) {
          if (packageSpecContains(a, b) || packageSpecContains(b, a)) {
            overlaps = true;
            break;
          }
        }
        if (overlaps) break;
      }
      if (overlaps) union(i, j);
    }
  }
  final groupsByRoot = <int, List<AggregatedRuleSource>>{};
  for (var i = 0; i < sources.length; i++) {
    groupsByRoot
        .putIfAbsent(find(i), () => <AggregatedRuleSource>[])
        .add(sources[i]);
  }
  final groups = groupsByRoot.values.toList(growable: false);
  for (final group in groups) {
    group.sort(_compareSources);
  }
  groups.sort((a, b) => _compareSources(a.first, b.first));
  return groups;
}

List<String> _dedupe(Iterable<String> values) {
  final out = <String>[];
  final seen = <String>{};
  for (final value in values) {
    if (seen.add(value)) out.add(value);
  }
  return out;
}

String _primaryPackage(List<String> packages) {
  final exact = packages.where((String p) => !p.endsWith('.')).toList()..sort();
  if (exact.isNotEmpty) return exact.first;
  final prefixes = packages.toList()..sort();
  return prefixes.isEmpty ? '' : prefixes.first;
}

String? _customDisplayName(List<AggregatedRuleSource> sources) {
  for (final source in sources) {
    final names = source.entry.meta.appNamesByIndex;
    if (source.appIndex < 0 || source.appIndex >= names.length) continue;
    final raw = names[source.appIndex];
    if (raw == null) continue;
    final trimmed = raw.trim();
    if (trimmed.isNotEmpty) return trimmed;
  }
  return null;
}

List<String> _minimalAntichain(List<String> packages) {
  final unique = _dedupe(packages);
  return <String>[
    for (final p in unique)
      if (!unique.any((String q) => q != p && packageSpecContains(q, p))) p,
  ];
}

AggregatedRuleApp _assembleGroup({
  required String appKey,
  required String primaryPkg,
  required bool builtinApp,
  required String? customDisplayName,
  required List<String> basePackages,
  required List<String> baseProbes,
  required List<AggregatedRuleSource> sources,
  required RuleSourcePreferenceDto sourcePreferences,
  required Set<String> disabledKeys,
  required InstalledMatchResult? match,
  InstalledAppStatus? installedStatusOverride,
  bool? installedOverride,
  required Map<String, RuleAppDto> canonicalSlices,
}) {
  final sortedSources = List<AggregatedRuleSource>.of(sources)
    ..sort(_compareSources);
  final packages = _dedupe(<String>[
    ...basePackages,
    for (final source in sortedSources) ...source.packages,
  ]);
  final probes = builtinApp
      ? _dedupe(baseProbes)
      : _dedupe(packages.where((String p) => !p.endsWith('.')));
  final switchKeys = builtinApp
      ? _dedupe(<String>[
          appKey,
          for (final p in packages)
            if (!_coveredByAnyCanonicalSpec(p, canonicalSlices)) p,
        ])
      : _minimalAntichain(packages);
  final slotMetas = _buildSlotMetas(
    appKey: appKey,
    builtinApp: builtinApp,
    primaryPkg: primaryPkg,
    customDisplayName: customDisplayName,
    basePackages: basePackages,
    packages: packages,
    sources: sortedSources,
    sourcePreferences: sourcePreferences,
  );
  final exactSingle =
      packages.length == 1 &&
      !packages.first.endsWith('.') &&
      probes.length <= 1 &&
      slotMetas.length == 1;

  final bool computeVersion = match != null || installedOverride != null;
  final InstalledAppStatus? status = match != null
      ? (match.failed ? null : match.apps[appKey])
      : installedStatusOverride;
  final bool installed = match != null
      ? (!match.failed && match.isInstalled(appKey))
      : (installedOverride ?? false);
  final versionedSources = <AggregatedRuleSource>[
    for (final source in sortedSources)
      AggregatedRuleSource(
        entry: source.entry,
        packId: source.packId,
        appIndex: source.appIndex,
        ruleApp: source.ruleApp,
        packages: source.packages,
        enabled: source.enabled,
        valid: source.valid,
        importedAtMs: source.importedAtMs,
        installedVersionAvailable: computeVersion
            ? installedVersionAvailableForApp(
                source.ruleApp,
                installed: installed,
                versionName: status?.versionName,
                versionCode: status?.versionCode,
                singlePackageVersionKnown: exactSingle,
              )
            : null,
      ),
  ];
  final provisional = AggregatedRuleApp(
    appKey: appKey,
    primaryPkg: primaryPkg,
    builtinApp: builtinApp,
    customDisplayName: customDisplayName,
    packages: List<String>.unmodifiable(packages),
    probePackages: List<String>.unmodifiable(probes),
    switchKeys: List<String>.unmodifiable(switchKeys),
    disabledState: AppDisabledState.enabled,
    packageSlots: List<PackageSlot>.unmodifiable(
      slotMetas.map(
        (meta) => PackageSlot(
          pkgSpec: meta.pkgSpec,
          isPrefixFallback: meta.isPrefixFallback,
          label: meta.label,
          preferredPackId: meta.preferredPackId,
          shadowedMoreSpecificPrefs: meta.shadowedMoreSpecificPrefs,
          effectiveSource: null,
        ),
      ),
    ),
    allSources: List<AggregatedRuleSource>.unmodifiable(versionedSources),
  );
  final slots = <PackageSlot>[
    for (final meta in slotMetas)
      PackageSlot(
        pkgSpec: meta.pkgSpec,
        isPrefixFallback: meta.isPrefixFallback,
        label: meta.label,
        preferredPackId: meta.preferredPackId,
        shadowedMoreSpecificPrefs: meta.shadowedMoreSpecificPrefs,
        effectiveSource: _effectiveSourceFor(provisional, meta),
      ),
  ];
  final disabledState = _computeDisabledState(
    switchKeys: switchKeys,
    packages: packages,
    disabledKeys: disabledKeys,
    canonicalSlices: canonicalSlices,
  );
  return AggregatedRuleApp(
    appKey: appKey,
    primaryPkg: primaryPkg,
    builtinApp: builtinApp,
    customDisplayName: customDisplayName,
    packages: List<String>.unmodifiable(packages),
    probePackages: List<String>.unmodifiable(probes),
    switchKeys: List<String>.unmodifiable(switchKeys),
    disabledState: disabledState,
    packageSlots: List<PackageSlot>.unmodifiable(slots),
    allSources: List<AggregatedRuleSource>.unmodifiable(versionedSources),
  );
}

List<_SlotMeta> _buildSlotMetas({
  required String appKey,
  required bool builtinApp,
  required String primaryPkg,
  required String? customDisplayName,
  required List<String> basePackages,
  required List<String> packages,
  required List<AggregatedRuleSource> sources,
  required RuleSourcePreferenceDto sourcePreferences,
}) {
  final candidateSet = <String>{...packages};
  final initialPrefixes = packages
      .where((String p) => p.endsWith('.'))
      .toList(growable: false);
  if (initialPrefixes.isNotEmpty) {
    for (final item in sourcePreferences.preferred) {
      final key = item.pkgKey;
      if (!isValidSourcePkgKey(key)) continue;
      if (initialPrefixes.any(
        (String prefix) => key != prefix && key.startsWith(prefix),
      )) {
        candidateSet.add(key);
      }
    }
  }

  final exactOrdered = <String>[];
  for (final p in basePackages) {
    if (p.endsWith('.') || !candidateSet.contains(p)) continue;
    if (!exactOrdered.contains(p)) exactOrdered.add(p);
  }
  for (final source in sources) {
    for (final p in source.packages) {
      if (p.endsWith('.') || !candidateSet.contains(p)) continue;
      if (!exactOrdered.contains(p)) exactOrdered.add(p);
    }
  }
  final remainingExact =
      candidateSet
          .where((String p) => !p.endsWith('.') && !exactOrdered.contains(p))
          .toList()
        ..sort();
  exactOrdered.addAll(remainingExact);
  final prefixes = candidateSet.where((String p) => p.endsWith('.')).toList()
    ..sort((String a, String b) {
      final byLength = b.length.compareTo(a.length);
      if (byLength != 0) return byLength;
      return a.compareTo(b);
    });

  final label = _PackageLabelResolver(
    appKey: appKey,
    builtinApp: builtinApp,
    primaryPkg: primaryPkg,
    customDisplayName: customDisplayName,
  );
  final metas = <_SlotMeta>[];
  for (final spec in exactOrdered) {
    final pref = preferredPackIdForPackage(sourcePreferences.preferred, spec);
    metas.add(
      _SlotMeta(
        pkgSpec: spec,
        isPrefixFallback: false,
        label: label.resolve(spec, isPrefix: false),
        preferredPackId: pref,
        shadowedMoreSpecificPrefs: const <String>[],
      ),
    );
  }
  for (final prefix in prefixes) {
    String? direct;
    for (final item in sourcePreferences.preferred) {
      if (isValidSourcePkgKey(item.pkgKey) && item.pkgKey == prefix) {
        direct = item.packId;
        break;
      }
    }
    final shadowed = <String>[];
    final seen = <String>{};
    for (final item in sourcePreferences.preferred) {
      final key = item.pkgKey;
      if (!isValidSourcePkgKey(key)) continue;
      if (key != prefix && key.startsWith(prefix) && seen.add(key)) {
        shadowed.add(key);
      }
    }
    metas.add(
      _SlotMeta(
        pkgSpec: prefix,
        isPrefixFallback: true,
        label: label.resolve(prefix, isPrefix: true),
        preferredPackId: direct,
        shadowedMoreSpecificPrefs: List<String>.unmodifiable(shadowed),
      ),
    );
  }
  return metas;
}

class _PackageLabelResolver {
  const _PackageLabelResolver({
    required this.appKey,
    required this.builtinApp,
    required this.primaryPkg,
    required this.customDisplayName,
  });

  final String appKey;
  final bool builtinApp;
  final String primaryPkg;
  final String? customDisplayName;

  String resolve(String spec, {required bool isPrefix}) {
    final s = stringsOfCurrentLocale();
    final explicit = switch (spec) {
      'com.taobao.taobao' => s.autoClientTaobao,
      'com.tmall.wireless' => s.autoClientTmall,
      'com.sankuai.meituan' => s.autoClientMeituan,
      'com.dianping.v1' => s.autoClientDianping,
      'com.sankuai.' => s.autoClientMeituanOther,
      'com.jingdong.app.mall' => s.autoAppJd,
      'com.jd.jrapp' => s.autoClientJdJr,
      'com.jd.waimai' => s.autoClientJdWaimai,
      'com.ss.android.ugc.aweme' => s.autoAppDouyin,
      'com.ss.android.ugc.' => s.autoClientDouyinOther,
      _ => null,
    };
    if (explicit != null) return explicit;
    if (builtinApp) {
      final appName = autoAppName(appKey, s);
      return isPrefix ? s.autoClientOtherApps(appName) : appName;
    }
    final name = (customDisplayName?.trim().isNotEmpty ?? false)
        ? customDisplayName!.trim()
        : primaryPkg;
    return isPrefix ? s.autoClientOtherApps(name) : name;
  }
}

/// 聚合器不持有 BuildContext；槽位标签跟随运行中的平台语言。
RstarStrings stringsOfCurrentLocale() =>
    RstarStrings.fromTag(PlatformDispatcher.instance.locale.languageCode);

AggregatedRuleSource? _effectiveSourceFor(
  AggregatedRuleApp group,
  _SlotMeta meta,
) {
  final candidates = group.usableSources
      .where(
        (AggregatedRuleSource s) =>
            s.packages.any((String p) => packageSpecContains(p, meta.pkgSpec)),
      )
      .toList(growable: false);
  if (candidates.isEmpty) return null;
  final preferred = meta.preferredPackId;
  if (preferred != null) {
    for (final source in candidates) {
      if (source.packId == preferred) return source;
    }
  }
  return candidates.first;
}

AppDisabledState _computeDisabledState({
  required List<String> switchKeys,
  required List<String> packages,
  required Set<String> disabledKeys,
  required Map<String, RuleAppDto> canonicalSlices,
}) {
  final targets = _dedupe(<String>[...switchKeys, ...packages]);
  if (targets.isEmpty) return AppDisabledState.enabled;
  var allFullHit = true;
  var anyHit = false;
  for (final target in targets) {
    final canonicalKey = _canonicalKeyForTarget(target, canonicalSlices);
    var fullHit = false;
    var partialHit = false;
    if (canonicalKey != null) {
      fullHit = disabledKeys.contains(canonicalKey);
    } else {
      fullHit = disabledKeys.any(
        (String s) => s.contains('.') && packageSpecContains(s, target),
      );
      partialHit =
          !fullHit &&
          target.endsWith('.') &&
          disabledKeys.any(
            (String s) =>
                s.contains('.') && s != target && s.startsWith(target),
          );
    }
    allFullHit = allFullHit && fullHit;
    anyHit = anyHit || fullHit || partialHit;
  }
  if (allFullHit) return AppDisabledState.disabled;
  if (!anyHit) return AppDisabledState.enabled;
  return AppDisabledState.partial;
}

String? _canonicalKeyForTarget(
  String target,
  Map<String, RuleAppDto> canonicalSlices,
) {
  if (kCanonicalAppKeys.contains(target)) return target;
  return _canonicalOwnerForSpec(target, canonicalSlices);
}
