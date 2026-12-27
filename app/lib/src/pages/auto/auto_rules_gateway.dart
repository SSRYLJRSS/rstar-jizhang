// 自动记账规则管理页的数据与写入边界（ADR-0082 §5.6/§5.7）。
//
// 页面只依赖网关：真实实现走 bridge + 覆盖文件 + 平台通道；测试注入合成
// 网关或临时目录，不加载原生库、不触碰生成绑定。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';

import '../../l10n.dart';
import '../../platform/channel.dart';
import '../../rust/api.dart';
import 'auto_app_aggregator.dart';
import 'auto_app_names.dart';
import 'auto_rules_overrides_file.dart';

/// 已装应用匹配结果（原生 `matchInstalledApps` + Dart 候选生成）。
class InstalledMatchResult {
  /// 创建匹配结果。
  const InstalledMatchResult({
    this.order = const <String>[],
    this.apps = const <String, InstalledAppStatus>{},
    this.error = '',
    this.warning = '',
    this.truncated = false,
  });

  /// 原生 Collator 排好的 key 顺序。
  final List<String> order;

  /// key → 安装状态。
  final Map<String, InstalledAppStatus> apps;

  /// 非空表示检测失败。
  final String error;

  /// 原生附加告警。
  final String warning;

  /// Dart 侧候选超过 50 被截断。
  final bool truncated;

  /// 是否失败。
  bool get failed => error.isNotEmpty;

  /// 某 key 是否确认已安装（失败/缺失均为未检测）。
  bool isInstalled(String key) => apps[key]?.installed == true;

  /// 某 key 的版本名。
  String? versionNameOf(String key) => apps[key]?.versionName;
}

/// 规则管理页数据源与写入接口。
abstract class AutoRulesGateway {
  /// 读取规则目录生效视图（`rule_catalog`）。
  Future<RuleCatalogDto> loadCatalog();

  /// 写覆盖文件并失效缓存 + 重新读回目录。
  ///
  /// `versionGroup`：null=不改手选（保留段）；`auto`=清除手选；64hex=选组。
  Future<RuleCatalogDto> writeAppOverride({
    required RuleAppDto app,
    required bool ignoreVersion,
    required Map<String, SceneOverrideValue> scenes,
    String? versionGroup,
  });

  /// 调原生检测已装应用（候选来自 `visible_in_app_tab=true` 且 key 去重）。
  Future<InstalledMatchResult> matchInstalledApps({
    required List<AggregatedRuleApp> groups,
    required RstarStrings strings,
    bool forceRefresh = false,
  });

  /// 加载已匹配已装应用的图标字节（key → 图像字节）；失败返回空 map。
  Future<Map<String, Uint8List>> loadAppIcons({
    required List<AggregatedRuleApp> groups,
    required InstalledMatchResult match,
    bool forceRefresh = false,
  });

  /// 读取自动记账页的内置应用开关（用于详情/列表提示「自动记账页已关闭」）。
  Future<List<AutoAppDto>> loadAutoApps();

  /// 重新开启自动记账页里的应用开关。
  Future<void> setAppEnabled({required String key, required bool enabled});
}

/// 来源优先偏好读写边界（77-B，设备本地 `source_priority.json`，不进备份）。
///
/// 与 [AutoRulesGateway] 分开，既有测试替身无需实现；真实网关同时实现两者。
abstract class RuleSourcePreferenceGateway {
  /// 读取来源优先偏好。
  Future<RuleSourcePreferenceDto> loadSourcePreferences();

  /// 设置或清除单个 `pkg_key` 的优先来源（`packId: null` 恢复自动）。
  Future<RuleSourcePreferenceDto> setSourcePreference({
    required String pkgKey,
    String? packId,
  });
}

/// 全部已装 App 共用的自动记账禁用集读写边界。
abstract class AutoDisabledAppsGateway {
  /// 读取归一后的禁用键集合。
  Future<List<String>> loadDisabledAppKeys();

  /// 开启或关闭一组 App；返回写回后的归一集合。
  Future<List<String>> setAppKeysEnabled({
    required List<String> keys,
    required bool enabled,
  });
}

/// 真实实现：bridge + 覆盖文件 + 平台通道。
class BridgeAutoRulesGateway
    implements
        AutoRulesGateway,
        RuleSourcePreferenceGateway,
        AutoDisabledAppsGateway {
  /// 创建网关；所有依赖可注入（测试用临时目录与假 bridge）。
  BridgeAutoRulesGateway({
    Future<String> Function()? rulesDirProvider,
    Future<RuleCatalogDto> Function()? catalogLoader,
    Future<RuleCatalogDto> Function()? cacheInvalidator,
    Future<InstalledAppsMatch> Function(
      List<Map<String, Object?>> apps,
      bool forceRefresh,
    )?
    installedMatcher,
    Future<Map<String, Uint8List>> Function(
      List<Map<String, Object?>> items,
      bool forceRefresh,
    )?
    loadAppIcons,
    Future<List<AutoAppDto>> Function()? autoAppsLoader,
    Future<void> Function(String key, bool enabled)? appEnabledSetter,
    Future<RuleSourcePreferenceDto> Function()? sourcePreferenceLoader,
    Future<RuleSourcePreferenceDto> Function({
      required String pkgKey,
      String? packId,
    })?
    sourcePreferenceSetter,
    Future<List<String>> Function()? disabledAppKeysLoader,
    Future<List<String>> Function({
      required List<String> keys,
      required bool enabled,
    })?
    appKeysEnabledSetter,
  }) : _rulesDirProvider = rulesDirProvider ?? _defaultRulesDir,
       _catalogLoader = catalogLoader ?? ruleCatalog,
       _cacheInvalidator = cacheInvalidator ?? invalidateRuleCaches,
       _installedMatcher =
           installedMatcher ??
           ((List<Map<String, Object?>> apps, bool forceRefresh) =>
               PlatformChannel.matchInstalledApps(
                 apps,
                 forceRefresh: forceRefresh,
               )),
       _loadAppIcons =
           loadAppIcons ??
           ((List<Map<String, Object?>> items, bool forceRefresh) =>
               PlatformChannel.loadInstalledAppIcons(
                 items,
                 forceRefresh: forceRefresh,
               )),
       _autoAppsLoader = autoAppsLoader ?? autoApps,
       _appEnabledSetter =
           appEnabledSetter ??
           ((String key, bool enabled) =>
               setAutoAppEnabled(key: key, enabled: enabled)),
       _sourcePreferenceLoader =
           sourcePreferenceLoader ?? getRuleSourcePreferences,
       _sourcePreferenceSetter =
           sourcePreferenceSetter ??
           (({required String pkgKey, String? packId}) =>
               setRuleSourcePreference(pkgKey: pkgKey, packId: packId)),
       _disabledAppKeysLoader = disabledAppKeysLoader ?? getAutoDisabledApps,
       _appKeysEnabledSetter =
           appKeysEnabledSetter ??
           (({required List<String> keys, required bool enabled}) =>
               setAutoAppKeysEnabled(keys: keys, enabled: enabled));

  final Future<String> Function() _rulesDirProvider;
  final Future<RuleCatalogDto> Function() _catalogLoader;
  final Future<RuleCatalogDto> Function() _cacheInvalidator;
  final Future<InstalledAppsMatch> Function(
    List<Map<String, Object?>> apps,
    bool forceRefresh,
  )
  _installedMatcher;
  final Future<Map<String, Uint8List>> Function(
    List<Map<String, Object?>> items,
    bool forceRefresh,
  )
  _loadAppIcons;
  final Future<List<AutoAppDto>> Function() _autoAppsLoader;
  final Future<void> Function(String key, bool enabled) _appEnabledSetter;
  final Future<RuleSourcePreferenceDto> Function() _sourcePreferenceLoader;
  final Future<RuleSourcePreferenceDto> Function({
    required String pkgKey,
    String? packId,
  })
  _sourcePreferenceSetter;
  final Future<List<String>> Function() _disabledAppKeysLoader;
  final Future<List<String>> Function({
    required List<String> keys,
    required bool enabled,
  })
  _appKeysEnabledSetter;

  static Future<String> _defaultRulesDir() async {
    final dir = await getApplicationSupportDirectory();
    return '${dir.path}${Platform.pathSeparator}rules';
  }

  @override
  Future<RuleCatalogDto> loadCatalog() => _catalogLoader();

  @override
  Future<RuleCatalogDto> writeAppOverride({
    required RuleAppDto app,
    required bool ignoreVersion,
    required Map<String, SceneOverrideValue> scenes,
    String? versionGroup,
  }) async {
    final rulesDir = await _rulesDirProvider();
    final file = AutoOverridesFile(rulesDir: rulesDir);
    final target = File(file.path);
    List<int>? previous;
    try {
      if (await target.exists()) previous = await target.readAsBytes();
    } on FileSystemException {
      previous = null;
    }
    await file.write(
      overrideKeys: app.overrideKeys,
      ignoreVersion: ignoreVersion,
      scenes: scenes,
      appKey: app.builtin ? null : app.key,
      versionGroup: versionGroup,
    );
    try {
      await _cacheInvalidator();
      return await _catalogLoader();
    } catch (_) {
      // 写后失效/读回失败：恢复旧文件，避免磁盘与 UI 不一致。
      try {
        if (previous != null) {
          await file.writeRawBytes(previous);
        } else if (await target.exists()) {
          await target.delete();
        }
      } catch (_) {
        // 回滚失败不掩盖原始错误；下次读回仍会校验覆盖文件。
      }
      rethrow;
    }
  }

  @override
  Future<InstalledMatchResult> matchInstalledApps({
    required List<AggregatedRuleApp> groups,
    required RstarStrings strings,
    bool forceRefresh = false,
  }) async {
    final ordered = _orderedGroupsForProbe(groups);
    final truncated = ordered.length > 50;
    final candidates = truncated ? ordered.take(50) : ordered;
    final payload = <Map<String, Object?>>[
      for (final group in candidates)
        <String, Object?>{
          'key': group.appKey,
          'name': _groupDisplayName(group, strings),
          'probePackages': _exactPackages(group.probePackages),
        },
    ];
    InstalledAppsMatch raw;
    try {
      raw = await _installedMatcher(payload, forceRefresh);
    } catch (_) {
      raw = const InstalledAppsMatch(error: 'installed_apps_failed');
    }
    if (raw.failed) {
      return InstalledMatchResult(
        error: raw.error,
        truncated: truncated,
        warning: raw.warning,
      );
    }
    return InstalledMatchResult(
      order: raw.order,
      apps: raw.byKey,
      warning: raw.warning,
      truncated: truncated,
    );
  }

  static List<AggregatedRuleApp> _orderedGroupsForProbe(
    List<AggregatedRuleApp> groups,
  ) {
    final byKey = <String, AggregatedRuleApp>{};
    for (final group in groups) {
      byKey.putIfAbsent(group.appKey, () => group);
    }
    final canonical = <AggregatedRuleApp>[];
    final thirdParty = <AggregatedRuleApp>[];
    for (final key in kCanonicalAppKeys) {
      final group = byKey.remove(key);
      if (group != null) canonical.add(group);
    }
    thirdParty.addAll(byKey.values);
    thirdParty.sort(
      (AggregatedRuleApp a, AggregatedRuleApp b) =>
          a.appKey.compareTo(b.appKey),
    );
    return <AggregatedRuleApp>[...canonical, ...thirdParty];
  }

  static String _groupDisplayName(
    AggregatedRuleApp group,
    RstarStrings strings,
  ) {
    if (group.builtinApp && kCanonicalAppKeys.contains(group.appKey)) {
      return autoAppName(group.appKey, strings);
    }
    final custom = group.customDisplayName?.trim() ?? '';
    if (custom.isNotEmpty) return custom;
    return group.primaryPkg;
  }

  /// 仅发精确包；探测列表本身仍须保持聚合模型的完整顺序。
  static List<String> _exactPackages(Iterable<String> specs) {
    final out = <String>[];
    for (final spec in specs) {
      if (spec.isEmpty || spec.endsWith('.')) continue;
      if (!out.contains(spec)) out.add(spec);
    }
    return out;
  }

  static final RegExp _iconKeyPattern = RegExp(r'^[A-Za-z0-9_.:-]{1,128}$');
  static final RegExp _exactPackagePattern = RegExp(
    r'^[A-Za-z0-9_-]+(\.[A-Za-z0-9_-]+)*$',
  );

  /// 图标请求只包含已装 App；包名限 20 个、每个 ≤128 字符的精确包名。
  static List<String> _iconProbePackagesFor(AggregatedRuleApp group) {
    final out = <String>[];
    for (final p in _exactPackages(group.probePackages)) {
      if (out.length >= 20) break;
      if (p.length > 128) continue;
      if (p.startsWith('.') || p.contains('..')) continue;
      if (!_exactPackagePattern.hasMatch(p)) continue;
      if (!out.contains(p)) out.add(p);
    }
    return out;
  }

  @override
  Future<Map<String, Uint8List>> loadAppIcons({
    required List<AggregatedRuleApp> groups,
    required InstalledMatchResult match,
    bool forceRefresh = false,
  }) async {
    if (match.failed) return const <String, Uint8List>{};
    final seen = <String>{};
    final items = <Map<String, Object?>>[];
    for (final group in _orderedGroupsForProbe(groups)) {
      if (!seen.add(group.appKey)) continue;
      if (!match.isInstalled(group.appKey)) continue;
      if (!_iconKeyPattern.hasMatch(group.appKey)) continue;
      items.add(<String, Object?>{
        'key': group.appKey,
        'probePackages': _iconProbePackagesFor(group),
      });
      if (items.length >= 50) break;
    }
    if (items.isEmpty) return const <String, Uint8List>{};
    try {
      return await _loadAppIcons(items, forceRefresh);
    } catch (_) {
      return const <String, Uint8List>{};
    }
  }

  @override
  Future<List<AutoAppDto>> loadAutoApps() => _autoAppsLoader();

  @override
  Future<void> setAppEnabled({required String key, required bool enabled}) =>
      _appEnabledSetter(key, enabled);

  @override
  Future<RuleSourcePreferenceDto> loadSourcePreferences() =>
      _sourcePreferenceLoader();

  @override
  Future<RuleSourcePreferenceDto> setSourcePreference({
    required String pkgKey,
    String? packId,
  }) => _sourcePreferenceSetter(pkgKey: pkgKey, packId: packId);

  @override
  Future<List<String>> loadDisabledAppKeys() => _disabledAppKeysLoader();

  @override
  Future<List<String>> setAppKeysEnabled({
    required List<String> keys,
    required bool enabled,
  }) => _appKeysEnabledSetter(keys: keys, enabled: enabled);
}

/// 应用是否存在可由规则包实际触发的场景与方式。
bool appHasActiveRules(RuleAppDto app) =>
    app.activeModes.isNotEmpty && app.scenes.isNotEmpty;

/// 应用是否存在可管理的场景（能否进入详情只看它，场景全关时仍可重新开启）。
bool appHasScenes(RuleAppDto app) => app.scenes.isNotEmpty;

/// 目录是否存在可见且可触发的规则行。
bool catalogHasActiveRules(RuleCatalogDto catalog) => catalog.apps.any(
  (RuleAppDto app) => app.visibleInAppTab && appHasActiveRules(app),
);

/// 应用页签分组：只含 `visible_in_app_tab=true`；已装在前、未检测在后；
/// 组内按原生 `order` 稳定保序（缺失 key 保持目录顺序）；失败时全部归未检测。
({List<RuleAppDto> installed, List<RuleAppDto> notInstalled}) groupRuleApps(
  RuleCatalogDto catalog,
  InstalledMatchResult match,
) {
  final visible = <RuleAppDto>[];
  final seen = <String>{};
  for (final app in catalog.apps) {
    if (!app.visibleInAppTab) continue;
    if (!seen.add(app.key)) continue;
    visible.add(app);
  }
  final catalogIndex = <String, int>{
    for (var i = 0; i < visible.length; i++) visible[i].key: i,
  };
  final orderIndex = <String, int>{};
  if (!match.failed) {
    for (var i = 0; i < match.order.length; i++) {
      orderIndex.putIfAbsent(match.order[i], () => i);
    }
  }
  int rank(RuleAppDto app) {
    final idx = orderIndex[app.key];
    if (idx != null) return idx;
    // 原生顺序缺失的 key 排在后面，仍按目录顺序稳定排列。
    return 1000000 + (catalogIndex[app.key] ?? 0);
  }

  final installed = <RuleAppDto>[];
  final notInstalled = <RuleAppDto>[];
  for (final app in visible) {
    if (!match.failed && match.isInstalled(app.key)) {
      installed.add(app);
    } else {
      notInstalled.add(app);
    }
  }
  int compare(RuleAppDto a, RuleAppDto b) {
    final byOrder = rank(a).compareTo(rank(b));
    if (byOrder != 0) return byOrder;
    return (catalogIndex[a.key] ?? 0).compareTo(catalogIndex[b.key] ?? 0);
  }

  installed.sort(compare);
  notInstalled.sort(compare);
  return (installed: installed, notInstalled: notInstalled);
}

/// 自动记账页被关闭的内置应用 key 集合。
Set<String> disabledAutoAppKeys(List<AutoAppDto> apps) => <String>{
  for (final app in apps)
    if (!app.enabled) app.key,
};
