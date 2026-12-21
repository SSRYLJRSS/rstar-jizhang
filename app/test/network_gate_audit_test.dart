// 联网总开关静态审计（ADR-0091）：所有网络调用点必须在 NetworkGate 守卫之后，
// 或命中显式白名单并带原因。业务调用点已逐卡迁移，最终白名单只保留基础设施
// 定义与 Android 入站页的平台威胁边界说明。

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
  RegExp(r'\bopenUrl\s*\('),
  RegExp(r'\bstartAlipanAuth\s*\('),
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

  test('Dart 侧网络调用点均在 NetworkGate 守卫之后或命中白名单', () {
    final violations = <String>[];
    final matchedWhitelist = <String>{};
    for (final file in _dartFiles(libDir)) {
      final rel = file.path
          .replaceAll('\\', '/')
          .substring(appRoot.path.replaceAll('\\', '/').length + 1);
      final source = file.readAsStringSync();
      final lines = source.split('\n');
      var offset = 0;
      for (var i = 0; i < lines.length; i++) {
        final raw = lines[i];
        final code = _stripLineComment(raw);
        for (final pattern in _patterns) {
          for (final match in pattern.allMatches(code)) {
            final absolute = offset + match.start;
            final prefix = source.substring(0, absolute);
            final guarded = prefix.contains('NetworkGate.instance.guard()');
            if (guarded) continue;
            final reason = _finalInfrastructureWhitelist[rel];
            if (reason != null) {
              matchedWhitelist.add(rel);
              continue;
            }
            violations.add('$rel:${i + 1}: ${raw.trim()}');
          }
        }
        offset += raw.length + 1;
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
