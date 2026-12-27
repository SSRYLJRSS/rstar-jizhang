// 严格 JSON 共享扫描器（ADR-0084 规则包 v1 冻结规范 §2）。
//
// 与 Rust `v1json` 同序同限：大小 → 压缩魔数 → 严格 UTF-8/单个开头 BOM → 字符串感知
// JSON5 探针 → 严格 JSON（RFC 8259 收紧）。解析全程使用显式栈迭代，不递归，避免深嵌套
// 触发 StackOverflowError 逃逸；数字按数学值解释（`-0`/`1.0` 为整数，其余保留原文标记），
// 拒绝指数/前导零/重复键/孤立代理/尾垃圾与超限。
library;

import 'dart:convert';

import 'package:flutter/foundation.dart' show visibleForTesting;

/// 规则包原始字节上限（1 MiB）。
const int kStrictMaxPackBytes = 1024 * 1024;

/// 单个解码字符串（键与值）最大 UTF-8 字节数。
const int kStrictMaxStringBytes = 4096;

/// 单个数组/对象最大元素数。
const int kStrictMaxCollectionLen = 2000;

/// 容器最大嵌套层数（根容器算第 1 层）。
const int kStrictMaxDepth = 32;

/// 单个数字 token 最大字节数。
const int kStrictMaxNumberTokenBytes = 64;

/// 严格 JSON 扫描异常（公共错误码）。
class StrictJsonException implements Exception {
  /// 创建异常。
  const StrictJsonException(this.code);

  /// 稳定/公共错误码。
  final String code;

  @override
  String toString() => code;
}

/// 非 i64 数学整数或非整数的数字 token（保留原文，不转浮点）。
class StrictJsonNumber {
  /// 创建数字标记。
  const StrictJsonNumber(this.raw);

  /// 原始数字 token 文本。
  final String raw;
}

/// 内部子码映射公共稳定码：深度/长度/数字/语法统一 `invalid_json`。
String publicStrictJsonCode(String code) {
  if (code == 'file_too_large' ||
      code == 'zip_unsupported' ||
      code == 'invalid_utf8' ||
      code == 'json5_unsupported') {
    return code;
  }
  return 'invalid_json';
}

/// 解码值按数学值是否为整数（含超 i64 的大整数）。
bool strictJsonIsMathInteger(Object? value) {
  if (value is int) return true;
  if (value is StrictJsonNumber) {
    final dot = value.raw.indexOf('.');
    if (dot < 0) return true;
    for (var i = dot + 1; i < value.raw.length; i++) {
      if (value.raw.codeUnitAt(i) != 0x30) return false;
    }
    return true;
  }
  return false;
}

/// 解码值作为 i64 数学整数的值（非整数/越界为 null）。
int? strictJsonAsI64(Object? value) => value is int ? value : null;

/// 按规范 §2.1 顺序解析原始字节，失败抛 [StrictJsonException]（公共错误码）。
///
/// 生产入口固定单字符串上限 4096 字节，不提供放宽参数。
Object? decodeStrictJsonBytes(
  List<int> bytes, {
  int maxBytes = kStrictMaxPackBytes,
}) {
  return _decodeStrictJsonBytes(
    bytes,
    maxBytes: maxBytes,
    maxStringBytes: kStrictMaxStringBytes,
  );
}

/// 仅供测试加载共享向量信封：固定把单字符串上限放宽到 1 MiB，以容纳信封内
/// base64 编码的超 4096 字节边界输入；其余规则与 [decodeStrictJsonBytes] 相同。
/// 生产代码不得调用。
@visibleForTesting
Object? decodeStrictJsonFixtureBytes(List<int> bytes) {
  return _decodeStrictJsonBytes(
    bytes,
    maxBytes: kStrictMaxPackBytes,
    maxStringBytes: kStrictMaxPackBytes,
  );
}

Object? _decodeStrictJsonBytes(
  List<int> bytes, {
  required int maxBytes,
  required int maxStringBytes,
}) {
  if (bytes.length > maxBytes) {
    throw const StrictJsonException('file_too_large');
  }
  if (_hasZipMagic(bytes)) {
    throw const StrictJsonException('zip_unsupported');
  }
  // Dart 的 Utf8Decoder 会自行吞掉一个开头 BOM，因此先在字节层只剥一个 BOM，
  // 再严格解码；文本里再出现 U+FEFF（含第二个 BOM）一律非法。
  var data = bytes;
  if (bytes.length >= 3 &&
      bytes[0] == 0xef &&
      bytes[1] == 0xbb &&
      bytes[2] == 0xbf) {
    data = bytes.sublist(3);
    // 解码器还会再吞一个开头 BOM，必须在解码前挡住第二个。
    if (data.length >= 3 &&
        data[0] == 0xef &&
        data[1] == 0xbb &&
        data[2] == 0xbf) {
      throw const StrictJsonException('invalid_json');
    }
  }
  String text;
  try {
    text = utf8.decode(data, allowMalformed: false);
  } on FormatException {
    throw const StrictJsonException('invalid_utf8');
  }
  if (text.contains('﻿')) {
    throw const StrictJsonException('invalid_json');
  }
  if (_hasJson5Syntax(text)) {
    throw const StrictJsonException('json5_unsupported');
  }
  try {
    return _parseStrictText(text, maxStringBytes);
  } on StrictJsonException catch (e) {
    throw StrictJsonException(publicStrictJsonCode(e.code));
  }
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

// RFC 8259 仅允许空格/TAB/LF/CR；VT(0x0B)/FF(0x0C) 不是 JSON 空白。
bool _isJsonWs(int c) => c == 0x20 || c == 0x09 || c == 0x0a || c == 0x0d;

bool _isDigit(int c) => c >= 0x30 && c <= 0x39;

/// 字符串感知 JSON5 语法探针（单遍、显式容器栈）：仅在字符串外识别
/// `//`、`/*`、单引号、无引号对象键与尾逗号。合法 JSON 字符串里的 `https://` 不误判。
bool _hasJson5Syntax(String text) {
  final len = text.length;
  var i = 0;
  final stack = <bool>[]; // true = object
  var expectKey = false;
  var commaPending = false;

  bool inObject() => stack.isNotEmpty && stack.last;

  while (i < len) {
    final c = text.codeUnitAt(i);
    if (_isJsonWs(c)) {
      i++;
      continue;
    }
    if (c == 0x2f && i + 1 < len) {
      final n = text.codeUnitAt(i + 1);
      if (n == 0x2f || n == 0x2a) return true;
    }
    if (c == 0x22 || c == 0x27) {
      if (c == 0x27) return true;
      i++;
      var closed = false;
      while (i < len) {
        final ch = text.codeUnitAt(i);
        if (ch == 0x5c) {
          i += (i + 1 < len) ? 2 : 1;
          continue;
        }
        if (ch == 0x22) {
          i++;
          closed = true;
          break;
        }
        if (ch == 0x0a || ch == 0x0d) break;
        i++;
      }
      if (closed) {
        expectKey = false;
        commaPending = false;
      }
      continue;
    }
    if (c == 0x7b) {
      // '{'
      stack.add(true);
      expectKey = true;
      commaPending = false;
      i++;
      continue;
    }
    if (c == 0x5b) {
      // '['
      stack.add(false);
      expectKey = false;
      commaPending = false;
      i++;
      continue;
    }
    if (c == 0x7d || c == 0x5d) {
      if (commaPending) return true;
      if (stack.isNotEmpty) stack.removeLast();
      expectKey = false;
      commaPending = false;
      i++;
      continue;
    }
    if (c == 0x2c) {
      commaPending = true;
      expectKey = inObject();
      i++;
      continue;
    }
    if (c == 0x3a) {
      expectKey = false;
      commaPending = false;
      i++;
      continue;
    }
    // 无引号对象键/字面量/数字 token。
    final start = i;
    i++;
    while (i < len) {
      final ch = text.codeUnitAt(i);
      if (_isJsonWs(ch) ||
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
    if (inObject() && expectKey) {
      var j = i;
      while (j < len && _isJsonWs(text.codeUnitAt(j))) {
        j++;
      }
      if (j < len && text.codeUnitAt(j) == 0x3a) return true;
    }
    expectKey = false;
    commaPending = false;
  }
  return false;
}

enum _Phase {
  arrayStart,
  arrayValue,
  arrayComma,
  objectStart,
  objectKey,
  objectColon,
  objectValue,
  objectComma,
}

class _Frame {
  _Frame({required this.isObject, required this.phase});

  final bool isObject;
  _Phase phase;
  final Map<String, dynamic> map = <String, dynamic>{};
  final List<dynamic> list = <dynamic>[];
  final Set<String> keys = <String>{};
  String? pendingKey;
  int count = 0;
}

Never _fail(String code) => throw StrictJsonException(code);

/// 显式栈严格解析（内部子码）。
Object? _parseStrictText(String text, int maxStringBytes) {
  final len = text.length;
  var i = 0;
  final stack = <_Frame>[];
  var rootSet = false;
  Object? root;

  void skipWs() {
    while (i < len && _isJsonWs(text.codeUnitAt(i))) {
      i++;
    }
  }

  Never err() => _fail('invalid_json');

  String parseString() {
    if (i >= len || text.codeUnitAt(i) != 0x22) err();
    i++;
    final units = <int>[];
    while (i < len) {
      final c = text.codeUnitAt(i);
      if (c == 0x22) {
        i++;
        final decoded = String.fromCharCodes(units);
        if (utf8.encode(decoded).length > maxStringBytes) {
          _fail('json_too_long');
        }
        return decoded;
      }
      if (c == 0x5c) {
        i++;
        if (i >= len) err();
        final esc = text.codeUnitAt(i);
        i++;
        switch (esc) {
          case 0x22:
            units.add(0x22);
          case 0x5c:
            units.add(0x5c);
          case 0x2f:
            units.add(0x2f);
          case 0x62:
            units.add(0x08);
          case 0x66:
            units.add(0x0c);
          case 0x6e:
            units.add(0x0a);
          case 0x72:
            units.add(0x0d);
          case 0x74:
            units.add(0x09);
          case 0x75:
            if (i + 4 > len) err();
            final code = int.tryParse(text.substring(i, i + 4), radix: 16);
            if (code == null ||
                text.substring(i, i + 4).contains(RegExp(r'[^0-9a-fA-F]'))) {
              err();
            }
            i += 4;
            if (code >= 0xD800 && code <= 0xDBFF) {
              if (i + 2 > len ||
                  text.codeUnitAt(i) != 0x5c ||
                  text.codeUnitAt(i + 1) != 0x75) {
                err();
              }
              i += 2;
              if (i + 4 > len) err();
              final hex = text.substring(i, i + 4);
              final low = int.tryParse(hex, radix: 16);
              if (low == null || hex.contains(RegExp(r'[^0-9a-fA-F]'))) err();
              if (low < 0xDC00 || low > 0xDFFF) err();
              i += 4;
              final cp = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00);
              units.add(0xD800 + ((cp - 0x10000) >> 10));
              units.add(0xDC00 + ((cp - 0x10000) & 0x3FF));
            } else if (code >= 0xDC00 && code <= 0xDFFF) {
              err();
            } else {
              units.add(code);
            }
          default:
            err();
        }
        continue;
      }
      if (c < 0x20) err();
      units.add(c);
      i++;
    }
    err();
  }

  Object? parseNumber() {
    final start = i;
    if (text.codeUnitAt(i) == 0x2d) {
      i++;
      if (i >= len) err();
    }
    final c = text.codeUnitAt(i);
    if (c == 0x30) {
      i++;
      if (i < len && _isDigit(text.codeUnitAt(i))) err();
    } else if (c >= 0x31 && c <= 0x39) {
      i++;
      while (i < len && _isDigit(text.codeUnitAt(i))) {
        i++;
      }
    } else {
      err();
    }
    if (i < len && text.codeUnitAt(i) == 0x2e) {
      i++;
      final fracStart = i;
      while (i < len && _isDigit(text.codeUnitAt(i))) {
        i++;
      }
      if (i == fracStart) err();
    }
    if (i < len && (text.codeUnitAt(i) == 0x65 || text.codeUnitAt(i) == 0x45)) {
      _fail('unsupported_number');
    }
    final token = text.substring(start, i);
    if (token.length > kStrictMaxNumberTokenBytes) {
      _fail('json_too_long');
    }
    final dot = token.indexOf('.');
    final isInt =
        dot < 0 ||
        token.substring(dot + 1).codeUnits.every((int u) => u == 0x30);
    if (isInt) {
      final intPart = dot < 0 ? token : token.substring(0, dot);
      final big = BigInt.tryParse(intPart);
      if (big != null &&
          big >= BigInt.from(-9223372036854775808) &&
          big <= BigInt.from(9223372036854775807)) {
        return big.toInt();
      }
    }
    return StrictJsonNumber(token);
  }

  Object? parseScalar() {
    final c = text.codeUnitAt(i);
    if (c == 0x22) return parseString();
    if (c == 0x2d || _isDigit(c)) return parseNumber();
    if (c == 0x74) {
      if (text.startsWith('true', i)) {
        i += 4;
        return true;
      }
      err();
    }
    if (c == 0x66) {
      if (text.startsWith('false', i)) {
        i += 5;
        return false;
      }
      err();
    }
    if (c == 0x6e) {
      if (text.startsWith('null', i)) {
        i += 4;
        return null;
      }
      err();
    }
    err();
  }

  void attach(Object? value) {
    if (stack.isEmpty) {
      root = value;
      rootSet = true;
      return;
    }
    final parent = stack.last;
    if (parent.isObject) {
      parent.map[parent.pendingKey!] = value;
      parent.pendingKey = null;
      parent.phase = _Phase.objectComma;
    } else {
      parent.list.add(value);
      parent.phase = _Phase.arrayComma;
    }
  }

  void parseValueIntoCurrent() {
    skipWs();
    if (i >= len) err();
    final c = text.codeUnitAt(i);
    if (c == 0x7b) {
      final depth = stack.length + 1;
      if (depth > kStrictMaxDepth) _fail('json_too_deep');
      i++;
      stack.add(_Frame(isObject: true, phase: _Phase.objectStart));
      return;
    }
    if (c == 0x5b) {
      final depth = stack.length + 1;
      if (depth > kStrictMaxDepth) _fail('json_too_deep');
      i++;
      stack.add(_Frame(isObject: false, phase: _Phase.arrayStart));
      return;
    }
    final value = parseScalar();
    attach(value);
  }

  void closeFrame() {
    final frame = stack.removeLast();
    final value = frame.isObject ? frame.map : frame.list;
    attach(value);
  }

  while (true) {
    if (stack.isEmpty) {
      if (rootSet) {
        skipWs();
        if (i != len) err();
        return root;
      }
      parseValueIntoCurrent();
      continue;
    }
    final frame = stack.last;
    switch (frame.phase) {
      case _Phase.arrayStart:
        skipWs();
        if (i < len && text.codeUnitAt(i) == 0x5d) {
          i++;
          closeFrame();
          continue;
        }
        if (frame.count >= kStrictMaxCollectionLen) _fail('json_too_long');
        frame.count++;
        frame.phase = _Phase.arrayValue;
        parseValueIntoCurrent();
      case _Phase.arrayValue:
        skipWs();
        if (i < len && text.codeUnitAt(i) == 0x5d) err();
        if (frame.count >= kStrictMaxCollectionLen) _fail('json_too_long');
        frame.count++;
        parseValueIntoCurrent();
      case _Phase.arrayComma:
        skipWs();
        if (i >= len) err();
        final c = text.codeUnitAt(i);
        if (c == 0x2c) {
          i++;
          frame.phase = _Phase.arrayValue;
        } else if (c == 0x5d) {
          i++;
          closeFrame();
        } else {
          err();
        }
      case _Phase.objectStart:
        skipWs();
        if (i < len && text.codeUnitAt(i) == 0x7d) {
          i++;
          closeFrame();
          continue;
        }
        if (frame.keys.length >= kStrictMaxCollectionLen) {
          _fail('json_too_long');
        }
        if (i >= len || text.codeUnitAt(i) != 0x22) err();
        final key = parseString();
        if (!frame.keys.add(key)) err();
        frame.pendingKey = key;
        frame.phase = _Phase.objectColon;
      case _Phase.objectKey:
        skipWs();
        if (i < len && text.codeUnitAt(i) == 0x7d) err();
        if (frame.keys.length >= kStrictMaxCollectionLen) {
          _fail('json_too_long');
        }
        if (i >= len || text.codeUnitAt(i) != 0x22) err();
        final key = parseString();
        if (!frame.keys.add(key)) err();
        frame.pendingKey = key;
        frame.phase = _Phase.objectColon;
      case _Phase.objectColon:
        skipWs();
        if (i >= len || text.codeUnitAt(i) != 0x3a) err();
        i++;
        frame.phase = _Phase.objectValue;
      case _Phase.objectValue:
        parseValueIntoCurrent();
      case _Phase.objectComma:
        skipWs();
        if (i >= len) err();
        final c = text.codeUnitAt(i);
        if (c == 0x2c) {
          i++;
          frame.phase = _Phase.objectKey;
        } else if (c == 0x7d) {
          i++;
          closeFrame();
        } else {
          err();
        }
    }
  }
}
