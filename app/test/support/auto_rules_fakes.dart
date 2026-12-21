// 规则管理页 widget 测试共用假网关与合成 DTO。
import 'dart:convert';
import 'dart:typed_data' show Uint8List;

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show Int64List;

import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/pages/auto/auto_rules_gateway.dart';
import 'package:rstar_flutter/src/pages/auto/auto_rules_overrides_file.dart';
import 'package:rstar_flutter/src/pages/auto/auto_subscription_gateway.dart';
import 'package:rstar_flutter/src/pages/auto/auto_subscription_models.dart';
import 'package:rstar_flutter/src/pages/auto/auto_subscription_parser.dart';
import 'package:rstar_flutter/src/platform/channel.dart';
import 'package:rstar_flutter/src/rust/api.dart';

RuleVersionDto versionDto({
  String ruleId = 'r1',
  RuleModeDto mode = RuleModeDto.a11Y,
  String kind = 'none',
  String? prefix,
  List<String> namesAny = const <String>[],
  int? codesMin,
  int? codesMax,
  List<int> codesAny = const <int>[],
  List<int> excludeCodes = const <int>[],
  String summaryKey = 'ruleVersionNone',
  String? summaryArg,
}) => RuleVersionDto(
  ruleId: ruleId,
  mode: mode,
  kind: kind,
  prefix: prefix,
  namesAny: namesAny,
  codesMin: codesMin,
  codesMax: codesMax,
  codesAny: Int64List.fromList(codesAny),
  excludeCodes: Int64List.fromList(excludeCodes),
  summaryKey: summaryKey,
  summaryArg: summaryArg,
);

RuleVersionGroupDto versionGroupDto({
  String id =
      '0000000000000000000000000000000000000000000000000000000000000000',
  String kind = 'none',
  String? prefix,
  List<String> namesAny = const <String>[],
  int? codesMin,
  int? codesMax,
  List<int> codesAny = const <int>[],
  List<int> excludeCodes = const <int>[],
  int ruleCount = 1,
}) => RuleVersionGroupDto(
  id: id,
  kind: kind,
  prefix: prefix,
  namesAny: namesAny,
  codesMin: codesMin,
  codesMax: codesMax,
  codesAny: Int64List.fromList(codesAny),
  excludeCodes: Int64List.fromList(excludeCodes),
  ruleCount: ruleCount,
);

RuleSceneDto sceneDto({
  required String id,
  String? nameKey,
  String? name,
  String? nameEn,
  List<String> aliases = const <String>[],
  bool enabled = true,
  List<RuleModeStateDto> modes = const <RuleModeStateDto>[
    RuleModeStateDto(mode: RuleModeDto.a11Y, enabled: true),
    RuleModeStateDto(mode: RuleModeDto.notice, enabled: true),
  ],
  List<RuleVersionDto> versions = const <RuleVersionDto>[],
  String source = 'builtin',
}) => RuleSceneDto(
  id: id,
  nameKey: nameKey,
  name: name,
  nameEn: nameEn,
  aliases: aliases,
  enabled: enabled,
  modes: modes,
  versions: versions,
  source: source,
);

RuleAppDto ruleAppDto({
  required String key,
  List<String> packages = const <String>['com.example.app'],
  List<String> probePackages = const <String>['com.example.app'],
  List<String> overrideKeys = const <String>['com.example.app'],
  bool visible = true,
  bool hasVersionConstraints = false,
  bool ignoreVersion = false,
  bool builtin = true,
  String? subscriptionId,
  String? displayName,
  List<RuleVersionGroupDto> versionGroups = const <RuleVersionGroupDto>[],
  String? selectedVersionGroup,
  bool versionGroupFallback = false,
  List<RuleSceneDto> scenes = const <RuleSceneDto>[],
}) => RuleAppDto(
  key: key,
  packages: packages,
  probePackages: probePackages,
  overrideKeys: overrideKeys,
  watched: true,
  visibleInAppTab: visible,
  activeModes: const <RuleModeDto>[RuleModeDto.a11Y, RuleModeDto.notice],
  hasVersionConstraints: hasVersionConstraints,
  ignoreVersion: ignoreVersion,
  builtin: builtin,
  subscriptionId: subscriptionId,
  displayName: displayName,
  versionGroups: versionGroups,
  selectedVersionGroup: selectedVersionGroup,
  versionGroupFallback: versionGroupFallback,
  scenes: scenes,
);

RuleCatalogDto catalogDto(
  List<RuleAppDto> apps, {
  String? warning,
  bool loaded = true,
}) => RuleCatalogDto(
  schemaVersion: 1,
  apps: apps,
  overrides: OverridesStatusDto(loaded: loaded, warning: warning),
);

SubscriptionEntry subscriptionEntry({
  String fileKey = 'k1',
  String? id = 'example.pack',
  String displayName = '示例规则',
  String packName = 'Example rules',
  int version = 2,
  bool enabled = true,
  bool valid = true,
  String? errorCode,
  String sourceKind = 'link',
  String? sourceUrl = 'https://example.com/rules.json?token=SECRET',
  String? sourceFileName,
  String? updateBaseUrl,
  int importedAtMs = 1000,
  int updatedAtMs = 1000,
  int appCount = 1,
  int ruleCount = 1,
  SubscriptionPackMeta meta = SubscriptionPackMeta.empty,
}) => SubscriptionEntry(
  fileKey: fileKey,
  id: id,
  displayName: displayName,
  packName: packName,
  version: version,
  enabled: enabled,
  valid: valid,
  errorCode: errorCode,
  sourceKind: sourceKind,
  sourceUrl: sourceUrl,
  sourceFileName: sourceFileName,
  updateBaseUrl: updateBaseUrl,
  importedAtMs: importedAtMs,
  updatedAtMs: updatedAtMs,
  appCount: appCount,
  ruleCount: ruleCount,
  meta: meta,
);

/// 合成 v1 规则包字节。
List<int> syntheticPackBytes({
  String id = 'example.pack',
  String name = 'Example rules',
  int version = 3,
  String? updateUrl,
  String? checkUpdateUrl,
  String? author,
  String? supportUri,
}) => utf8.encode(
  jsonEncode(<String, dynamic>{
    'schema': 1,
    'id': id,
    'name': name,
    'version': version,
    'minEngine': 1,
    'updateUrl': ?updateUrl,
    'checkUpdateUrl': ?checkUpdateUrl,
    'author': ?author,
    'supportUri': ?supportUri,
    'apps': <Map<String, dynamic>>[
      <String, dynamic>{
        'packageNames': <String>['com.example.app'],
        'scenes': <Map<String, dynamic>>[
          <String, dynamic>{'id': 'example.pay', 'name': '示例支付'},
        ],
        'rules': <Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'r1',
            'mode': 'a11y',
            'scene': 'example.pay',
            'when': <String, dynamic>{
              'all': <Map<String, dynamic>>[
                <String, dynamic>{'text': '支付成功'},
              ],
            },
            'emit': <String, dynamic>{'type': 'expense', 'amount': 'amount'},
          },
        ],
      },
    ],
  }),
);

/// 可编程的规则网关假实现。
class FakeAutoRulesGateway implements AutoRulesGateway {
  FakeAutoRulesGateway({
    required this.catalog,
    this.match = const InstalledMatchResult(),
    this.autoApps = const <AutoAppDto>[],
  });

  RuleCatalogDto catalog;
  InstalledMatchResult match;
  List<AutoAppDto> autoApps;
  Map<String, Uint8List> icons = <String, Uint8List>{};
  Object? loadError;
  Object? writeError;
  Object? setAppEnabledError;
  Object? loadIconsError;
  Future<RuleCatalogDto> Function()? onLoad;
  Future<RuleCatalogDto> Function(
    RuleAppDto app,
    bool ignoreVersion,
    Map<String, SceneOverrideValue> scenes,
    String? versionGroup,
  )?
  onWrite;
  Future<Map<String, Uint8List>> Function(
    RuleCatalogDto catalog,
    InstalledMatchResult match,
    bool forceRefresh,
  )?
  onLoadIcons;

  int loadCalls = 0;
  final List<bool> forceRefreshCalls = <bool>[];
  final List<({List<String> keys, bool forceRefresh})> iconCalls =
      <({List<String> keys, bool forceRefresh})>[];
  final List<
    ({
      String key,
      bool ignoreVersion,
      Map<String, SceneOverrideValue> scenes,
      String? versionGroup,
    })
  >
  writes =
      <
        ({
          String key,
          bool ignoreVersion,
          Map<String, SceneOverrideValue> scenes,
          String? versionGroup,
        })
      >[];
  final List<({String key, bool enabled})> appEnabledCalls =
      <({String key, bool enabled})>[];

  @override
  Future<RuleCatalogDto> loadCatalog() async {
    loadCalls++;
    if (onLoad != null) return onLoad!();
    if (loadError != null) throw loadError!;
    return catalog;
  }

  @override
  Future<RuleCatalogDto> writeAppOverride({
    required RuleAppDto app,
    required bool ignoreVersion,
    required Map<String, SceneOverrideValue> scenes,
    String? versionGroup,
  }) async {
    writes.add((
      key: app.key,
      ignoreVersion: ignoreVersion,
      scenes: Map<String, SceneOverrideValue>.of(scenes),
      versionGroup: versionGroup,
    ));
    if (writeError != null) throw writeError!;
    if (onWrite != null) {
      catalog = await onWrite!(app, ignoreVersion, scenes, versionGroup);
      return catalog;
    }
    final nextApps = <RuleAppDto>[
      for (final a in catalog.apps)
        if (a.key == app.key)
          RuleAppDto(
            key: a.key,
            packages: a.packages,
            probePackages: a.probePackages,
            overrideKeys: a.overrideKeys,
            watched: a.watched,
            visibleInAppTab: a.visibleInAppTab,
            activeModes: a.activeModes,
            hasVersionConstraints: a.hasVersionConstraints,
            ignoreVersion: ignoreVersion,
            builtin: a.builtin,
            subscriptionId: a.subscriptionId,
            displayName: a.displayName,
            versionGroups: a.versionGroups,
            selectedVersionGroup: versionGroup == null
                ? a.selectedVersionGroup
                : (versionGroup == 'auto' ? null : versionGroup),
            versionGroupFallback: versionGroup == null
                ? a.versionGroupFallback
                : (versionGroup == 'auto'
                      ? false
                      : !a.versionGroups.any((g) => g.id == versionGroup)),
            scenes: <RuleSceneDto>[
              for (final sc in a.scenes)
                RuleSceneDto(
                  id: sc.id,
                  nameKey: sc.nameKey,
                  name: sc.name,
                  nameEn: sc.nameEn,
                  aliases: sc.aliases,
                  enabled: scenes[sc.id]?.enabled ?? sc.enabled,
                  modes: <RuleModeStateDto>[
                    for (final m in sc.modes)
                      RuleModeStateDto(
                        mode: m.mode,
                        enabled:
                            m.enabled &&
                            !(scenes[sc.id]?.modesOff.contains(m.mode) ??
                                false),
                      ),
                  ],
                  versions: sc.versions,
                  source: sc.source,
                ),
            ],
          )
        else
          a,
    ];
    catalog = catalogDto(nextApps, warning: catalog.overrides.warning);
    return catalog;
  }

  @override
  Future<InstalledMatchResult> matchInstalledApps({
    required RuleCatalogDto catalog,
    required RstarStrings strings,
    bool forceRefresh = false,
  }) async {
    forceRefreshCalls.add(forceRefresh);
    return match;
  }

  @override
  Future<Map<String, Uint8List>> loadAppIcons({
    required RuleCatalogDto catalog,
    required InstalledMatchResult match,
    bool forceRefresh = false,
  }) async {
    final seen = <String>{};
    final keys = <String>[];
    for (final app in catalog.apps) {
      if (!app.visibleInAppTab) continue;
      if (!seen.add(app.key)) continue;
      if (!match.isInstalled(app.key)) continue;
      keys.add(app.key);
    }
    iconCalls.add((keys: keys, forceRefresh: forceRefresh));
    if (onLoadIcons != null) {
      return onLoadIcons!(catalog, match, forceRefresh);
    }
    if (loadIconsError != null) throw loadIconsError!;
    return icons;
  }

  @override
  Future<List<AutoAppDto>> loadAutoApps() async => autoApps;

  @override
  Future<void> setAppEnabled({
    required String key,
    required bool enabled,
  }) async {
    appEnabledCalls.add((key: key, enabled: enabled));
    if (setAppEnabledError != null) throw setAppEnabledError!;
    autoApps = <AutoAppDto>[
      for (final a in autoApps)
        if (a.key == key)
          AutoAppDto(key: a.key, pkgs: a.pkgs, enabled: enabled)
        else
          a,
    ];
  }
}

/// 可编程的订阅网关假实现。
class FakeAutoSubscriptionGateway implements AutoSubscriptionGateway {
  List<SubscriptionEntry> entries = <SubscriptionEntry>[];
  Object? listError;
  PickedFile picked = const PickedFile();
  Object? pickError;
  final Map<String, List<int>> linkPacks = <String, List<int>>{};
  Object? fetchError;
  Future<void> Function(String url)? onFetch;
  Object? importError;
  Object? renameError;
  Object? toggleError;
  Object? deleteError;
  Object? updateError;
  SubscriptionUpdateResult updateResult =
      const SubscriptionUpdateResult.upToDate();
  Future<SubscriptionUpdateResult> Function(
    SubscriptionEntry entry,
    AnchorConfirm confirmAnchor,
  )?
  onUpdate;
  List<String> reloadWarnings = const <String>[];

  int listCalls = 0;
  final List<
    ({String kind, String? url, String? name, String? fileName, bool force})
  >
  imports =
      <
        ({String kind, String? url, String? name, String? fileName, bool force})
      >[];
  final List<({String id, String displayName})> renames =
      <({String id, String displayName})>[];
  final List<({String id, bool enabled})> toggles =
      <({String id, bool enabled})>[];
  final List<String> deletes = <String>[];
  final List<String> corruptDeletes = <String>[];
  final List<SubscriptionEntry> updates = <SubscriptionEntry>[];
  int fetchCalls = 0;

  SubscriptionMutationResult _mutation() =>
      SubscriptionMutationResult(warnings: reloadWarnings, snapshotVersion: 1);

  @override
  Future<List<SubscriptionEntry>> listSubscriptions() async {
    listCalls++;
    if (listError != null) throw listError!;
    return List<SubscriptionEntry>.of(entries);
  }

  @override
  Future<PickedFile> pickFile() async {
    if (pickError != null) throw pickError!;
    return picked;
  }

  @override
  Future<ParsedPack> fetchLinkPack(String url) async {
    fetchCalls++;
    if (fetchError != null) throw fetchError!;
    await onFetch?.call(url);
    final bytes = linkPacks[url];
    if (bytes == null) throw const AutoSubException('network_error');
    return parseSubscriptionPack(bytes);
  }

  @override
  Future<SubscriptionMutationResult> importPack({
    required List<int> packBytes,
    String? displayName,
    required String sourceKind,
    String? sourceUrl,
    String? sourceFileName,
    required bool forceUpdate,
  }) async {
    imports.add((
      kind: sourceKind,
      url: sourceUrl,
      name: displayName,
      fileName: sourceFileName,
      force: forceUpdate,
    ));
    if (importError != null) throw importError!;
    return _mutation();
  }

  @override
  Future<SubscriptionMutationResult> renameSubscription({
    required String id,
    required String displayName,
  }) async {
    renames.add((id: id, displayName: displayName));
    if (renameError != null) throw renameError!;
    entries = <SubscriptionEntry>[
      for (final e in entries)
        if (e.id == id)
          subscriptionEntry(
            fileKey: e.fileKey,
            id: e.id,
            displayName: displayName,
            packName: e.packName,
            version: e.version,
            enabled: e.enabled,
            valid: e.valid,
            errorCode: e.errorCode,
            sourceKind: e.sourceKind,
            sourceUrl: e.sourceUrl,
            sourceFileName: e.sourceFileName,
            updateBaseUrl: e.updateBaseUrl,
            importedAtMs: e.importedAtMs,
            updatedAtMs: e.updatedAtMs,
            appCount: e.appCount,
            ruleCount: e.ruleCount,
            meta: e.meta,
          )
        else
          e,
    ];
    return _mutation();
  }

  @override
  Future<SubscriptionMutationResult> setSubscriptionEnabled({
    required String id,
    required bool enabled,
  }) async {
    toggles.add((id: id, enabled: enabled));
    if (toggleError != null) throw toggleError!;
    entries = <SubscriptionEntry>[
      for (final e in entries)
        if (e.id == id)
          subscriptionEntry(
            fileKey: e.fileKey,
            id: e.id,
            displayName: e.displayName,
            packName: e.packName,
            version: e.version,
            enabled: enabled,
            valid: e.valid,
            errorCode: e.errorCode,
            sourceKind: e.sourceKind,
            sourceUrl: e.sourceUrl,
            sourceFileName: e.sourceFileName,
            updateBaseUrl: e.updateBaseUrl,
            importedAtMs: e.importedAtMs,
            updatedAtMs: e.updatedAtMs,
            appCount: e.appCount,
            ruleCount: e.ruleCount,
            meta: e.meta,
          )
        else
          e,
    ];
    return _mutation();
  }

  @override
  Future<SubscriptionMutationResult> deleteSubscription({
    required String id,
  }) async {
    deletes.add(id);
    if (deleteError != null) throw deleteError!;
    entries = <SubscriptionEntry>[
      for (final e in entries)
        if (e.id != id) e,
    ];
    return _mutation();
  }

  @override
  Future<SubscriptionMutationResult> deleteCorruptSubscription({
    required String fileKey,
  }) async {
    corruptDeletes.add(fileKey);
    if (deleteError != null) throw deleteError!;
    entries = <SubscriptionEntry>[
      for (final e in entries)
        if (e.fileKey != fileKey) e,
    ];
    return _mutation();
  }

  @override
  Future<SubscriptionUpdateResult> updateSubscription(
    SubscriptionEntry entry, {
    required AnchorConfirm confirmAnchor,
  }) async {
    updates.add(entry);
    if (updateError != null) throw updateError!;
    if (onUpdate != null) return onUpdate!(entry, confirmAnchor);
    return updateResult;
  }
}
