// 订阅规则包导入校验（ADR-0108）：大小/魔数/严格 UTF-8/JSON5 探针/严格 JSON 由共享
// `strict_json.dart` 完成；这里只接受 schema:2 并做最小封套校验，不复制完整静态校验表。
// Rust `compile_v2_pack` 仍是语义权威，错误码、字段路径与首错顺序和 Rust 保持一致。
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

/// v2 所需引擎版本（与 Rust `v2schema::ENGINE_V2` 对齐）。
const int kEngineV2 = 2;

const int _maxRulesPerPack = 200;
const int _maxAppsPerPack = 50;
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

/// 校验通过的规则包摘要（v2 最小封套；供确认 sheet 与更新流程使用）。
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
/// 严格 JSON 解码与控制字符检查后只接受 v2 最小封套；`schema` 缺失/非整数报
/// `invalid_json`@`schema`，其它整数（0/1/3 等）报
/// `unsupported_schema`@`schema`。
ParsedPack parseSubscriptionPack(List<int> bytes) {
  final root = _decodePackRoot(bytes);
  _checkNoControls(root, '');
  final schema = _readSchemaForDispatch(root);
  if (schema != 2) _err('unsupported_schema', 'schema');
  return _validateV2Envelope(root, bytes);
}

int _readSchemaForDispatch(Map<String, dynamic> root) {
  if (!root.containsKey('schema')) _err('invalid_json', 'schema');
  final schema = root['schema'];
  if (!strictJsonIsMathInteger(schema)) _err('invalid_json', 'schema');
  if (schema is! int) _err('invalid_json', 'schema');
  return schema;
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

int _requireI64(Object? value, String field) {
  final n = strictJsonAsI64(value);
  if (n == null) _err('invalid_json', field);
  return n;
}

bool _validPackId(String id) {
  if (id.isEmpty || id.length > 64) return false;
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

// ===== v2 最小封套校验 =====

/// v2 封套校验：只覆盖顶层固定字段顺序与 apps/scenes/rules 形状/计数，语义静态校验
/// （原语字段、P1 包名护栏、`sourcePolicy`、`defs` DAG 等）由 Rust `compile_v2_pack` 负责。
ParsedPack _validateV2Envelope(Map<String, dynamic> root, List<int> bytes) {
  _checkNoControls(root, '');

  if (!root.containsKey('schema')) _err('invalid_json', 'schema');
  final schema = root['schema'];
  if (!strictJsonIsMathInteger(schema)) _err('invalid_json', 'schema');
  if (schema is! int) _err('invalid_json', 'schema');
  if (schema != 2) _err('unsupported_schema', 'schema');
  _checkUnknownKeys(root, _v2TopKeys, '');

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
