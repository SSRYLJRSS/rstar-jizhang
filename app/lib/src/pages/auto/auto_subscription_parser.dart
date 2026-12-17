// 订阅 v1 规则包导入校验（ADR-0082 §5.1）：魔数、严格 UTF-8、字符串感知
// GKD/JSON5 探针、严格 JSON 解码、v1 结构与未实现特性拒绝。
//
// Rust 侧加载时仍会再次校验（不信任磁盘文件）；这里的校验用于导入即时反馈
// 与确认 sheet 摘要，错误码与 Rust 稳定错误码保持一致。
library;

import 'dart:convert';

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

const int _maxRulesPerPack = 200;
const int _maxAppsPerPack = 50;

/// 内置既有 scene_id 集合（与 `catalog::SCENES` 对齐，订阅规则可引用）。
const Set<String> kBuiltinSceneIds = <String>{
  'wechat.pay_success',
  'wechat.receive',
  'wechat.red_packet_receive',
  'wechat.red_packet_send',
  'wechat.transfer',
  'wechat.bill_detail',
  'wechat.merchant_transfer',
  'alipay.pay_success',
  'alipay.transfer',
  'alipay.bill_detail',
  'alipay.receive',
  'alipay.ocr_detail',
  'jd.pay_success',
  'jd.bill_detail',
  'jd.receive',
  'meituan.bill_detail',
  'meituan.receive',
  'taobao.pay_success',
  'douyin.pay_success',
  'douyin.bill_detail',
  'douyin.receive',
  'pdd.bill_detail',
  'dcep.pay_success',
  'dcep.bill_detail',
  'unionpay.pay_success',
  'unionpay.bill_detail',
  'mybank.pay_success',
  'mybank.transfer',
  'mybank.bill_detail',
};

/// 订阅校验/解析异常（稳定错误码）。
class AutoSubException implements Exception {
  /// 创建异常。
  const AutoSubException(this.code);

  /// 稳定错误码（与 Rust 错误码一致，如 `invalid_json` / `gkd_unsupported`）。
  final String code;

  @override
  String toString() => code;
}

/// 校验通过的 v1 规则包摘要（供确认 sheet 与更新流程使用）。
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

  /// 包内名称。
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

  /// 可选作者文本。
  final String? author;

  /// 可选支持链接原始值。
  final String? supportUri;

  /// 原始顶层对象（严格 JSON 解码结果，仅本地流程使用）。
  final Map<String, dynamic> raw;

  /// 校验通过的原始包字节（写入 wrapper 用）。
  final List<int> rawBytes;
}

/// 解析并校验订阅包字节；失败抛 [AutoSubException]。
ParsedPack parseSubscriptionPack(List<int> bytes) {
  if (bytes.length > kMaxPackBytes) {
    throw const AutoSubException('file_too_large');
  }
  if (_hasZipMagic(bytes)) {
    throw const AutoSubException('zip_unsupported');
  }
  String text;
  try {
    text = utf8.decode(bytes, allowMalformed: false);
  } on FormatException {
    throw const AutoSubException('invalid_utf8');
  }
  if (text.startsWith('﻿')) text = text.substring(1);
  final probe = _Probe.scan(text);
  if (probe.gkdStructure && !probe.topLevelSchema) {
    throw const AutoSubException('gkd_unsupported');
  }
  if (probe.json5Feature) {
    throw const AutoSubException('json5_unsupported');
  }
  if (probe.duplicateKey) {
    throw const AutoSubException('invalid_json');
  }
  dynamic decoded;
  try {
    decoded = jsonDecode(text);
  } on FormatException {
    throw const AutoSubException('invalid_json');
  }
  if (decoded is! Map) {
    throw const AutoSubException('invalid_json');
  }
  final root = Map<String, dynamic>.from(decoded);
  return _validateV1(root, bytes);
}

bool _hasZipMagic(List<int> bytes) {
  if (bytes.length >= 2 && bytes[0] == 0x1f && bytes[1] == 0x8b) return true;
  if (bytes.length >= 4 &&
      bytes[0] == 0x50 &&
      bytes[1] == 0x4b &&
      bytes[2] == 0x03 &&
      bytes[3] == 0x04) {
    return true;
  }
  return false;
}

class _Probe {
  bool json5Feature = false;
  bool globalGroups = false;
  bool groups = false;
  bool matches = false;
  bool action = false;
  bool topLevelSchema = false;
  bool duplicateKey = false;

  bool get gkdStructure => globalGroups || (groups && (matches || action));

  static bool _isWs(int c) =>
      c == 0x20 ||
      c == 0x09 ||
      c == 0x0a ||
      c == 0x0d ||
      c == 0x0b ||
      c == 0x0c;

  static int _skipLineComment(String text, int i) {
    while (i < text.length && text.codeUnitAt(i) != 0x0a) {
      i++;
    }
    return i;
  }

  static int _skipBlockComment(String text, int i) {
    // 调用方保证 i 指向 '/*'。
    var j = i + 2;
    while (j + 1 < text.length) {
      if (text.codeUnitAt(j) == 0x2a && text.codeUnitAt(j + 1) == 0x2f) {
        return j + 2;
      }
      j++;
    }
    return text.length;
  }

  static int _skipWsAndComments(String text, int i, _Probe probe) {
    while (i < text.length) {
      final c = text.codeUnitAt(i);
      if (_isWs(c)) {
        i++;
        continue;
      }
      if (c == 0x2f && i + 1 < text.length) {
        final n = text.codeUnitAt(i + 1);
        if (n == 0x2f) {
          probe.json5Feature = true;
          i = _skipLineComment(text, i + 2);
          continue;
        }
        if (n == 0x2a) {
          probe.json5Feature = true;
          i = _skipBlockComment(text, i);
          continue;
        }
      }
      break;
    }
    return i;
  }

  static _Probe scan(String text) {
    final probe = _Probe();
    final stack = <_Container>[];
    var expect = _Expect.value;
    var commaPending = false;
    var i = 0;
    final len = text.length;

    void recordKey(String key) {
      if (stack.isEmpty) return;
      final top = stack.last;
      if (!top.keys.add(key)) probe.duplicateKey = true;
      if (stack.length == 1 && key == 'schema') probe.topLevelSchema = true;
      if (key == 'globalGroups') probe.globalGroups = true;
      if (key == 'groups') probe.groups = true;
      if (key == 'matches') probe.matches = true;
      if (key == 'action') probe.action = true;
    }

    while (i < len) {
      final c = text.codeUnitAt(i);
      if (_isWs(c)) {
        i++;
        continue;
      }
      if (c == 0x2f && i + 1 < len) {
        final n = text.codeUnitAt(i + 1);
        if (n == 0x2f) {
          probe.json5Feature = true;
          i = _skipLineComment(text, i + 2);
          continue;
        }
        if (n == 0x2a) {
          probe.json5Feature = true;
          i = _skipBlockComment(text, i);
          continue;
        }
      }

      // 字符串（双引号或单引号）。
      if (c == 0x22 || c == 0x27) {
        final quote = c;
        if (quote == 0x27) probe.json5Feature = true;
        final buf = StringBuffer();
        var closed = false;
        i++;
        while (i < len) {
          final ch = text.codeUnitAt(i);
          if (ch == 0x5c) {
            if (i + 1 < len) {
              buf.writeCharCode(text.codeUnitAt(i + 1));
              i += 2;
            } else {
              i++;
            }
            continue;
          }
          if (ch == quote) {
            closed = true;
            i++;
            break;
          }
          if (ch == 0x0a || ch == 0x0d) {
            // 换行未闭合：停止字符串状态，交给严格解码判 invalid_json。
            break;
          }
          buf.writeCharCode(ch);
          i++;
        }
        if (!closed) continue;
        final content = buf.toString();
        final inObjectKey =
            expect == _Expect.key && stack.isNotEmpty && stack.last.isObject;
        if (inObjectKey) {
          commaPending = false;
          recordKey(content);
          expect = _Expect.colon;
        } else {
          commaPending = false;
          expect = stack.isEmpty ? _Expect.value : _Expect.comma;
        }
        continue;
      }

      if (c == 0x7b) {
        // '{'
        stack.add(_Container(isObject: true));
        expect = _Expect.key;
        commaPending = false;
        i++;
        continue;
      }
      if (c == 0x5b) {
        // '['
        stack.add(_Container(isObject: false));
        expect = _Expect.value;
        commaPending = false;
        i++;
        continue;
      }
      if (c == 0x7d || c == 0x5d) {
        // '}' / ']'
        if (commaPending) probe.json5Feature = true;
        if (stack.isNotEmpty) stack.removeLast();
        commaPending = false;
        expect = stack.isEmpty ? _Expect.value : _Expect.comma;
        i++;
        continue;
      }
      if (c == 0x2c) {
        // ','
        commaPending = true;
        expect = stack.isNotEmpty && stack.last.isObject
            ? _Expect.key
            : _Expect.value;
        i++;
        continue;
      }
      if (c == 0x3a) {
        // ':'
        expect = _Expect.value;
        commaPending = false;
        i++;
        continue;
      }

      // 未加引号的标识符：对象 key（JSON5）或字面量值。
      if (_isIdentStart(c)) {
        final start = i;
        i++;
        while (i < len && _isIdentPart(text.codeUnitAt(i))) {
          i++;
        }
        final word = text.substring(start, i);
        var j = _skipWsAndComments(text, i, probe);
        final followedByColon = j < len && text.codeUnitAt(j) == 0x3a;
        final inObjectKey =
            expect == _Expect.key && stack.isNotEmpty && stack.last.isObject;
        if (inObjectKey && followedByColon) {
          probe.json5Feature = true;
          commaPending = false;
          recordKey(word);
          expect = _Expect.colon;
        } else {
          commaPending = false;
          expect = stack.isEmpty ? _Expect.value : _Expect.comma;
        }
        continue;
      }

      // 数字/其它字面量 token：消费到分隔符。
      final start = i;
      i++;
      while (i < len) {
        final ch = text.codeUnitAt(i);
        if (_isWs(ch) ||
            ch == 0x2c ||
            ch == 0x7d ||
            ch == 0x5d ||
            ch == 0x2f ||
            ch == 0x3a ||
            ch == 0x7b ||
            ch == 0x5b ||
            ch == 0x22 ||
            ch == 0x27) {
          break;
        }
        i++;
      }
      if (i == start) {
        i++;
        continue;
      }
      commaPending = false;
      expect = stack.isEmpty ? _Expect.value : _Expect.comma;
    }
    return probe;
  }

  static bool _isIdentStart(int c) =>
      (c >= 0x41 && c <= 0x5a) ||
      (c >= 0x61 && c <= 0x7a) ||
      c == 0x5f ||
      c == 0x24;

  static bool _isIdentPart(int c) =>
      _isIdentStart(c) || (c >= 0x30 && c <= 0x39);
}

enum _Expect { value, key, colon, comma }

class _Container {
  _Container({required this.isObject});
  final bool isObject;
  final Set<String> keys = <String>{};
}

// ===== v1 结构校验（对齐 Rust v1rules::compile_pack 的稳定错误码） =====

final RegExp _packIdPattern = RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$');
final RegExp _pkgSpecPattern = RegExp(r'^[A-Za-z0-9_.-]+$');
final RegExp _sceneIdPattern = RegExp(r'^[A-Za-z0-9_.:-]{1,128}$');

bool _validPackId(String id) => _packIdPattern.hasMatch(id);

bool _validPkgSpec(String spec) {
  if (spec.isEmpty || spec.length > 128) return false;
  if (spec.startsWith('.') || spec.contains('..')) return false;
  return _pkgSpecPattern.hasMatch(spec);
}

bool _validSceneId(String id) => _sceneIdPattern.hasMatch(id);

Never _err(String code) => throw AutoSubException(code);

int _requireInt(dynamic value) {
  if (value is int) return value;
  _err('invalid_json');
}

String _requireString(dynamic value) {
  if (value is String) return value;
  _err('invalid_json');
}

String? _optionalCleanString(dynamic value, int maxChars) {
  if (value == null) return null;
  if (value is! String) _err('invalid_json');
  final cleaned = _cleanText(value, maxChars);
  return cleaned.isEmpty ? null : cleaned;
}

String _cleanText(String s, int maxChars) {
  final filtered = String.fromCharCodes(
    s.runes.where((int c) => !(c < 0x20 || (c >= 0x7f && c <= 0x9f))),
  ).trim();
  final runes = filtered.runes.toList();
  if (runes.length <= maxChars) return filtered;
  return String.fromCharCodes(runes.take(maxChars));
}

void _validateModesArray(dynamic value) {
  if (value is! List) _err('invalid_json');
  for (final item in value) {
    if (item is! String) _err('invalid_json');
    if (item != 'a11y' && item != 'notice' && item != 'ocr') {
      _err('invalid_json');
    }
  }
}

ParsedPack _validateV1(Map<String, dynamic> root, List<int> bytes) {
  final schema = root['schema'];
  if (schema is! int) _err('invalid_json');
  if (schema != 1) _err('unsupported_schema');
  final id = _requireString(root['id']);
  if (!_validPackId(id)) _err('invalid_json');
  final name = _requireString(root['name']);
  if (name.trim().isEmpty || name.runes.length > 200) _err('invalid_json');
  final version = _requireInt(root['version']);
  if (version < 0) _err('invalid_json');
  final minEngine = _requireInt(root['minEngine']);
  if (minEngine < 0) _err('invalid_json');
  if (minEngine > kEngineV1) _err('min_engine_too_new');

  final rawApps = root['apps'];
  if (rawApps is! List) _err('invalid_json');
  if (rawApps.isEmpty) _err('invalid_json');
  if (rawApps.length > _maxAppsPerPack) _err('too_many_rules');

  final declaredSceneIds = <String>{};
  var totalRules = 0;
  for (final rawApp in rawApps) {
    if (rawApp is! Map) _err('invalid_json');
    final app = Map<String, dynamic>.from(rawApp);
    final pkgValues = app['packageNames'];
    if (pkgValues is! List) _err('invalid_json');
    if (pkgValues.isEmpty) _err('invalid_json');
    for (final p in pkgValues) {
      if (p is! String) _err('invalid_json');
      if (!_validPkgSpec(p)) _err('invalid_json');
    }
    _optionalCleanString(app['name'], 200);
    if (app.containsKey('modes')) _validateModesArray(app['modes']);

    final appScenes = <String>{};
    if (app.containsKey('scenes')) {
      final sceneValues = app['scenes'];
      if (sceneValues is! List) _err('invalid_scene');
      for (final sceneValue in sceneValues) {
        if (sceneValue is! Map) _err('invalid_scene');
        final scene = Map<String, dynamic>.from(sceneValue);
        final sid = scene['id'];
        if (sid is! String) _err('invalid_scene');
        if (!_validSceneId(sid)) _err('invalid_scene');
        if (declaredSceneIds.contains(sid)) _err('invalid_scene');
        declaredSceneIds.add(sid);
        appScenes.add(sid);
        _optionalCleanString(scene['name'], 100);
        _optionalCleanString(scene['nameEn'], 100);
        if (scene.containsKey('aliases') && scene['aliases'] != null) {
          final aliases = scene['aliases'];
          if (aliases is! List) {
            _err('invalid_scene');
          }
          if (aliases.length > 10) _err('invalid_scene');
          for (final alias in aliases) {
            if (alias is! String) _err('invalid_scene');
          }
        }
      }
    }

    final rulesValues = app['rules'];
    if (rulesValues is! List) _err('invalid_json');
    final ruleIds = <String>{};
    for (final ruleValue in rulesValues) {
      totalRules++;
      if (totalRules > _maxRulesPerPack) _err('too_many_rules');
      if (ruleValue is! Map) _err('invalid_json');
      final rule = Map<String, dynamic>.from(ruleValue);
      final ruleId = _requireString(rule['id']);
      if (ruleId.isEmpty || ruleId.runes.length > 128) _err('invalid_json');
      if (!ruleIds.add(ruleId)) _err('invalid_json');
      _optionalCleanString(rule['name'], 200);
      final modeText = _requireString(rule['mode']);
      if (modeText != 'a11y' && modeText != 'notice' && modeText != 'ocr') {
        _err('invalid_json');
      }
      final scene = rule['scene'];
      if (scene is! String) _err('invalid_scene');
      if (!_validSceneId(scene)) _err('invalid_scene');
      if (!appScenes.contains(scene) && !kBuiltinSceneIds.contains(scene)) {
        _err('invalid_scene');
      }
      if (rule.containsKey('modes')) _validateModesArray(rule['modes']);
      if (rule.containsKey('version')) {
        _validateVersionConstraint(rule['version']);
      }
      if (!rule.containsKey('when')) _err('invalid_json');
      _validateWhen(rule['when']);
      if (rule.containsKey('extract')) _validateExtract(rule['extract']);
      if (!rule.containsKey('emit')) _err('invalid_json');
      _validateEmit(rule['emit']);
      if (rule.containsKey('examples') && rule['examples'] is! List) {
        _err('invalid_json');
      }
    }
  }

  // 可选元数据基础类型/长度校验（不因协议、跨 host 或绝对 URL 拒绝整包）。
  String? updateUrl;
  if (root.containsKey('updateUrl') && root['updateUrl'] != null) {
    updateUrl = _validateMetaUrl(root['updateUrl']);
  }
  String? checkUpdateUrl;
  if (root.containsKey('checkUpdateUrl') && root['checkUpdateUrl'] != null) {
    checkUpdateUrl = _validateMetaUrl(root['checkUpdateUrl']);
  }
  String? author;
  if (root.containsKey('author') && root['author'] != null) {
    author = _requireString(root['author']);
  }
  String? supportUri;
  if (root.containsKey('supportUri') && root['supportUri'] != null) {
    supportUri = _requireString(root['supportUri']);
  }

  return ParsedPack(
    id: id,
    name: name,
    version: version,
    minEngine: minEngine,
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

String _validateMetaUrl(dynamic raw) {
  if (raw is! String) _err('invalid_json');
  if (raw.length > 2048) _err('invalid_json');
  if (raw.runes.any((int c) => c < 0x20 || c == 0x7f)) _err('invalid_json');
  return raw;
}

void _validateVersionConstraint(dynamic value) {
  if (value == null) return;
  if (value is! Map) _err('invalid_json');
  final map = Map<String, dynamic>.from(value);
  for (final entry in map.entries) {
    final key = entry.key;
    final val = entry.value;
    if (key == 'codes') {
      if (val is! Map) _err('invalid_json');
      for (final ce in Map<String, dynamic>.from(val).entries) {
        if (ce.key == 'min' || ce.key == 'max') {
          _requireInt(ce.value);
        } else if (ce.key == 'any') {
          if (ce.value is! List) _err('invalid_json');
          for (final item in ce.value as List) {
            _requireInt(item);
          }
        } else {
          _err('unsupported_rule_feature');
        }
      }
    } else if (key == 'excludeCodes') {
      if (val is! List) _err('invalid_json');
      for (final item in val) {
        _requireInt(item);
      }
    } else if (key == 'names') {
      if (val is! Map) _err('invalid_json');
      for (final ne in Map<String, dynamic>.from(val).entries) {
        if (ne.key == 'prefix') {
          final p = ne.value is String
              ? ne.value as String
              : _err('invalid_json');
          if (p.isEmpty || p.runes.length > 64) _err('invalid_json');
        } else if (ne.key == 'any') {
          if (ne.value is! List) _err('invalid_json');
          for (final item in ne.value as List) {
            if (item is! String) _err('invalid_json');
          }
        } else {
          _err('unsupported_rule_feature');
        }
      }
    } else {
      _err('unsupported_rule_feature');
    }
  }
}

void _validateWhen(dynamic value) {
  if (value is! Map) _err('invalid_json');
  final map = Map<String, dynamic>.from(value);
  for (final key in map.keys) {
    if (key == 'all' || key == 'any' || key == 'none') {
      _validateConditions(map[key]);
    } else if (key == 'activityIds' || key == 'excludeActivityIds') {
      final v = map[key];
      if (v is! List) _err('invalid_json');
      for (final item in v) {
        if (item is! String) _err('invalid_json');
      }
    } else if (key == 'pageKind') {
      final v = map[key];
      const allowed = <String>{
        'PaySuccess',
        'ReceiveSuccess',
        'TransferSuccess',
        'BillDetail',
        'Unknown',
      };
      if (v is! String || !allowed.contains(v)) _err('invalid_json');
    } else {
      _err('unsupported_rule_feature');
    }
  }
}

void _validateConditions(dynamic value) {
  if (value is! List) _err('invalid_json');
  for (final item in value) {
    if (item is! Map) _err('invalid_json');
    final map = Map<String, dynamic>.from(item);
    final text = map['text'];
    if (text is String) {
      if (text.isEmpty) _err('invalid_json');
    } else if (text is Map) {
      _err('unsupported_rule_feature');
    } else {
      _err('invalid_json');
    }
  }
}

void _validateExtract(dynamic value) {
  if (value == null) return;
  if (value is! Map) _err('invalid_json');
  const allowedKeys = <String>{
    'amount',
    'merchant',
    'orderId',
    'time',
    'account',
    'accountTo',
    'note',
  };
  for (final entry in Map<String, dynamic>.from(value).entries) {
    if (!allowedKeys.contains(entry.key)) _err('unsupported_rule_feature');
    final field = entry.value;
    if (field is! Map) _err('invalid_json');
    final map = Map<String, dynamic>.from(field);
    var from = '';
    var type = 'string';
    String? label;
    for (final fe in map.entries) {
      final k = fe.key;
      final v = fe.value;
      if (k == 'from') {
        from = v is String ? v : _err('invalid_json');
      } else if (k == 'type') {
        type = v is String ? v : _err('invalid_json');
      } else if (k == 'label') {
        if (v != null && v is! String) _err('invalid_json');
        label = v as String?;
      } else if (k == 'take') {
        if (v != null && v is! String) _err('invalid_json');
      } else if (k == 'optional') {
        if (v is! bool) _err('invalid_json');
      } else {
        _err('unsupported_rule_feature');
      }
    }
    const allowedFrom = <String>{
      'label',
      'lineAfter.label',
      'notice.title',
      'notice.text',
      'now',
    };
    if (!allowedFrom.contains(from)) _err('unsupported_rule_feature');
    const allowedTypes = <String>{'string', 'decimal', 'int', 'epochMs'};
    if (!allowedTypes.contains(type)) _err('unsupported_rule_feature');
    if ((from == 'label' || from == 'lineAfter.label') && label == null) {
      _err('invalid_json');
    }
  }
}

void _validateEmit(dynamic value) {
  if (value is! Map) _err('invalid_json');
  const allowedKeys = <String>{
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
    'item',
    'channel',
  };
  String? kind;
  String? amount;
  for (final entry in Map<String, dynamic>.from(value).entries) {
    if (!allowedKeys.contains(entry.key)) _err('unsupported_rule_feature');
    final v = entry.value;
    if (v is! String) _err('invalid_json');
    if (entry.key == 'type') kind = v;
    if (entry.key == 'amount') amount = v;
  }
  if ((kind == null || kind.trim().isEmpty) ||
      (amount == null || amount.trim().isEmpty)) {
    _err('invalid_json');
  }
}
