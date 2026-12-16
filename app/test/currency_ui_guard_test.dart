// 多币种 C5 守护测试：静态扫描 app/lib/src 中遗留的 ¥、s.yuan 与裸金额格式化。
//
// 豁免只允许通过行内 `// currency-ui-allow: <原因>` 登记，且必须与
// docs/maintenance/currency-ui-allowlist.md 完全一致。

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

Directory _repoRoot() {
  var dir = Directory.current.absolute;
  for (var i = 0; i < 6; i++) {
    if (Directory('${dir.path}/app/lib/src').existsSync() &&
        Directory('${dir.path}/docs').existsSync()) {
      return dir;
    }
    final parent = dir.parent;
    if (parent.path == dir.path) break;
    dir = parent;
  }
  throw StateError('找不到仓库根目录（需要 app/lib/src 与 docs）');
}

String _rel(Directory root, File file) =>
    file.path.substring(root.path.length + 1).replaceAll('\\', '/');

const Set<String> _excluded = <String>{
  'app/lib/src/amount.dart',
  'app/lib/src/currency.dart',
  'app/lib/src/design/components/money_text.dart',
};

final RegExp _rawFormatCall = RegExp(
  r'\b(?:formatCents|formatMoney|formatMoneySigned)\s*\(',
);
final RegExp _allowNote = RegExp(r'//\s*currency-ui-allow:\s*(.+)$');

void main() {
  late Directory root;
  late List<File> files;

  setUpAll(() {
    root = _repoRoot();
    files = Directory('${root.path}/app/lib/src')
        .listSync(recursive: true)
        .whereType<File>()
        .where((f) => f.path.endsWith('.dart'))
        .toList();
  });

  test('静态扫描：无 ¥、无 s.yuan、无未登记裸金额格式化', () {
    final violations = <String>[];
    for (final file in files) {
      final rel = _rel(root, file);
      if (_excluded.contains(rel)) continue;
      final lines = file.readAsLinesSync();
      for (var i = 0; i < lines.length; i++) {
        final line = lines[i];
        final where = '$rel:${i + 1}';
        if (line.contains('¥')) {
          violations.add('$where 出现 ¥ 字面量: ${line.trim()}');
        }
        if (line.contains('s.yuan')) {
          violations.add('$where 出现 s.yuan: ${line.trim()}');
        }
        if (_rawFormatCall.hasMatch(line) && !_allowNote.hasMatch(line)) {
          violations.add('$where 未登记裸格式化调用: ${line.trim()}');
        }
      }
    }
    expect(violations, isEmpty);
  });

  test('allowlist 登记与源码行内注释一致', () {
    final annotations = <String>{};
    for (final file in files) {
      final rel = _rel(root, file);
      if (_excluded.contains(rel)) continue;
      final lines = file.readAsLinesSync();
      for (final line in lines) {
        final note = _allowNote.firstMatch(line);
        if (note == null) continue;
        expect(
          _rawFormatCall.hasMatch(line),
          isTrue,
          reason: '$rel 的 currency-ui-allow 注释没有对应的裸格式化调用',
        );
        annotations.add('$rel|${note.group(1)!.trim()}');
      }
    }

    final allowlist = File(
      '${root.path}/docs/maintenance/currency-ui-allowlist.md',
    );
    expect(allowlist.existsSync(), isTrue);
    final registry = <String>{};
    final row = RegExp(r'^\|\s*`([^`]+)`\s*\|\s*`([^`]+)`\s*\|');
    for (final line in allowlist.readAsLinesSync()) {
      final m = row.firstMatch(line);
      if (m == null) continue;
      final path = m.group(1)!;
      final reason = m.group(2)!;
      expect(
        File('${root.path}/$path').existsSync(),
        isTrue,
        reason: 'allowlist 路径不存在: $path',
      );
      expect(registry.add('$path|$reason'), isTrue, reason: 'allowlist 重复登记');
    }

    expect(annotations, isNotEmpty);
    expect(registry, annotations);
  });
}
