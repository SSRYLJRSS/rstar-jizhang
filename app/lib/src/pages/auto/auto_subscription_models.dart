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
    'duplicate_subscription_id' => s.autoSubErrorDuplicateId,
    'version_not_advanced' => s.autoSubErrorVersionNotAdvanced,
    'storage_error' => s.autoSubErrorStorage,
    'storage_conflict' => s.autoSubErrorConflict,
    'unsupported_rule_feature' => s.autoSubErrorUnsupportedFeature,
    'invalid_scene' => s.autoSubErrorInvalidScene,
    'too_many_rules' => s.autoSubErrorTooManyRules,
    'id_mismatch' => s.autoSubErrorIdMismatch,
    'invalid_display_name' => s.autoSubErrorInvalidName,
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
  });

  /// 包内更新地址。
  final String? updateUrl;

  /// 包内检查更新地址。
  final String? checkUpdateUrl;

  /// 作者。
  final String? author;

  /// 支持链接（仅 https:// 可点）。
  final String? supportUri;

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
    );
  } catch (_) {
    return SubscriptionPackMeta.empty;
  }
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
