// 联网总开关静态审计（ADR-0091）：已知网络入口必须在所在函数内、调用之前
// 经过 NetworkGate 守卫，或命中显式白名单并带原因。
//
// 这是源码级正则兜底，不是「所有请求点都被覆盖」的证明：它只检查下面
// `_patterns` 列出的入口（dart:io 客户端/请求、已确认的注入式 transport、
// 平台外链/授权），看不到动态拼装、反射、新增但未登记的传输 API 或原生侧
// 请求；新增传输方式时必须同步补充 `_patterns`。

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// 最终白名单（路径相对 app/；不得再包含业务调用点）。
const Map<String, String> _finalInfrastructureWhitelist = <String, String>{
  'lib/src/network_gate.dart': '基础设施：NetworkGate 定义本身，不发网络请求',
  'lib/src/platform/channel.dart': '基础设施：平台通道 guard 包装层与旧 bool 兼容签名',
  'android/app/src/main/kotlin/com/cxincx/rstar_flutter/AlipanAuthActivity.kt': '平台威胁边界：33-90 行的导出 Activity 显式 intent 可带 EXTRA_URL/EXTRA_STATE 绕过 Dart gate；正常 startAlipanAuth 启动前由 Dart 守卫，入站 deep-link 不算外联',
};

final List<RegExp> _patterns = <RegExp>[
  RegExp(r'HttpClient\s*\('),
  RegExp(r'\.getUrl\s*\('),
  RegExp(r'\.postUrl\s*\('),
  RegExp(r'\.putUrl\s*\('),
  // 已确认的注入式 transport 入口：更新检查、FX、阿里云盘。
  RegExp(r'\b_transport\.get\s*\('),
  RegExp(r'\btransport\.get\s*\('),
  RegExp(r'\btransport\.postJson\s*\('),
  RegExp(r'\btransport\.putBytes\s*\('),
  RegExp(r'\bopenUrl\s*\('),
  RegExp(r'\bstartAlipanAuth\s*\('),
];

final List<RegExp> _guardPatterns = <RegExp>[
  RegExp(r'NetworkGate\.instance\.guard\(\)'),
  // 同文件包装器：把总开关异常转成可读 AlipanException 的统一守卫。
  RegExp(r'\b_guardAlipanNetwork\(\)'),
];

final RegExp _androidLoadUrl = RegExp(r'\bloadUrl\s*\(');

Iterable<File> _dartFiles(Directory root) sync* {
  for (final entity in root.listSync(recursive: true)) {
    if (entity is File && entity.path.endsWith('.dart')) yield entity;
  }
}

String _stripLineComment(String line) {
  final idx = line.indexOf('//');
  if (idx < 0) return line;
  return line.substring(0, idx);
}

bool _isWhitespace(int c) => c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D;

bool _isIdent(int c) =>
    (c >= 0x30 && c <= 0x39) ||
    (c >= 0x41 && c <= 0x5A) ||
    (c >= 0x61 && c <= 0x7A) ||
    c == 0x5F ||
    c == 0x24;

/// 把注释和字符串内容替换成空格（换行保留），使偏移与行号不变。
String _sanitize(String source) {
  final out = List<int>.from(source.codeUnits);
  void blank(int start, int end) {
    for (var k = start; k < end && k < out.length; k++) {
      if (out[k] != 0x0A && out[k] != 0x0D) out[k] = 0x20;
    }
  }

  var i = 0;
  final n = source.length;
  while (i < n) {
    final c = source.codeUnitAt(i);
    final next = i + 1 < n ? source.codeUnitAt(i + 1) : 0;
    if (c == 0x2F && next == 0x2F) {
      var j = i + 2;
      while (j < n && source.codeUnitAt(j) != 0x0A) {
        j++;
      }
      blank(i, j);
      i = j;
      continue;
    }
    if (c == 0x2F && next == 0x2A) {
      var j = i + 2;
      while (j + 1 < n &&
          !(source.codeUnitAt(j) == 0x2A && source.codeUnitAt(j + 1) == 0x2F)) {
        j++;
      }
      j = j + 2 <= n ? j + 2 : n;
      blank(i, j);
      i = j;
      continue;
    }
    if (c == 0x27 || c == 0x22) {
      final end = _skipString(source, i);
      blank(i, end);
      i = end;
      continue;
    }
    i++;
  }
  return String.fromCharCodes(out);
}

int _skipString(String source, int start) {
  final quote = source.codeUnitAt(start);
  final triple =
      start + 2 < source.length &&
      source.codeUnitAt(start + 1) == quote &&
      source.codeUnitAt(start + 2) == quote;
  final len = triple ? 3 : 1;
  var j = start + len;
  final n = source.length;
  while (j < n) {
    final c = source.codeUnitAt(j);
    if (!triple && c == 0x5C) {
      j += 2;
      continue;
    }
    if (c == 0x24 && j + 1 < n && source.codeUnitAt(j + 1) == 0x7B) {
      j = _skipInterpolation(source, j + 2);
      continue;
    }
    if (c == quote) {
      if (!triple) return j + 1;
      if (j + 2 < n &&
          source.codeUnitAt(j + 1) == quote &&
          source.codeUnitAt(j + 2) == quote) {
        return j + 3;
      }
    }
    j++;
  }
  return n;
}

int _skipInterpolation(String source, int start) {
  var depth = 1;
  var j = start;
  final n = source.length;
  while (j < n) {
    final c = source.codeUnitAt(j);
    final next = j + 1 < n ? source.codeUnitAt(j + 1) : 0;
    if (c == 0x27 || c == 0x22) {
      j = _skipString(source, j);
      continue;
    }
    if (c == 0x2F && next == 0x2F) {
      while (j < n && source.codeUnitAt(j) != 0x0A) {
        j++;
      }
      continue;
    }
    if (c == 0x2F && next == 0x2A) {
      j += 2;
      while (j + 1 < n &&
          !(source.codeUnitAt(j) == 0x2A && source.codeUnitAt(j + 1) == 0x2F)) {
        j++;
      }
      j = j + 2 <= n ? j + 2 : n;
      continue;
    }
    if (c == 0x7B) depth++;
    if (c == 0x7D) {
      depth--;
      if (depth == 0) return j + 1;
    }
    j++;
  }
  return n;
}

const Set<String> _nonFunctionKeywords = <String>{
  'if',
  'for',
  'while',
  'switch',
  'catch',
  'with',
  'on',
};

/// 判断该 `{` 是否打开一个具名函数/方法体（而非控制流块、类体或闭包）。
bool _opensFunctionBody(String code, int braceIndex) {
  var j = braceIndex - 1;
  while (true) {
    while (j >= 0 &&
        (_isWhitespace(code.codeUnitAt(j)) || code.codeUnitAt(j) == 0x2A)) {
      j--;
    }
    if (j < 0 || !_isIdent(code.codeUnitAt(j))) break;
    final end = j + 1;
    while (j >= 0 && _isIdent(code.codeUnitAt(j))) {
      j--;
    }
    final word = code.substring(j + 1, end);
    if (word == 'async' || word == 'sync') continue;
    break;
  }
  if (j < 0 || code.codeUnitAt(j) != 0x29) return false;
  var depth = 0;
  var p = j;
  while (p >= 0) {
    final c = code.codeUnitAt(p);
    if (c == 0x29) {
      depth++;
    } else if (c == 0x28) {
      depth--;
      if (depth == 0) break;
    }
    p--;
  }
  if (p < 0) return false;
  var k = p - 1;
  while (k >= 0 && _isWhitespace(code.codeUnitAt(k))) {
    k--;
  }
  if (k >= 0 && code.codeUnitAt(k) == 0x3E) {
    // 泛型方法名：name<T>(...)
    var angle = 0;
    while (k >= 0) {
      final c = code.codeUnitAt(k);
      if (c == 0x3E) {
        angle++;
      } else if (c == 0x3C) {
        angle--;
        if (angle == 0) {
          k--;
          break;
        }
      }
      k--;
    }
    while (k >= 0 && _isWhitespace(code.codeUnitAt(k))) {
      k--;
    }
  }
  if (k < 0 || !_isIdent(code.codeUnitAt(k))) return false;
  final end = k + 1;
  while (k >= 0 && _isIdent(code.codeUnitAt(k))) {
    k--;
  }
  final name = code.substring(k + 1, end);
  return !_nonFunctionKeywords.contains(name);
}

class _FunctionRegion {
  _FunctionRegion(this.start);

  final int start;
  int end = -1;
}

List<_FunctionRegion> _functionRegions(String code) {
  final regions = <_FunctionRegion>[];
  final stack = <_FunctionRegion?>[];
  for (var i = 0; i < code.length; i++) {
    final c = code.codeUnitAt(i);
    if (c == 0x7B) {
      if (_opensFunctionBody(code, i)) {
        final region = _FunctionRegion(i);
        regions.add(region);
        stack.add(region);
      } else {
        stack.add(null);
      }
    } else if (c == 0x7D && stack.isNotEmpty) {
      final region = stack.removeLast();
      region?.end = i;
    }
  }
  for (final region in regions) {
    if (region.end < 0) region.end = code.length;
  }
  return regions;
}

int _lineOf(String code, int offset) {
  var line = 1;
  for (var i = 0; i < offset && i < code.length; i++) {
    if (code.codeUnitAt(i) == 0x0A) line++;
  }
  return line;
}

void main() {
  final appRoot = Directory.current;
  final libDir = Directory('${appRoot.path}/lib');
  final androidDir = Directory('${appRoot.path}/android/app/src/main');

  setUpAll(() {
    expect(
      libDir.existsSync(),
      isTrue,
      reason: '请在 app/ 目录运行 flutter test（当前 ${appRoot.path}）',
    );
    expect(androidDir.existsSync(), isTrue);
  });

  test('Dart 侧已知网络入口在所在函数内先过 NetworkGate 或命中白名单', () {
    final violations = <String>[];
    final matchedWhitelist = <String>{};
    for (final file in _dartFiles(libDir)) {
      final rel = file.path
          .replaceAll('\\', '/')
          .substring(appRoot.path.replaceAll('\\', '/').length + 1);
      final source = file.readAsStringSync();
      final code = _sanitize(source);
      final lines = source.split('\n');
      final regions = _functionRegions(code);
      for (final pattern in _patterns) {
        for (final match in pattern.allMatches(code)) {
          final offset = match.start;
          final lineIdx = _lineOf(code, offset) - 1;
          final raw = lines[lineIdx];
          final reason = _finalInfrastructureWhitelist[rel];
          if (reason != null) {
            matchedWhitelist.add(rel);
            continue;
          }
          _FunctionRegion? enclosing;
          for (final region in regions) {
            if (region.start < offset && offset < region.end) {
              if (enclosing == null || region.start > enclosing.start) {
                enclosing = region;
              }
            }
          }
          if (enclosing == null) {
            violations.add('$rel:${lineIdx + 1}: 无法定位所在函数：${raw.trim()}');
            continue;
          }
          final before = code.substring(enclosing.start, offset);
          final guarded = _guardPatterns.any((re) => re.hasMatch(before));
          if (!guarded) {
            violations.add('$rel:${lineIdx + 1}: 所在函数内调用前无守卫：${raw.trim()}');
          }
        }
      }
    }
    expect(
      violations,
      isEmpty,
      reason: '未守卫且不在基础设施白名单的网络调用点：\n${violations.join('\n')}',
    );
    for (final path in _finalInfrastructureWhitelist.keys) {
      if (path.startsWith('lib/')) {
        expect(
          File('${appRoot.path}/$path').existsSync(),
          isTrue,
          reason: '白名单路径必须存在：$path',
        );
      }
      expect(
        _finalInfrastructureWhitelist[path]!.trim(),
        isNotEmpty,
        reason: path,
      );
    }
    // 已迁移的传输层与外链不靠白名单。
    expect(
      matchedWhitelist.contains('lib/src/update/update_checker.dart'),
      isFalse,
    );
    expect(matchedWhitelist.contains('lib/src/holiday_service.dart'), isFalse);
    expect(matchedWhitelist.contains('lib/src/fx/fx_transport.dart'), isFalse);
    expect(matchedWhitelist.contains('lib/src/cloud/alipan.dart'), isFalse);
    expect(matchedWhitelist.contains('lib/src/pages/cloud_page.dart'), isFalse);
    expect(
      matchedWhitelist.contains('lib/src/pages/auto/auto_rules_fetch.dart'),
      isFalse,
    );
  });

  test('最终白名单仅含基础设施与原生平台边界说明', () {
    expect(_finalInfrastructureWhitelist.keys.toSet(), <String>{
      'lib/src/network_gate.dart',
      'lib/src/platform/channel.dart',
      'android/app/src/main/kotlin/com/cxincx/rstar_flutter/AlipanAuthActivity.kt',
    });
    final androidReason = _finalInfrastructureWhitelist.values.last;
    expect(androidReason, contains('33-90'));
    expect(androidReason, contains('平台威胁边界'));
  });

  test('Android 原生 loadUrl 命中平台边界白名单且有说明', () {
    final violations = <String>[];
    const rel =
        'android/app/src/main/kotlin/com/cxincx/rstar_flutter/AlipanAuthActivity.kt';
    for (final file
        in androidDir
            .listSync(recursive: true)
            .whereType<File>()
            .where((File f) => f.path.endsWith('.kt'))) {
      final normalized = file.path.replaceAll('\\', '/');
      final appRel = normalized.substring(
        appRoot.path.replaceAll('\\', '/').length + 1,
      );
      final lines = file.readAsStringSync().split('\n');
      for (var i = 0; i < lines.length; i++) {
        final code = _stripLineComment(lines[i]);
        if (_androidLoadUrl.hasMatch(code) &&
            !_finalInfrastructureWhitelist.containsKey(appRel)) {
          violations.add('$appRel:${i + 1}: ${lines[i].trim()}');
        }
      }
    }
    expect(violations, isEmpty, reason: violations.join('\n'));
    expect(_finalInfrastructureWhitelist[rel], contains('平台威胁边界'));
  });

  test('不引入 package:http/dio/WebView 新导入，不新增直接网络依赖', () {
    final forbiddenImports = <RegExp>[
      RegExp(r'''import\s+['"]package:http/'''),
      RegExp(r'''import\s+['"]package:dio/'''),
      RegExp(r'''import\s+['"]package:webview_flutter/'''),
    ];
    for (final file in _dartFiles(libDir)) {
      final text = file.readAsStringSync();
      for (final pattern in forbiddenImports) {
        expect(
          pattern.hasMatch(text),
          isFalse,
          reason: '禁止新增网络框架/WebView 导入：${file.path}',
        );
      }
    }
    final pubspec = File('${appRoot.path}/pubspec.yaml').readAsStringSync();
    expect(RegExp(r'^\s+http\s*:', multiLine: true).hasMatch(pubspec), isFalse);
    expect(RegExp(r'^\s+dio\s*:', multiLine: true).hasMatch(pubspec), isFalse);
  });
}
