// 订阅 UI 视图模型、错误码映射与更新流程结果类型（ADR-0082 §5）。
library;

import '../../cloud/alipan.dart';
import '../../l10n.dart';
import '../../network_gate.dart';
import '../../rust/api.dart';
import 'auto_rules_fetch.dart';
import 'auto_subscription_parser.dart';
import 'strict_json.dart';

/// 从异常/错误串提取稳定错误码（不把原始长文本当用户文案）。
String errorCodeOf(Object error) {
  if (error is NetworkDisabledException) return NetworkDisabledException.code;
  if (error is AlipanException && error.code == 'network_disabled') {
    return 'network_disabled';
  }
  if (error is AutoSubException) return error.code;
  final raw = error is BridgeError
      ? error.message
      : (error is String ? error : '$error');
  var trimmed = raw.trim();
  if (trimmed.isEmpty) return '';
  if (trimmed.startsWith('RULE_ERR:')) {
    trimmed = trimmed.substring('RULE_ERR:'.length).trim();
  }
  if (trimmed.isEmpty) return '';
  final first = trimmed.split(RegExp(r'[:：\s]')).first;
  return first.trim();
}

/// 订阅稳定错误码 → 本地化文案（未知/内部码回退通用提示）。
String subscriptionErrorText(String? code, RstarStrings s) {
  final key = (code ?? '').trim();
  return switch (key) {
    'file_too_large' => s.autoSubErrorFileTooLarge,
    'too_many_subscriptions' => s.autoSubErrorTooMany,
    'rules_storage_limit' => s.autoSubErrorStorageLimit,
    'network_disabled' => s.autoSubErrorNetworkDisabled,
    'network_error' => s.autoSubErrorNetwork,
    'timeout' => s.autoSubErrorTimeout,
    'invalid_utf8' => s.autoSubErrorInvalidUtf8,
    'invalid_json' => s.autoSubErrorInvalidJson,
    'json5_unsupported' => s.autoSubErrorJson5,
    'zip_unsupported' => s.autoSubErrorZip,
    'unsupported_schema' => s.autoSubErrorUnsupportedSchema,
    'min_engine_too_new' => s.autoSubErrorMinEngine,
    'min_engine_required' => s.autoSubErrorMinEngineRequired,
    'duplicate_subscription_id' => s.autoSubErrorDuplicateId,
    'version_not_advanced' => s.autoSubErrorVersionNotAdvanced,
    'storage_error' => s.autoSubErrorStorage,
    'storage_conflict' => s.autoSubErrorConflict,
    'unsupported_rule_feature' => s.autoSubErrorUnsupportedFeature,
    'invalid_scene' => s.autoSubErrorInvalidScene,
    'too_many_rules' => s.autoSubErrorTooManyRules,
    'id_mismatch' => s.autoSubErrorIdMismatch,
    'invalid_display_name' => s.autoSubErrorInvalidName,
    'official_id_source_conflict' => s.autoSubErrorOfficialIdConflict,
    'official_archive_not_allowed' => s.autoSubErrorOfficialArchiveNotAllowed,
    'archive_not_found' => s.autoSubErrorArchiveNotFound,
    'archive_corrupt' => s.autoSubErrorArchiveCorrupt,
    'invalid_pkg_key' => s.autoRulesSourceWriteFailed,
    'invalid_pack_id' => s.autoRulesSourceWriteFailed,
    'withdrawn' => s.rulesOfficialManualDisabledWithdrawn,
    'not_agreed' => s.rulesConsentRequiredForNetwork,
    'not_found' => s.autoSubErrorNotFound,
    'invalid_url' => s.autoSubInvalidUrl,
    _ => s.autoSubErrorGeneric,
  };
}

/// 包内可选元数据（来自 wrapper 的 `pack` 原始对象；Rust 运行时不消费）。
class SubscriptionPackMeta {
  /// 创建元数据。
  const SubscriptionPackMeta({
    this.updateUrl,
    this.checkUpdateUrl,
    this.author,
    this.supportUri,
    this.appNamesByIndex = const <String?>[],
  });

  /// 包内更新地址。
  final String? updateUrl;

  /// 包内检查更新地址。
  final String? checkUpdateUrl;

  /// 作者。
  final String? author;

  /// 支持链接（仅 https:// 可点）。
  final String? supportUri;

  /// wrapper `pack.apps` 中各应用声明的显示名；缺失或非法项为 null。
  final List<String?> appNamesByIndex;

  /// 空元数据。
  static const SubscriptionPackMeta empty = SubscriptionPackMeta();
}

/// 从 wrapper JSON 文本提取 `pack` 元数据；解析失败返回空（不崩、不猜）。
SubscriptionPackMeta packMetaFromWrapperBytes(List<int> bytes) {
  try {
    final decoded = decodeStrictJsonBytes(bytes, maxBytes: kMaxWrapperBytes);
    if (decoded is! Map) return SubscriptionPackMeta.empty;
    final pack = decoded['pack'];
    if (pack is! Map) return SubscriptionPackMeta.empty;
    String? read(String key) {
      final v = pack[key];
      if (v is! String) return null;
      return v.isEmpty ? null : v;
    }

    return SubscriptionPackMeta(
      updateUrl: read('updateUrl'),
      checkUpdateUrl: read('checkUpdateUrl'),
      author: read('author'),
      supportUri: read('supportUri'),
      appNamesByIndex: _readAppNamesByIndex(pack['apps']),
    );
  } catch (_) {
    return SubscriptionPackMeta.empty;
  }
}

List<String?> _readAppNamesByIndex(Object? apps) {
  if (apps is! List) return const <String?>[];
  final names = <String?>[];
  for (final item in apps) {
    if (item is! Map) {
      names.add(null);
      continue;
    }
    final raw = item['name'];
    if (raw is! String) {
      names.add(null);
      continue;
    }
    final trimmed = raw.trim();
    names.add(trimmed.isEmpty ? null : trimmed);
  }
  return List<String?>.unmodifiable(names);
}

/// 从 wrapper JSON 提取顶层 `packSha256`（64 位小写 hex）；解析失败返回 null。
String? wrapperPackSha256(List<int> bytes) {
  try {
    final decoded = decodeStrictJsonBytes(bytes, maxBytes: kMaxWrapperBytes);
    if (decoded is! Map) return null;
    final value = decoded['packSha256'];
    if (value is! String || value.length != 64) return null;
    return value;
  } catch (_) {
    return null;
  }
}

/// 订阅列表条目视图模型（有效或损坏）。
class SubscriptionEntry {
  /// 创建条目。
  const SubscriptionEntry({
    required this.fileKey,
    required this.id,
    required this.displayName,
    required this.packName,
    required this.version,
    required this.enabled,
    required this.valid,
    required this.errorCode,
    required this.sourceKind,
    required this.sourceUrl,
    required this.sourceFileName,
    required this.updateBaseUrl,
    required this.importedAtMs,
    required this.updatedAtMs,
    required this.appCount,
    required this.ruleCount,
    this.meta = SubscriptionPackMeta.empty,
  });

  /// 由 Rust DTO 与 wrapper 元数据构造。
  factory SubscriptionEntry.fromDto(
    RuleSubscriptionDto dto,
    SubscriptionPackMeta meta,
  ) => SubscriptionEntry(
    fileKey: dto.fileKey,
    id: dto.id,
    displayName: dto.displayName ?? dto.packName,
    packName: dto.packName,
    version: dto.version.toInt(),
    enabled: dto.enabled,
    valid: dto.valid,
    errorCode: dto.errorCode,
    sourceKind: dto.sourceKind,
    sourceUrl: dto.sourceUrl,
    sourceFileName: dto.sourceFileName,
    updateBaseUrl: dto.updateBaseUrl,
    importedAtMs: dto.importedAtMs.toInt(),
    updatedAtMs: dto.updatedAtMs.toInt(),
    appCount: dto.appCount.toInt(),
    ruleCount: dto.ruleCount.toInt(),
    meta: meta,
  );

  /// wrapper 文件名键（64 位 hex）。
  final String fileKey;

  /// 包 id；损坏文件为 null。
  final String? id;

  /// 显示名（`displayName ?? pack.name`）。
  final String displayName;

  /// 包内名称。
  final String packName;

  /// 包版本。
  final int version;

  /// 是否启用。
  final bool enabled;

  /// 是否校验通过。
  final bool valid;

  /// 损坏错误码。
  final String? errorCode;

  /// `link` | `file`。
  final String sourceKind;

  /// 链接来源 URL（仅本机使用）。
  final String? sourceUrl;

  /// 文件来源 basename。
  final String? sourceFileName;

  /// 文件订阅更新锚点。
  final String? updateBaseUrl;

  /// 首次导入时间。
  final int importedAtMs;

  /// 最近更新时间。
  final int updatedAtMs;

  /// 应用数。
  final int appCount;

  /// 规则数。
  final int ruleCount;

  /// 包内元数据。
  final SubscriptionPackMeta meta;
}

/// 列表排序：有效项按 `importedAtMs` 升序、`id` 字典序升序；损坏项排后按 fileKey。
List<SubscriptionEntry> sortSubscriptionEntries(List<SubscriptionEntry> list) {
  final sorted = List<SubscriptionEntry>.of(list);
  sorted.sort((SubscriptionEntry a, SubscriptionEntry b) {
    if (a.valid != b.valid) return a.valid ? -1 : 1;
    if (a.valid) {
      final byTime = a.importedAtMs.compareTo(b.importedAtMs);
      if (byTime != 0) return byTime;
      return (a.id ?? '').compareTo(b.id ?? '');
    }
    return a.fileKey.compareTo(b.fileKey);
  });
  return sorted;
}

/// 文件订阅：有锚点时用锚点；无锚点时用包内 `updateUrl`（仅完整 https 可用）。
bool entryHasUpdateAddress(SubscriptionEntry entry) {
  if (!entry.valid) return false;
  if (entry.sourceKind == 'link') return isValidHttpsUrl(entry.sourceUrl);
  if (entry.sourceKind == 'file') {
    if (entry.updateBaseUrl != null) {
      return isValidHttpsUrl(entry.updateBaseUrl);
    }
    return isValidHttpsUrl(entry.meta.updateUrl);
  }
  return false;
}

/// 文件订阅无锚点且包内 `updateUrl` 存在但非法（显示「更新地址无效，可重新导入」）。
bool entryUpdateAddressInvalid(SubscriptionEntry entry) {
  if (!entry.valid || entry.sourceKind != 'file') return false;
  if (entry.updateBaseUrl != null) return false;
  final raw = entry.meta.updateUrl;
  return raw != null && raw.isNotEmpty && !isValidHttpsUrl(raw);
}

/// 订阅来源展示：链接给 host，文件给本地文件名，损坏为空。
String subscriptionSourceLabel(SubscriptionEntry entry, RstarStrings s) {
  if (!entry.valid) return '';
  if (entry.sourceKind == 'link') {
    return hostOfUrl(entry.sourceUrl) ?? '';
  }
  return s.autoSubSourceFile(entry.sourceFileName ?? '');
}

/// 链接来源的脱敏 URL（不含 query/fragment/长 token 段）；非链接返回空。
String subscriptionRedactedUrl(SubscriptionEntry entry) {
  if (!entry.valid || entry.sourceKind != 'link') return '';
  return redactUrlForDisplay(entry.sourceUrl ?? '');
}

/// 订阅重载结果摘要（version + warnings）。
class SubscriptionMutationResult {
  /// 创建结果。
  const SubscriptionMutationResult({
    this.warnings = const <String>[],
    this.snapshotVersion,
  });

  /// Rust `reload_subscriptions()` 返回的警告（稳定错误码+序号/行号）。
  final List<String> warnings;

  /// 当前快照 version。
  final int? snapshotVersion;
}

/// 更新流程结果。
enum UpdateOutcome {
  /// 检查更新发现已是最新。
  upToDate,

  /// 全量更新成功。
  updated,

  /// 用户取消确认（不写入）。
  cancelled,

  /// 失败，旧包与旧锚点保留。
  failed,
}

/// 需要用户确认的更新地址变更。
class UpdateAnchorPrompt {
  /// 创建确认提示。
  const UpdateAnchorPrompt({
    required this.initial,
    required this.oldHost,
    required this.newHost,
  });

  /// true = 文件订阅首次更新（包内地址来自规则包）；false = 更新包换 host。
  final bool initial;

  /// 原 host（首次更新为空）。
  final String oldHost;

  /// 新 host。
  final String newHost;
}

/// 更新确认回调（返回 true 继续）。
typedef AnchorConfirm = Future<bool> Function(UpdateAnchorPrompt prompt);

/// 更新结果。
class SubscriptionUpdateResult {
  /// 创建结果。
  const SubscriptionUpdateResult({
    required this.outcome,
    this.errorCode,
    this.mutation,
    this.infoWarnings = const <String>[],
  });

  /// 已是最新。
  const SubscriptionUpdateResult.upToDate()
    : outcome = UpdateOutcome.upToDate,
      errorCode = null,
      mutation = null,
      infoWarnings = const <String>[];

  /// 已更新。
  const SubscriptionUpdateResult.updated(
    this.mutation, {
    this.infoWarnings = const <String>[],
  }) : outcome = UpdateOutcome.updated,
       errorCode = null;

  /// 已取消。
  const SubscriptionUpdateResult.cancelled()
    : outcome = UpdateOutcome.cancelled,
      errorCode = null,
      mutation = null,
      infoWarnings = const <String>[];

  /// 失败。
  const SubscriptionUpdateResult.failed(String code)
    : outcome = UpdateOutcome.failed,
      errorCode = code,
      mutation = null,
      infoWarnings = const <String>[];

  /// 结果类别。
  final UpdateOutcome outcome;

  /// 失败错误码。
  final String? errorCode;

  /// 更新成功后的重载摘要。
  final SubscriptionMutationResult? mutation;

  /// 信息级警告（如 `updateUrl_host_ignored`，不直接显示给用户）。
  final List<String> infoWarnings;
}

/// 按 Unicode code points 截断字符串。
String truncateRunes(String raw, int maxRunes) {
  final runes = raw.runes.toList();
  if (runes.length <= maxRunes) return raw;
  return String.fromCharCodes(runes.take(maxRunes));
}

/// 文件来源 basename 清洗：只留 basename、去控制字符、≤100 code points。
String sanitizeSourceFileName(String raw) {
  var name = raw.replaceAll('\\', '/');
  name = name.split('/').last;
  name = String.fromCharCodes(
    name.runes.where((int c) => !(c < 0x20 || (c >= 0x7f && c <= 0x9f))),
  ).trim();
  if (name.isEmpty || name == '.' || name == '..') name = 'rules.json';
  return truncateRunes(name, 100);
}

/// 来源优先选择候选（跨 pack，两层选择中的来源层；ADR-0100 覆盖层）。
class RuleSourceCandidate {
  /// 创建候选来源。
  const RuleSourceCandidate({
    required this.packId,
    required this.displayName,
    required this.author,
    required this.version,
    required this.enabled,
    required this.valid,
    required this.installedVersionAvailable,
  });

  /// 订阅 pack id（内部标识，只在展开详情展示）。
  final String packId;

  /// 订阅显示名。
  final String displayName;

  /// 作者（空表示包内未声明）。
  final String author;

  /// 订阅包版本。
  final int version;

  /// 是否启用。
  final bool enabled;

  /// 是否有效。
  final bool valid;

  /// 当前已安装版本是否可用；null 表示未检测到安装/版本未知。
  final bool? installedVersionAvailable;

  /// 是否可作为有效候选（启用、有效且适用于已装版本）。
  bool get usable => enabled && valid && installedVersionAvailable != false;
}

/// `pkg_key` 与 Rust 同口径校验：`[A-Za-z0-9_.-]{1,128}`，禁止 `.` 开头或 `..`。
bool isValidSourcePkgKey(String key) {
  if (key.isEmpty ||
      key.length > 128 ||
      key.startsWith('.') ||
      key.contains('..')) {
    return false;
  }
  for (final c in key.codeUnits) {
    final ok =
        (c >= 0x30 && c <= 0x39) ||
        (c >= 0x41 && c <= 0x5a) ||
        (c >= 0x61 && c <= 0x7a) ||
        c == 0x2e ||
        c == 0x5f ||
        c == 0x2d;
    if (!ok) return false;
  }
  return true;
}

/// 运行时包名 spec 匹配：精确相等或以 `.` 结尾前缀（大小写敏感）。
bool packageSpecMatchesPkg(String spec, String pkg) {
  if (spec.endsWith('.')) return pkg.startsWith(spec);
  return spec == pkg;
}

/// 两个包名 spec 是否有覆盖交集（用于列出覆盖 App 的来源）。
bool packageSpecsOverlap(String a, String b) {
  if (a == b) return true;
  if (packageSpecMatchesPkg(a, b)) return true;
  if (packageSpecMatchesPkg(b, a)) return true;
  if (a.endsWith('.') && b.endsWith('.')) {
    return a.startsWith(b) || b.startsWith(a);
  }
  return false;
}

/// App 对应的来源偏好 `pkg_key` 列表（优先包名 spec，空时回退覆盖键）。
List<String> sourcePreferenceKeysForApp(RuleAppDto app) {
  final out = <String>[];
  void addAll(Iterable<String> values) {
    for (final raw in values) {
      final key = raw.trim();
      if (isValidSourcePkgKey(key) && !out.contains(key)) out.add(key);
    }
  }

  addAll(app.packages);
  if (out.isEmpty) addAll(app.overrideKeys);
  if (out.isEmpty && isValidSourcePkgKey(app.key)) out.add(app.key);
  return out;
}

/// 按运行时包名查找优先 pack id：精确 key 优先，否则最长 `.` 前缀 key。
String? preferredPackIdForPackage(
  List<RuleSourcePreferenceItemDto> preferred,
  String pkg,
) {
  for (final item in preferred) {
    if (isValidSourcePkgKey(item.pkgKey) && item.pkgKey == pkg) {
      return item.packId;
    }
  }
  String? bestId;
  var bestLen = -1;
  for (final item in preferred) {
    final key = item.pkgKey;
    if (!isValidSourcePkgKey(key) ||
        !key.endsWith('.') ||
        !pkg.startsWith(key)) {
      continue;
    }
    if (key.length > bestLen) {
      bestLen = key.length;
      bestId = item.packId;
    }
  }
  return bestId;
}

/// 从偏好里解析某 App 当前选中的来源 pack id；未选返回 null（自动）。
String? selectedSourcePackIdForApp(
  RuleAppDto app,
  List<RuleSourcePreferenceItemDto> preferred,
) {
  for (final key in sourcePreferenceKeysForApp(app)) {
    final packId = preferredPackIdForPackage(preferred, key);
    if (packId != null) return packId;
  }
  return null;
}

/// 需要在「自动」时清除的偏好 key：App 自身 key + 当前影响这些 key 的已有前缀键。
List<String> sourcePreferenceKeysToClear(
  RuleAppDto app,
  List<RuleSourcePreferenceItemDto> preferred,
) {
  final keys = sourcePreferenceKeysForApp(app);
  for (final item in preferred) {
    final existing = item.pkgKey;
    if (!isValidSourcePkgKey(existing)) continue;
    final affects = keys.any(
      (key) =>
          existing == key ||
          packageSpecMatchesPkg(existing, key) ||
          packageSpecMatchesPkg(key, existing),
    );
    if (affects && !keys.contains(existing)) keys.add(existing);
  }
  return keys;
}

int? _asIntValue(Object? value) {
  if (value is int) return value;
  if (value is BigInt) return value.toInt();
  if (value is num) return value.toInt();
  if (value is String) return int.tryParse(value);
  return null;
}

bool _constraintMatchesVersion({
  required List<String> namesAny,
  required String? prefix,
  required int? codesMin,
  required int? codesMax,
  required Iterable<Object?> codesAny,
  required Iterable<Object?> excludeCodes,
  required String versionName,
  required int? versionCode,
}) {
  final hasName = versionName.trim().isNotEmpty;
  final name = versionName.trim();
  final hasCode = versionCode != null && versionCode >= 0;
  final code = hasCode ? versionCode : null;
  final anyCodes = codesAny.map(_asIntValue).toSet();
  final excluded = excludeCodes.map(_asIntValue).toSet();
  final anyDeclared =
      namesAny.isNotEmpty ||
      prefix != null ||
      codesMin != null ||
      codesMax != null ||
      anyCodes.isNotEmpty ||
      excluded.isNotEmpty;
  if (!anyDeclared) return true;
  if (namesAny.isNotEmpty) {
    if (!hasName || !namesAny.contains(name)) return false;
  }
  if (prefix != null) {
    if (!hasName || !name.startsWith(prefix)) return false;
  }
  if (codesMin != null) {
    if (code == null || code < codesMin) return false;
  }
  if (codesMax != null) {
    if (code == null || code > codesMax) return false;
  }
  if (anyCodes.isNotEmpty) {
    if (code == null || !anyCodes.contains(code)) return false;
  }
  if (excluded.isNotEmpty) {
    if (code == null || excluded.contains(code)) return false;
  }
  return true;
}

bool _versionGroupMatchesInstalled(
  RuleVersionGroupDto group, {
  required String versionName,
  required int? versionCode,
}) => _constraintMatchesVersion(
  namesAny: group.namesAny,
  prefix: group.prefix,
  codesMin: group.codesMin?.toInt(),
  codesMax: group.codesMax?.toInt(),
  codesAny: group.codesAny,
  excludeCodes: group.excludeCodes,
  versionName: versionName,
  versionCode: versionCode,
);

bool _versionDtoMatchesInstalled(
  RuleVersionDto version, {
  required String versionName,
  required int? versionCode,
}) => _constraintMatchesVersion(
  namesAny: version.namesAny,
  prefix: version.prefix,
  codesMin: version.codesMin?.toInt(),
  codesMax: version.codesMax?.toInt(),
  codesAny: version.codesAny,
  excludeCodes: version.excludeCodes,
  versionName: versionName,
  versionCode: versionCode,
);

/// 当前已安装版本对该订阅 App 是否可用；未检测/缺版本证据返回 null。
bool? installedVersionAvailableForApp(
  RuleAppDto app, {
  required bool installed,
  String? versionName,
  int? versionCode,
  bool singlePackageVersionKnown = true,
}) {
  if (!installed || !singlePackageVersionKnown) return null;
  if (app.ignoreVersion) return true;
  if (app.versionGroups.isNotEmpty) {
    if (app.selectedVersionGroup != null &&
        !app.versionGroupFallback &&
        app.versionGroups.any((g) => g.id == app.selectedVersionGroup)) {
      return true;
    }
    final name = (versionName ?? '').trim();
    final hasName = name.isNotEmpty;
    final hasCode = versionCode != null && versionCode >= 0;
    if (!hasName && !hasCode) return null;
    return app.versionGroups.any(
      (g) => _versionGroupMatchesInstalled(
        g,
        versionName: name,
        versionCode: versionCode,
      ),
    );
  }
  if (!app.hasVersionConstraints) return true;
  final name = (versionName ?? '').trim();
  final hasName = name.isNotEmpty;
  final hasCode = versionCode != null && versionCode >= 0;
  if (!hasName && !hasCode) return null;
  final constraints = <RuleVersionDto>[];
  for (final scene in app.scenes) {
    for (final v in scene.versions) {
      if (v.kind != 'none') constraints.add(v);
    }
  }
  if (constraints.isEmpty) return true;
  return constraints.any(
    (v) => _versionDtoMatchesInstalled(
      v,
      versionName: name,
      versionCode: versionCode,
    ),
  );
}

/// 列出覆盖目标 App 的所有订阅来源（按目录来源顺序，去重 pack id）。
List<RuleSourceCandidate> buildRuleSourceCandidates({
  required RuleAppDto app,
  required List<RuleAppDto> catalogApps,
  required List<SubscriptionEntry> entries,
  required bool installed,
  String? versionName,
  int? versionCode,
}) {
  final targetKeys = sourcePreferenceKeysForApp(app);
  if (targetKeys.isEmpty) return const <RuleSourceCandidate>[];
  final entriesById = <String, SubscriptionEntry>{
    for (final entry in entries)
      if (entry.valid && entry.id != null) entry.id!: entry,
  };
  final out = <RuleSourceCandidate>[];
  final seen = <String>{};
  for (final subApp in catalogApps) {
    final packId = subApp.subscriptionId;
    if (packId == null || packId.isEmpty || !seen.add(packId)) continue;
    final covers = subApp.packages.any(
      (spec) => targetKeys.any((key) => packageSpecsOverlap(spec, key)),
    );
    if (!covers) continue;
    final entry = entriesById[packId];
    final rawName = (entry?.displayName ?? subApp.displayName ?? '').trim();
    out.add(
      RuleSourceCandidate(
        packId: packId,
        displayName: rawName.isEmpty ? packId : rawName,
        author: (entry?.meta.author ?? '').trim(),
        version: entry?.version ?? 0,
        enabled: entry?.enabled ?? true,
        valid: entry?.valid ?? true,
        installedVersionAvailable: installedVersionAvailableForApp(
          subApp,
          installed: installed,
          versionName: versionName,
          versionCode: versionCode,
        ),
      ),
    );
  }
  return out;
}
