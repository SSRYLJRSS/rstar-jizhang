// 订阅规则包导入校验（ADR-0082 / ADR-0084 §2–§3 / ADR-0102）：大小/魔数/严格 UTF-8/
// JSON5 探针/严格 JSON 由共享 `strict_json.dart` 完成；这里按 `schema` 分派：`schema: 1`
// 走冻结 v1 结构与静态校验，`schema: 2` 只做最小封套（顶层字段顺序 + apps/scenes/rules
// 形状与计数），不复制完整 v2 静态校验表。Rust `compile_pack` 仍是语义权威——写盘前必须
// 通过 Rust 校验；错误码、字段路径与首错顺序和 Rust 保持一致。
library;

import 'strict_json.dart';

/// 导入原始包大小上限（1 MiB）。
const int kMaxPackBytes = 1024 * 1024;

/// 单 wrapper 上限（2 MiB；订阅存储/备份口径）。
const int kMaxWrapperBytes = 2 * 1024 * 1024;

/// 订阅总数上限（含停用）。
const int kMaxSubscriptions = 64;

/// 受管规则总字节上限（override + 全部 wrapper）。
const int kMaxRulesTotalBytes = 16 * 1024 * 1024;

/// 当前引擎版本（与 Rust `v1rules::ENGINE_V1` 对齐）。
const int kEngineV1 = 1;

/// v2 所需引擎版本（与 Rust `v2schema::ENGINE_V2` 对齐）。
const int kEngineV2 = 2;

const int _maxRulesPerPack = 200;
const int _maxAppsPerPack = 50;
const int _maxStringChars = 512;

const Set<String> _topKeys = <String>{
  'schema',
  'id',
  'name',
  'version',
  'minEngine',
  'apps',
  'updateUrl',
  'checkUpdateUrl',
  'author',
  'supportUri',
};
const Set<String> _v2TopKeys = <String>{
  'schema',
  'id',
  'name',
  'version',
  'minEngine',
  'defs',
  'apps',
  'updateUrl',
  'checkUpdateUrl',
  'author',
  'supportUri',
};
const Set<String> _appKeys = <String>{
  'packageNames',
  'scenes',
  'rules',
  'name',
};
const Set<String> _sceneKeys = <String>{'id', 'name', 'nameEn', 'aliases'};
const Set<String> _ruleKeys = <String>{
  'id',
  'name',
  'mode',
  'scene',
  'version',
  'when',
  'extract',
  'emit',
  'examples',
};
const Set<String> _versionKeys = <String>{'names', 'codes', 'excludeCodes'};
const Set<String> _namesKeys = <String>{'prefix', 'any'};
const Set<String> _codesKeys = <String>{'min', 'max', 'any'};
const Set<String> _whenKeys = <String>{
  'activityIds',
  'excludeActivityIds',
  'all',
  'any',
  'none',
  'pageKind',
};
const Set<String> _pairKeys = <String>{'label', 'value'};
const Set<String> _extractFields = <String>{
  'amount',
  'merchant',
  'orderId',
  'time',
  'account',
  'accountTo',
  'note',
};
const List<String> _extractFieldOrder = <String>[
  'amount',
  'merchant',
  'orderId',
  'time',
  'account',
  'accountTo',
  'note',
];
const Set<String> _extractFieldProps = <String>{
  'from',
  'type',
  'label',
  'take',
  'optional',
};
const Set<String> _emitKeys = <String>{
  'type',
  'amount',
  'currency',
  'time',
  'merchant',
  'note',
  'accountFrom',
  'accountTo',
  'orderId',
  'categoryHint',
};
const List<String> _emitOptionalKeys = <String>[
  'currency',
  'time',
  'merchant',
  'note',
  'accountFrom',
  'accountTo',
  'orderId',
  'categoryHint',
];
const Set<String> _exampleKeys = <String>{'name', 'texts'};
const Set<String> _pageKinds = <String>{
  'PaySuccess',
  'ReceiveSuccess',
  'TransferSuccess',
  'BillDetail',
  'Unknown',
};

/// 订阅校验/解析异常（稳定错误码 + 首错字段路径）。
class AutoSubException implements Exception {
  /// 创建异常。
  const AutoSubException(this.code, [this.field]);

  /// 稳定错误码（与 Rust 错误码一致，如 `invalid_json` / `json5_unsupported`）。
  final String code;

  /// 首错字段路径（需要锁定首错位置时给出）。
  final String? field;

  @override
  String toString() => code;
}

/// 校验通过的规则包摘要（v1 完整校验或 v2 最小封套；供确认 sheet 与更新流程使用）。
class ParsedPack {
  /// 创建摘要。
  const ParsedPack({
    required this.id,
    required this.name,
    required this.version,
    required this.minEngine,
    required this.appCount,
    required this.ruleCount,
    this.updateUrl,
    this.checkUpdateUrl,
    this.author,
    this.supportUri,
    this.raw = const <String, dynamic>{},
    this.rawBytes = const <int>[],
  });

  /// 稳定包 id。
  final String id;

  /// 包内名称（ASCII trim 后）。
  final String name;

  /// 包版本（非负整数）。
  final int version;

  /// 最低引擎版本。
  final int minEngine;

  /// 应用数。
  final int appCount;

  /// 规则总数。
  final int ruleCount;

  /// 可选更新地址原始值（不在此处判定 URL 是否可用）。
  final String? updateUrl;

  /// 可选检查更新地址原始值。
  final String? checkUpdateUrl;

  /// 可选作者文本（ASCII trim 后）。
  final String? author;

  /// 可选支持链接原始值。
  final String? supportUri;

  /// 原始顶层对象（严格 JSON 解码结果，仅本地流程使用）。
  final Map<String, dynamic> raw;

  /// 校验通过的原始包字节（写入 wrapper 用）。
  final List<int> rawBytes;
}

/// 解析并校验订阅包字节；失败抛 [AutoSubException]。
///
/// 严格 JSON 解码与控制字符检查后按 `schema` 分派：`1` 走 v1 原路径，`2` 走 v2 最小封套；
/// `schema` 缺失/非整数报 `invalid_json`@`schema`，其它整数（0/3 等）报
/// `unsupported_schema`@`schema`。
ParsedPack parseSubscriptionPack(List<int> bytes) {
  final root = _decodePackRoot(bytes);
  _checkNoControls(root, '');
  final schema = _readSchemaForDispatch(root);
  if (schema == 1) {
    return _validateV1(root, bytes);
  }
  if (schema == 2) {
    return _validateV2Envelope(root, bytes);
  }
  _err('unsupported_schema', 'schema');
}

int _readSchemaForDispatch(Map<String, dynamic> root) {
  if (!root.containsKey('schema')) _err('invalid_json', 'schema');
  final schema = root['schema'];
  if (!strictJsonIsMathInteger(schema)) _err('invalid_json', 'schema');
  if (schema is! int) _err('invalid_json', 'schema');
  return schema;
}

/// 旧版 v1 解析入口（不做 schema2 分派；保留原首错顺序供旧客户端拒码向量校验，
/// 对齐 Rust `compile_pack_v1_legacy`）。新代码使用 [parseSubscriptionPack]。
ParsedPack parseSubscriptionPackV1Legacy(List<int> bytes) {
  return _validateV1(_decodePackRoot(bytes), bytes);
}

Map<String, dynamic> _decodePackRoot(List<int> bytes) {
  if (bytes.length > kMaxPackBytes) {
    throw const AutoSubException('file_too_large');
  }
  Object? decoded;
  try {
    decoded = decodeStrictJsonBytes(bytes, maxBytes: kMaxPackBytes);
  } on StrictJsonException catch (e) {
    throw AutoSubException(e.code);
  }
  if (decoded is! Map) {
    throw const AutoSubException('invalid_json');
  }
  return Map<String, dynamic>.from(decoded);
}

// ===== 公共校验辅助 =====

bool _isAsciiWs(int c) =>
    c == 0x09 || c == 0x0a || c == 0x0b || c == 0x0c || c == 0x0d || c == 0x20;

String _asciiTrim(String s) {
  var start = 0;
  var end = s.length;
  while (start < end && _isAsciiWs(s.codeUnitAt(start))) {
    start++;
  }
  while (end > start && _isAsciiWs(s.codeUnitAt(end - 1))) {
    end--;
  }
  return s.substring(start, end);
}

bool _isForbiddenControlRune(int c) => c <= 0x1F || (c >= 0x7F && c <= 0x9F);

String _joinPath(String prefix, String key) =>
    prefix.isEmpty ? key : '$prefix.$key';

Never _err(String code, String? field) => throw AutoSubException(code, field);

void _checkNoControls(Object? value, String path) {
  if (value is String) {
    if (value.runes.any(_isForbiddenControlRune)) {
      _err('invalid_json', path);
    }
    return;
  }
  if (value is List) {
    for (var i = 0; i < value.length; i++) {
      _checkNoControls(value[i], '$path[$i]');
    }
    return;
  }
  if (value is Map) {
    for (final entry in value.entries) {
      final key = entry.key;
      if (key is String) {
        if (key.runes.any(_isForbiddenControlRune)) {
          _err('invalid_json', path);
        }
        _checkNoControls(entry.value, _joinPath(path, key));
      }
    }
  }
}

Map<String, dynamic> _requireObject(Object? value, String field, String code) {
  if (value is! Map) _err(code, field);
  return Map<String, dynamic>.from(value);
}

void _checkUnknownKeys(
  Map<String, dynamic> map,
  Set<String> allowed,
  String prefix,
) {
  for (final key in map.keys) {
    if (!allowed.contains(key)) {
      _err('unsupported_rule_feature', _joinPath(prefix, key));
    }
  }
}

String _checkTrimmedString(Object? value, String field, int maxChars) {
  if (value is! String) _err('invalid_json', field);
  if (value.runes.any(_isForbiddenControlRune)) {
    _err('invalid_json', field);
  }
  final trimmed = _asciiTrim(value);
  final len = trimmed.runes.length;
  if (len == 0 || len > maxChars) _err('invalid_json', field);
  return trimmed;
}

String? _optionalTrimmed(
  Map<String, dynamic> map,
  String key,
  String field,
  int maxChars,
) {
  if (!map.containsKey(key)) return null;
  return _checkTrimmedString(map[key], field, maxChars);
}

String _checkUrlString(Object? value, String field) {
  if (value is! String) _err('invalid_json', field);
  if (value.runes.any(_isForbiddenControlRune)) {
    _err('invalid_json', field);
  }
  final len = value.runes.length;
  if (len == 0 || len > 2048) _err('invalid_json', field);
  if (value.isNotEmpty &&
      (_isAsciiWs(value.codeUnitAt(0)) ||
          _isAsciiWs(value.codeUnitAt(value.length - 1)))) {
    _err('invalid_json', field);
  }
  return value;
}

String _checkOriginalString(Object? value, String field, int maxChars) {
  if (value is! String) _err('invalid_json', field);
  if (value.runes.any(_isForbiddenControlRune)) {
    _err('invalid_json', field);
  }
  final len = value.runes.length;
  if (len == 0 || len > maxChars) _err('invalid_json', field);
  return value;
}

int _requireI64(Object? value, String field) {
  final n = strictJsonAsI64(value);
  if (n == null) _err('invalid_json', field);
  return n;
}

int _requireNonnegI64(Object? value, String field) {
  final n = _requireI64(value, field);
  if (n < 0) _err('invalid_json', field);
  return n;
}

List<int> _parseUniqueI64Array(
  Object? value,
  String field,
  int minLen,
  int maxLen, {
  required bool nonNegative,
}) {
  if (value is! List) _err('invalid_json', field);
  if (value.length < minLen || value.length > maxLen) {
    _err('invalid_json', field);
  }
  final out = <int>[];
  for (final item in value) {
    final n = nonNegative
        ? _requireNonnegI64(item, field)
        : _requireI64(item, field);
    if (out.contains(n)) _err('invalid_json', field);
    out.add(n);
  }
  return out;
}

List<String> _parseUniqueTrimmedStrings(
  Object? value,
  String field,
  int minLen,
  int maxLen,
  int maxChars,
) {
  if (value is! List) _err('invalid_json', field);
  if (value.length < minLen || value.length > maxLen) {
    _err('invalid_json', field);
  }
  final out = <String>[];
  for (final item in value) {
    final cleaned = _checkTrimmedString(item, field, maxChars);
    if (out.contains(cleaned)) _err('invalid_json', field);
    out.add(cleaned);
  }
  return out;
}

bool _validPackId(String id) {
  if (id.isEmpty || id.length > 64) return false;
  final units = id.codeUnits;
  if (!_isAsciiAlnum(units.first)) return false;
  return units.every(
    (int c) => _isAsciiAlnum(c) || c == 0x2e || c == 0x5f || c == 0x2d,
  );
}

bool _validRuleId(String id) {
  if (id.isEmpty || id.length > 128) return false;
  final units = id.codeUnits;
  if (!_isAsciiAlnum(units.first)) return false;
  return units.every(
    (int c) => _isAsciiAlnum(c) || c == 0x2e || c == 0x5f || c == 0x2d,
  );
}

bool _isAsciiAlnum(int c) =>
    (c >= 0x30 && c <= 0x39) ||
    (c >= 0x41 && c <= 0x5a) ||
    (c >= 0x61 && c <= 0x7a);

bool _isAsciiPkgChar(int c) =>
    _isAsciiAlnum(c) || c == 0x5f || c == 0x2e || c == 0x2d;

bool _validPkgSpec(String spec) {
  if (spec.isEmpty || spec.length > 128) return false;
  if (spec.startsWith('.') || spec.contains('..')) return false;
  return spec.codeUnits.every(_isAsciiPkgChar);
}

bool _validSceneId(String id) {
  if (id.isEmpty || id.length > 128) return false;
  return id.codeUnits.every(
    (int c) =>
        _isAsciiAlnum(c) || c == 0x5f || c == 0x2e || c == 0x3a || c == 0x2d,
  );
}

// ===== v2 最小封套校验 =====

/// v2 封套校验：只覆盖顶层固定字段顺序与 apps/scenes/rules 形状/计数，语义静态校验
/// （原语字段、`CANONICAL_APPS`、`sourcePolicy`、`defs` DAG 等）由 Rust `compile_pack` 负责。
ParsedPack _validateV2Envelope(Map<String, dynamic> root, List<int> bytes) {
  _checkNoControls(root, '');
  _checkUnknownKeys(root, _v2TopKeys, '');

  if (!root.containsKey('schema')) _err('invalid_json', 'schema');
  final schema = root['schema'];
  if (!strictJsonIsMathInteger(schema)) _err('invalid_json', 'schema');
  if (schema is! int) _err('invalid_json', 'schema');
  if (schema != 2) _err('unsupported_schema', 'schema');

  if (!root.containsKey('id')) _err('invalid_json', 'id');
  final idValue = root['id'];
  if (idValue is! String) _err('invalid_json', 'id');
  if (!_validPackId(idValue)) _err('invalid_json', 'id');

  if (!root.containsKey('name')) _err('invalid_json', 'name');
  final name = _checkTrimmedString(root['name'], 'name', 200);

  if (!root.containsKey('version')) _err('invalid_json', 'version');
  final versionValue = _requireI64(root['version'], 'version');
  if (versionValue < 0 || versionValue > 4294967295) {
    _err('invalid_json', 'version');
  }

  if (!root.containsKey('minEngine')) {
    _err('min_engine_required', 'minEngine');
  }
  final minEngineValue = _requireI64(root['minEngine'], 'minEngine');
  if (minEngineValue < 0) _err('invalid_json', 'minEngine');
  if (minEngineValue < kEngineV2) _err('min_engine_required', 'minEngine');
  if (minEngineValue > kEngineV2) _err('min_engine_too_new', 'minEngine');

  if (root.containsKey('defs') && root['defs'] is! Map) {
    _err('invalid_json', 'defs');
  }

  if (!root.containsKey('apps')) _err('invalid_json', 'apps');
  final rawApps = root['apps'];
  if (rawApps is! List) _err('invalid_json', 'apps');
  if (rawApps.isEmpty) _err('invalid_json', 'apps');

  var totalRules = 0;
  for (var appIndex = 0; appIndex < rawApps.length; appIndex++) {
    if (appIndex >= _maxAppsPerPack) {
      _err('too_many_rules', 'apps[$appIndex]');
    }
    final appBase = 'apps[$appIndex]';
    final app = _requireObject(rawApps[appIndex], appBase, 'invalid_json');

    final pkgField = '$appBase.packageNames';
    if (!app.containsKey('packageNames')) _err('invalid_json', pkgField);
    final pkgValues = app['packageNames'];
    if (pkgValues is! List) _err('invalid_json', pkgField);
    if (pkgValues.isEmpty || pkgValues.length > 20) {
      _err('invalid_json', pkgField);
    }
    for (final pkg in pkgValues) {
      if (pkg is! String) _err('invalid_json', pkgField);
    }

    final scenesField = '$appBase.scenes';
    if (!app.containsKey('scenes')) _err('invalid_scene', scenesField);
    final sceneValues = app['scenes'];
    if (sceneValues is! List) _err('invalid_scene', scenesField);
    if (sceneValues.isEmpty || sceneValues.length > 100) {
      _err('invalid_scene', scenesField);
    }
    for (var sceneIndex = 0; sceneIndex < sceneValues.length; sceneIndex++) {
      final sceneBase = '$scenesField[$sceneIndex]';
      final scene = _requireObject(
        sceneValues[sceneIndex],
        sceneBase,
        'invalid_scene',
      );
      if (scene['id'] is! String) _err('invalid_scene', '$sceneBase.id');
    }

    final rulesField = '$appBase.rules';
    if (!app.containsKey('rules')) _err('invalid_json', rulesField);
    final rulesValues = app['rules'];
    if (rulesValues is! List) _err('invalid_json', rulesField);
    if (rulesValues.isEmpty) _err('invalid_json', rulesField);
    for (var ruleIndex = 0; ruleIndex < rulesValues.length; ruleIndex++) {
      totalRules++;
      final ruleBase = '$rulesField[$ruleIndex]';
      if (totalRules > _maxRulesPerPack) {
        _err('too_many_rules', ruleBase);
      }
      final rule = _requireObject(
        rulesValues[ruleIndex],
        ruleBase,
        'invalid_json',
      );
      if (rule['id'] is! String) _err('invalid_json', '$ruleBase.id');
      if (rule['mode'] is! String) _err('invalid_json', '$ruleBase.mode');
      if (rule['scene'] is! String) _err('invalid_json', '$ruleBase.scene');
      if (rule['when'] is! Map) _err('invalid_json', '$ruleBase.when');
      if (rule['emit'] is! Map) _err('invalid_json', '$ruleBase.emit');
    }

    if (app.containsKey('name') && app['name'] is! String) {
      _err('invalid_json', '$appBase.name');
    }
  }

  String? updateUrl;
  if (root.containsKey('updateUrl')) {
    updateUrl = _checkUrlString(root['updateUrl'], 'updateUrl');
  }
  String? checkUpdateUrl;
  if (root.containsKey('checkUpdateUrl')) {
    checkUpdateUrl = _checkUrlString(root['checkUpdateUrl'], 'checkUpdateUrl');
  }
  String? author;
  if (root.containsKey('author')) {
    author = _checkTrimmedString(root['author'], 'author', 100);
  }
  String? supportUri;
  if (root.containsKey('supportUri')) {
    supportUri = _checkUrlString(root['supportUri'], 'supportUri');
  }

  return ParsedPack(
    id: idValue,
    name: name,
    version: versionValue,
    minEngine: minEngineValue,
    appCount: rawApps.length,
    ruleCount: totalRules,
    updateUrl: updateUrl,
    checkUpdateUrl: checkUpdateUrl,
    author: author,
    supportUri: supportUri,
    raw: root,
    rawBytes: List<int>.unmodifiable(bytes),
  );
}

// ===== v1 结构校验 =====

ParsedPack _validateV1(Map<String, dynamic> root, List<int> bytes) {
  _checkNoControls(root, '');
  _checkUnknownKeys(root, _topKeys, '');

  if (!root.containsKey('schema')) _err('invalid_json', 'schema');
  final schema = root['schema'];
  if (!strictJsonIsMathInteger(schema)) _err('invalid_json', 'schema');
  if (schema is! int) _err('invalid_json', 'schema');
  if (schema != 1) _err('unsupported_schema', 'schema');

  if (!root.containsKey('id')) _err('invalid_json', 'id');
  final idValue = root['id'];
  if (idValue is! String) _err('invalid_json', 'id');
  if (!_validPackId(idValue)) _err('invalid_json', 'id');

  if (!root.containsKey('name')) _err('invalid_json', 'name');
  final name = _checkTrimmedString(root['name'], 'name', 200);

  if (!root.containsKey('version')) _err('invalid_json', 'version');
  final versionValue = _requireI64(root['version'], 'version');
  if (versionValue < 0 || versionValue > 4294967295) {
    _err('invalid_json', 'version');
  }

  if (!root.containsKey('minEngine')) _err('invalid_json', 'minEngine');
  final minEngineValue = _requireI64(root['minEngine'], 'minEngine');
  if (minEngineValue < 0) _err('invalid_json', 'minEngine');
  if (minEngineValue > kEngineV1) _err('min_engine_too_new', 'minEngine');

  if (!root.containsKey('apps')) _err('invalid_json', 'apps');
  final rawApps = root['apps'];
  if (rawApps is! List) _err('invalid_json', 'apps');
  if (rawApps.isEmpty) _err('invalid_json', 'apps');

  final declaredSceneIds = <String>{};
  final ruleIds = <String>{};
  var totalRules = 0;
  for (var appIndex = 0; appIndex < rawApps.length; appIndex++) {
    if (appIndex >= _maxAppsPerPack) {
      _err('too_many_rules', 'apps[$appIndex]');
    }
    final appBase = 'apps[$appIndex]';
    final app = _requireObject(rawApps[appIndex], appBase, 'invalid_json');
    _checkUnknownKeys(app, _appKeys, appBase);

    final pkgField = '$appBase.packageNames';
    if (!app.containsKey('packageNames')) _err('invalid_json', pkgField);
    final pkgValues = app['packageNames'];
    if (pkgValues is! List) _err('invalid_json', pkgField);
    if (pkgValues.isEmpty || pkgValues.length > 20) {
      _err('invalid_json', pkgField);
    }
    final packageNames = <String>[];
    for (final p in pkgValues) {
      if (p is! String) _err('invalid_json', pkgField);
      if (!_validPkgSpec(p)) _err('invalid_json', pkgField);
      if (packageNames.contains(p)) _err('invalid_json', pkgField);
      packageNames.add(p);
    }

    final scenesField = '$appBase.scenes';
    if (!app.containsKey('scenes')) _err('invalid_scene', scenesField);
    final sceneValues = app['scenes'];
    if (sceneValues is! List) _err('invalid_scene', scenesField);
    if (sceneValues.isEmpty || sceneValues.length > 100) {
      _err('invalid_scene', scenesField);
    }
    final appSceneIds = <String>{};
    for (var sceneIndex = 0; sceneIndex < sceneValues.length; sceneIndex++) {
      final sceneBase = '$scenesField[$sceneIndex]';
      _parseScene(
        sceneValues[sceneIndex],
        sceneBase,
        declaredSceneIds,
        appSceneIds,
      );
    }

    final rulesField = '$appBase.rules';
    if (!app.containsKey('rules')) _err('invalid_json', rulesField);
    final rulesValues = app['rules'];
    if (rulesValues is! List) _err('invalid_json', rulesField);
    if (rulesValues.isEmpty) _err('invalid_json', rulesField);
    for (var ruleIndex = 0; ruleIndex < rulesValues.length; ruleIndex++) {
      totalRules++;
      final ruleBase = '$rulesField[$ruleIndex]';
      if (totalRules > _maxRulesPerPack) {
        _err('too_many_rules', ruleBase);
      }
      _parseRule(rulesValues[ruleIndex], ruleBase, appSceneIds, ruleIds);
    }
    _optionalTrimmed(app, 'name', '$appBase.name', 200);
  }

  String? updateUrl;
  if (root.containsKey('updateUrl')) {
    updateUrl = _checkUrlString(root['updateUrl'], 'updateUrl');
  }
  String? checkUpdateUrl;
  if (root.containsKey('checkUpdateUrl')) {
    checkUpdateUrl = _checkUrlString(root['checkUpdateUrl'], 'checkUpdateUrl');
  }
  String? author;
  if (root.containsKey('author')) {
    author = _checkTrimmedString(root['author'], 'author', 100);
  }
  String? supportUri;
  if (root.containsKey('supportUri')) {
    supportUri = _checkUrlString(root['supportUri'], 'supportUri');
  }

  return ParsedPack(
    id: idValue,
    name: name,
    version: versionValue,
    minEngine: minEngineValue,
    appCount: rawApps.length,
    ruleCount: totalRules,
    updateUrl: updateUrl,
    checkUpdateUrl: checkUpdateUrl,
    author: author,
    supportUri: supportUri,
    raw: root,
    rawBytes: List<int>.unmodifiable(bytes),
  );
}

void _parseScene(
  Object? value,
  String base,
  Set<String> declaredSceneIds,
  Set<String> appSceneIds,
) {
  final scene = _requireObject(value, base, 'invalid_scene');
  _checkUnknownKeys(scene, _sceneKeys, base);

  final idField = '$base.id';
  final id = scene['id'];
  if (id is! String) _err('invalid_scene', idField);
  if (!_validSceneId(id)) _err('invalid_scene', idField);
  if (!declaredSceneIds.add(id)) _err('invalid_scene', idField);
  appSceneIds.add(id);

  _optionalTrimmed(scene, 'name', '$base.name', 100);
  _optionalTrimmed(scene, 'nameEn', '$base.nameEn', 100);
  if (scene.containsKey('aliases')) {
    final aliasesField = '$base.aliases';
    final aliases = scene['aliases'];
    if (aliases is! List) _err('invalid_scene', aliasesField);
    if (aliases.length > 10) _err('invalid_scene', aliasesField);
    final seen = <String>[];
    for (final item in aliases) {
      if (item is! String) _err('invalid_scene', aliasesField);
      if (item.runes.any(_isForbiddenControlRune)) {
        _err('invalid_json', aliasesField);
      }
      final trimmed = _asciiTrim(item);
      final len = trimmed.runes.length;
      if (len == 0 || len > 50) _err('invalid_scene', aliasesField);
      if (seen.contains(trimmed)) _err('invalid_scene', aliasesField);
      seen.add(trimmed);
    }
  }
}

void _parseRule(
  Object? value,
  String base,
  Set<String> appSceneIds,
  Set<String> ruleIds,
) {
  final rule = _requireObject(value, base, 'invalid_json');
  _checkUnknownKeys(rule, _ruleKeys, base);

  final idField = '$base.id';
  final id = rule['id'];
  if (id is! String) _err('invalid_json', idField);
  if (!_validRuleId(id)) _err('invalid_json', idField);
  if (!ruleIds.add(id)) _err('invalid_json', idField);

  _optionalTrimmed(rule, 'name', '$base.name', 200);

  final modeField = '$base.mode';
  final mode = rule['mode'];
  if (mode is! String) _err('invalid_json', modeField);
  if (mode != 'a11y' && mode != 'notice' && mode != 'ocr') {
    _err('invalid_json', modeField);
  }

  final sceneField = '$base.scene';
  final scene = rule['scene'];
  if (scene is! String) _err('invalid_scene', sceneField);
  if (!_validSceneId(scene)) _err('invalid_scene', sceneField);
  if (!appSceneIds.contains(scene)) _err('invalid_scene', sceneField);

  if (rule.containsKey('version')) {
    _validateVersionConstraint(rule['version'], '$base.version');
  }

  final whenField = '$base.when';
  if (!rule.containsKey('when')) _err('invalid_json', whenField);
  _validateWhen(rule['when'], whenField);

  Set<String> declaredExtract = <String>{};
  if (rule.containsKey('extract')) {
    declaredExtract = _validateExtract(rule['extract'], '$base.extract');
  }

  final emitField = '$base.emit';
  if (!rule.containsKey('emit')) _err('invalid_json', emitField);
  _validateEmit(rule['emit'], emitField, declaredExtract);

  if (rule.containsKey('examples')) {
    _validateExamples(rule['examples'], '$base.examples');
  }
}

void _validateVersionConstraint(Object? value, String base) {
  final map = _requireObject(value, base, 'invalid_json');
  _checkUnknownKeys(map, _versionKeys, base);
  if (map.isEmpty) _err('invalid_json', base);

  if (map.containsKey('names')) {
    _validateNames(map['names'], '$base.names');
  }
  if (map.containsKey('codes')) {
    _validateCodes(map['codes'], '$base.codes');
  }
  if (map.containsKey('excludeCodes')) {
    _parseUniqueI64Array(
      map['excludeCodes'],
      '$base.excludeCodes',
      1,
      50,
      nonNegative: true,
    );
  }
  if (!map.containsKey('names') &&
      !map.containsKey('codes') &&
      !map.containsKey('excludeCodes')) {
    _err('invalid_json', base);
  }
}

void _validateNames(Object? value, String base) {
  final map = _requireObject(value, base, 'invalid_json');
  _checkUnknownKeys(map, _namesKeys, base);
  if (map.isEmpty) _err('invalid_json', base);
  if (map.containsKey('prefix')) {
    _checkTrimmedString(map['prefix'], '$base.prefix', 64);
  }
  if (map.containsKey('any')) {
    _parseUniqueTrimmedStrings(map['any'], '$base.any', 1, 50, 64);
  }
  if (!map.containsKey('prefix') && !map.containsKey('any')) {
    _err('invalid_json', base);
  }
}

void _validateCodes(Object? value, String base) {
  final map = _requireObject(value, base, 'invalid_json');
  _checkUnknownKeys(map, _codesKeys, base);
  if (map.isEmpty) _err('invalid_json', base);
  int? min;
  int? max;
  if (map.containsKey('min')) {
    min = _requireNonnegI64(map['min'], '$base.min');
  }
  if (map.containsKey('max')) {
    max = _requireNonnegI64(map['max'], '$base.max');
  }
  if (map.containsKey('any')) {
    _parseUniqueI64Array(map['any'], '$base.any', 1, 50, nonNegative: true);
  }
  if (min == null && max == null && !map.containsKey('any')) {
    _err('invalid_json', base);
  }
  if (min != null && max != null && min > max) {
    _err('invalid_json', '$base.max');
  }
}

void _validateWhen(Object? value, String base) {
  final map = _requireObject(value, base, 'invalid_json');
  _checkUnknownKeys(map, _whenKeys, base);
  if (map.containsKey('activityIds')) {
    _validateActivityIds(map['activityIds'], '$base.activityIds');
  }
  if (map.containsKey('excludeActivityIds')) {
    _validateActivityIds(map['excludeActivityIds'], '$base.excludeActivityIds');
  }
  for (final key in <String>['all', 'any', 'none']) {
    if (map.containsKey(key)) {
      _validateConditions(map[key], '$base.$key');
    }
  }
  if (map.containsKey('pageKind')) {
    final v = map['pageKind'];
    if (v is! String || !_pageKinds.contains(v)) {
      _err('invalid_json', '$base.pageKind');
    }
  }
}

void _validateActivityIds(Object? value, String field) {
  if (value is! List) _err('invalid_json', field);
  if (value.isEmpty || value.length > 50) _err('invalid_json', field);
  final seen = <String>[];
  for (final item in value) {
    final id = _checkOriginalString(item, field, 256);
    if (seen.contains(id)) _err('invalid_json', field);
    seen.add(id);
  }
}

void _validateConditions(Object? value, String base) {
  if (value is! List) _err('invalid_json', base);
  if (value.isEmpty || value.length > 50) _err('invalid_json', base);
  for (var i = 0; i < value.length; i++) {
    _validateCondition(value[i], '$base[$i]');
  }
}

void _validateCondition(Object? value, String base) {
  final map = _requireObject(value, base, 'invalid_json');
  for (final key in map.keys) {
    if (key != 'text' && key != 'pair') {
      _err('unsupported_rule_feature', _joinPath(base, key));
    }
  }
  if (map.isEmpty) _err('invalid_json', base);
  if (map.length > 1) _err('invalid_json', base);
  if (map.containsKey('text')) {
    _checkOriginalString(map['text'], '$base.text', _maxStringChars);
    return;
  }
  if (map.containsKey('pair')) {
    final pairField = '$base.pair';
    final pair = _requireObject(map['pair'], pairField, 'invalid_json');
    _checkUnknownKeys(pair, _pairKeys, pairField);
    final labelField = '$pairField.label';
    if (!pair.containsKey('label')) _err('invalid_json', labelField);
    _checkTrimmedString(pair['label'], labelField, 200);
    if (pair.containsKey('value')) {
      final v = pair['value'];
      final valueField = '$pairField.value';
      if (v is! String) _err('invalid_json', valueField);
      if (v != 'nextLine' && v != 'sameLine' && v != 'nextText') {
        _err('invalid_json', valueField);
      }
    }
    return;
  }
  _err('invalid_json', base);
}

Set<String> _validateExtract(Object? value, String base) {
  final map = _requireObject(value, base, 'invalid_json');
  _checkUnknownKeys(map, _extractFields, base);
  final declared = <String>{};
  for (final key in _extractFieldOrder) {
    if (map.containsKey(key)) {
      _validateExtractField(map[key], '$base.$key');
      declared.add(key);
    }
  }
  return declared;
}

void _validateExtractField(Object? value, String base) {
  final map = _requireObject(value, base, 'invalid_json');
  _checkUnknownKeys(map, _extractFieldProps, base);

  final fromField = '$base.from';
  if (!map.containsKey('from')) _err('invalid_json', fromField);
  final from = map['from'];
  if (from is! String) _err('invalid_json', fromField);
  const allowedFrom = <String>{
    'label',
    'lineAfter.label',
    'notice.title',
    'notice.text',
    'now',
  };
  if (!allowedFrom.contains(from)) _err('invalid_json', fromField);

  final typeField = '$base.type';
  var valueType = 'string';
  if (map.containsKey('type')) {
    final t = map['type'];
    if (t is! String) _err('invalid_json', typeField);
    if (t != 'string' && t != 'decimal' && t != 'int' && t != 'epochMs') {
      _err('invalid_json', typeField);
    }
    valueType = t;
  }

  final isLabelSource = from == 'label' || from == 'lineAfter.label';
  final labelField = '$base.label';
  if (isLabelSource) {
    if (!map.containsKey('label')) _err('invalid_json', labelField);
    _checkTrimmedString(map['label'], labelField, 200);
  } else if (map.containsKey('label')) {
    _err('invalid_json', labelField);
  }

  final takeField = '$base.take';
  if (isLabelSource) {
    if (map.containsKey('take')) {
      final take = map['take'];
      if (take is! String) _err('invalid_json', takeField);
      if (take != 'nextLine' && take != 'sameLine' && take != 'nextText') {
        _err('invalid_json', takeField);
      }
    }
  } else if (map.containsKey('take')) {
    _err('invalid_json', takeField);
  }

  if (from == 'now' && valueType != 'string') {
    _err('invalid_json', typeField);
  }

  if (map.containsKey('optional')) {
    if (map['optional'] is! bool) _err('invalid_json', '$base.optional');
  }
}

void _validateEmit(Object? value, String base, Set<String> declaredExtract) {
  final map = _requireObject(value, base, 'invalid_json');
  _checkUnknownKeys(map, _emitKeys, base);

  final typeField = '$base.type';
  if (!map.containsKey('type')) _err('invalid_json', typeField);
  final type = map['type'];
  if (type is! String) _err('invalid_json', typeField);
  if (type != 'expense' && type != 'income' && type != 'transfer') {
    _err('invalid_json', typeField);
  }

  final amountField = '$base.amount';
  if (!map.containsKey('amount')) _err('invalid_json', amountField);
  _validateTemplateString(map['amount'], amountField, declaredExtract);

  for (final key in _emitOptionalKeys) {
    if (map.containsKey(key)) {
      _validateTemplateString(map[key], '$base.$key', declaredExtract);
    }
  }
}

void _validateTemplateString(
  Object? value,
  String field,
  Set<String> declaredExtract,
) {
  final template = _checkOriginalString(value, field, _maxStringChars);
  var i = 0;
  while (i < template.length) {
    final c = template.codeUnitAt(i);
    if (c == 0x7b) {
      final close = template.indexOf('}', i + 1);
      if (close < 0) _err('invalid_json', field);
      final content = template.substring(i + 1, close);
      if (content.isEmpty || content.contains('{')) {
        _err('invalid_json', field);
      }
      var name = content;
      var optional = false;
      if (content.endsWith('?')) {
        name = content.substring(0, content.length - 1);
        optional = true;
      }
      if (name == 'now') {
        if (optional) _err('invalid_json', field);
      } else if (!declaredExtract.contains(name)) {
        _err('invalid_json', field);
      }
      i = close + 1;
    } else if (c == 0x7d) {
      _err('invalid_json', field);
    } else {
      i++;
    }
  }
}

void _validateExamples(Object? value, String base) {
  if (value is! List) _err('invalid_json', base);
  if (value.length > 5) _err('invalid_json', base);
  for (var i = 0; i < value.length; i++) {
    final itemBase = '$base[$i]';
    final item = _requireObject(value[i], itemBase, 'invalid_json');
    _checkUnknownKeys(item, _exampleKeys, itemBase);
    if (item.containsKey('name')) {
      _checkTrimmedString(item['name'], '$itemBase.name', 100);
    }
    final textsField = '$itemBase.texts';
    if (!item.containsKey('texts')) _err('invalid_json', textsField);
    final texts = item['texts'];
    if (texts is! List) _err('invalid_json', textsField);
    if (texts.isEmpty || texts.length > 50) _err('invalid_json', textsField);
    for (var j = 0; j < texts.length; j++) {
      _checkOriginalString(texts[j], '$textsField[$j]', _maxStringChars);
    }
  }
}
