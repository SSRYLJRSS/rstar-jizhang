// 单币种显示守护测试（ADR-0083）：扫描 app/lib/src 展示层的旧组件/单位/币种文字误用。
//
// 规则与豁免 schema 见 docs/maintenance/currency-display-allowlist.md。
// 纯扫描函数接收内存里的源码映射，便于正/负例测试，不改仓库文件。
// 本测试只增补单币种方向规则，不替代旧的 currency_ui_guard_test.dart。

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// `line-allow` 表的一行：源码命中行必须带完全一致的 `// currency-display-allow: 原因`。
class LineAllowEntry {
  /// 创建行级豁免登记。
  const LineAllowEntry({
    required this.file,
    required this.line,
    required this.rule,
    required this.reason,
  });

  /// 相对仓库根的文件路径。
  final String file;

  /// 1 起始行号。
  final int line;

  /// 规则编号（1..7）。
  final int rule;

  /// 行内注释必须逐字一致的原因。
  final String reason;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is LineAllowEntry &&
          file == other.file &&
          line == other.line &&
          rule == other.rule &&
          reason == other.reason;

  @override
  int get hashCode => Object.hash(file, line, rule, reason);

  @override
  String toString() => 'LineAllow($file:$line 规则 $rule: $reason)';
}

/// `file-exclusion` 表的一行：只对明确列出的文件或 glob 排除指定规则。
class FileExclusionEntry {
  /// 创建文件级规则排除登记。
  const FileExclusionEntry({
    required this.pattern,
    required this.rule,
    required this.reason,
  });

  /// 相对仓库根的精确路径或 glob（`**` / `*`）。
  final String pattern;

  /// 规则编号（1..7）。
  final int rule;

  /// 豁免原因。
  final String reason;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is FileExclusionEntry &&
          pattern == other.pattern &&
          rule == other.rule &&
          reason == other.reason;

  @override
  int get hashCode => Object.hash(pattern, rule, reason);

  @override
  String toString() => 'FileExclusion(规则 $rule: $pattern — $reason)';
}

/// 解析后的显示守护豁免清单。
class GuardAllowlist {
  /// 创建豁免清单。
  const GuardAllowlist({
    this.lineAllows = const <LineAllowEntry>[],
    this.fileExclusions = const <FileExclusionEntry>[],
  });

  /// 行级豁免。
  final List<LineAllowEntry> lineAllows;

  /// 文件/glob 级规则排除。
  final List<FileExclusionEntry> fileExclusions;

  /// 空清单（测试便捷）。
  static const GuardAllowlist empty = GuardAllowlist();
}

/// 允许出现在 `file-exclusion` 表中的唯一 (规则, 文件/glob) 集合。
///
/// 普通生产业务页（如 charts_page/list_page）不得整文件豁免；新增豁免须同步
/// 更新文档与这里，并说明为何属于元数据/定义/debug 陈列/派生文件/网络 FX。
const Map<int, Set<String>> allowedFileExclusions = <int, Set<String>>{
  2: <String>{'app/lib/src/design/components/currency_pill.dart'},
  6: <String>{
    'app/lib/src/l10n.dart',
    'app/lib/src/currency.dart',
    'app/lib/src/design/components/money_text.dart',
    'app/lib/src/amount.dart',
    'app/lib/src/design/design_gallery_page.dart',
    'app/lib/src/migration_preview_dialog.dart',
    'app/lib/src/fx/**',
    'app/lib/src/rust/**',
    'app/lib/src/frb_generated.*',
  },
};

/// 规则 4 的币种表达式接收者白名单（含 `?.`）。
const Set<String> currencyReceiverWhitelist = <String>{
  'currency',
  'effective',
  'scopeCurrency',
  'displayCurrency',
  'bookCurrency',
  'mainCurrency',
  'targetCurrency',
  'currencyInfo',
  'effectiveCurrency',
};

final RegExp _allowNote = RegExp(r'//\s*currency-display-allow:\s*(.*?)\s*$');
final RegExp _isoCode = RegExp(r'CNY|USD|JPY|EUR|HKD');
final RegExp _deletedIdentifier = RegExp(
  r'\b(CurrencyAmountBlock|CurrencyInlineAmount|resolveDetailAmount|'
  r'CurrencyResolution|showUnit)\b',
);
final RegExp _pillCall = RegExp(r'CurrencyPill\(|CardCurrencyHeader\(');
final RegExp _suffixDecl = RegExp(r'\b(?:suffixText|suffix)\s*:');
final RegExp _suffixForbidden = RegExp(
  r'\.unit\b|currency|\.symbol\b|\.code\b',
);
final RegExp _unitAccess = RegExp(r'\.unit\b|\bunit\s*:');
final RegExp _receiverCode = RegExp(
  r'\b([A-Za-z_$][A-Za-z0-9_$]*)\s*\??\.\s*(code|symbol)\b',
);
final RegExp _scopeReceiverCode = RegExp(
  r'CurrencyScope\s*\.\s*(?:currencyOf|maybeCurrencyOf)\s*\([^)]*\)\s*\??\.\s*'
  r'(code|symbol)\b',
);
final RegExp _displayReceiverCode = RegExp(
  r'displayCurrencyFor\w*\s*\([^)]*\)\s*\??\.\s*(code|symbol)\b',
);
final RegExp _createWheel = RegExp(
  r'\bCurrencyWheelPicker\b|\b_pickCurrency\b|\bconvertCurrencyAmount\b|'
  r'\bconvertAmount\b',
);
final RegExp _createSourceCurrency = RegExp(
  r'\bloadCurrencies\b|\bconvertAmount\b',
);

const String _createPagePath = 'app/lib/src/pages/create_page.dart';
const String _createDataSourcePath =
    'app/lib/src/pages/create/create_data_source.dart';

/// 是否属于扫描集合：`app/lib/src/**/*.dart`，排除生成物。
bool isScannedPath(String rel) {
  if (!rel.startsWith('app/lib/src/') || !rel.endsWith('.dart')) return false;
  if (rel.startsWith('app/lib/src/rust/')) return false;
  final base = rel.split('/').last;
  if (base.startsWith('frb_generated.')) return false;
  return true;
}

RegExp _globToRegExp(String pattern) {
  final out = StringBuffer('^');
  var i = 0;
  while (i < pattern.length) {
    if (pattern.startsWith('**', i)) {
      out.write('.*');
      i += 2;
    } else if (pattern[i] == '*') {
      out.write('[^/]*');
      i += 1;
    } else {
      out.write(RegExp.escape(pattern[i]));
      i += 1;
    }
  }
  out.write(r'$');
  return RegExp(out.toString());
}

bool _matchesPattern(String pattern, String file) {
  if (pattern.contains('*')) {
    return _globToRegExp(pattern).hasMatch(file);
  }
  return pattern == file;
}

bool _isExcluded(GuardAllowlist allowlist, String file, int rule) => allowlist
    .fileExclusions
    .any((e) => e.rule == rule && _matchesPattern(e.pattern, file));

/// 解析 allowlist 文档中的两类可执行表格。
GuardAllowlist parseAllowlistMarkdown(String markdown) {
  final lineAllows = <LineAllowEntry>[];
  final exclusions = <FileExclusionEntry>[];
  String? table;
  final lines = markdown.replaceAll('\r\n', '\n').split('\n');
  for (var i = 0; i < lines.length; i++) {
    final raw = lines[i].trim();
    if (!raw.startsWith('|')) {
      table = null;
      continue;
    }
    final cells = raw
        .substring(1, raw.endsWith('|') ? raw.length - 1 : raw.length)
        .split('|')
        .map((c) => c.trim().replaceAll('`', '').trim())
        .toList();
    if (cells.length == 3 &&
        cells[0] == '文件或 glob' &&
        cells[1] == '规则' &&
        cells[2] == '原因') {
      table = 'file';
      continue;
    }
    if (cells.length == 4 &&
        cells[0] == '文件' &&
        cells[1] == '行' &&
        cells[2] == '规则' &&
        cells[3] == '原因') {
      table = 'line';
      continue;
    }
    final isSeparator =
        cells.isNotEmpty &&
        cells.every((c) => RegExp(r'^:?-{3,}:?$').hasMatch(c));
    if (isSeparator) continue;
    if (table == 'line') {
      if (cells.length != 4) {
        throw FormatException('line-allow 表第 ${i + 1} 行列数不是 4：$raw');
      }
      final line = int.tryParse(cells[1]);
      final rule = int.tryParse(cells[2]);
      if (line == null || rule == null) {
        throw FormatException('line-allow 表第 ${i + 1} 行行号/规则不是整数：$raw');
      }
      lineAllows.add(
        LineAllowEntry(
          file: cells[0],
          line: line,
          rule: rule,
          reason: cells[3],
        ),
      );
    } else if (table == 'file') {
      if (cells.length != 3) {
        throw FormatException('file-exclusion 表第 ${i + 1} 行列数不是 3：$raw');
      }
      final rule = int.tryParse(cells[1]);
      if (rule == null) {
        throw FormatException('file-exclusion 表第 ${i + 1} 行规则不是整数：$raw');
      }
      exclusions.add(
        FileExclusionEntry(pattern: cells[0], rule: rule, reason: cells[2]),
      );
    }
  }
  return GuardAllowlist(lineAllows: lineAllows, fileExclusions: exclusions);
}

/// 校验豁免清单自身 schema（规则范围、重复、文件存在、允许的 exclusion 矩阵）。
List<String> validateAllowlistSchema(
  GuardAllowlist allowlist,
  Map<String, String> files,
) {
  final errors = <String>[];
  final seenLines = <String>{};
  final lineCounts = <String, int>{
    for (final entry in files.entries)
      entry.key: entry.value.replaceAll('\r\n', '\n').split('\n').length,
  };
  for (final entry in allowlist.lineAllows) {
    final where = '${entry.file}:${entry.line} 规则 ${entry.rule}';
    if (entry.rule < 1 || entry.rule > 7) {
      errors.add('$where line-allow 规则编号越界');
    }
    if (entry.reason.trim().isEmpty) {
      errors.add('$where line-allow 原因为空');
    }
    if (!files.containsKey(entry.file)) {
      errors.add('$where line-allow 文件不存在');
    } else if (entry.line < 1 || entry.line > (lineCounts[entry.file] ?? 0)) {
      errors.add('$where line-allow 行号越界');
    }
    final key = '${entry.file}|${entry.line}|${entry.rule}';
    if (!seenLines.add(key)) {
      errors.add('$where line-allow 重复登记');
    }
  }
  final seenFiles = <String>{};
  for (final entry in allowlist.fileExclusions) {
    final where = '${entry.pattern} 规则 ${entry.rule}';
    if (entry.rule < 1 || entry.rule > 7) {
      errors.add('$where file-exclusion 规则编号越界');
    }
    if (entry.reason.trim().isEmpty) {
      errors.add('$where file-exclusion 原因为空');
    }
    final allowed = allowedFileExclusions[entry.rule] ?? const <String>{};
    if (!allowed.contains(entry.pattern)) {
      errors.add('$where file-exclusion 不允许整文件豁免该文件/规则');
    }
    final key = '${entry.pattern}|${entry.rule}';
    if (!seenFiles.add(key)) {
      errors.add('$where file-exclusion 重复登记');
    }
  }
  return errors;
}

class _Literal {
  const _Literal({
    required this.line,
    required this.raw,
    required this.content,
  });

  final int line;
  final bool raw;
  final String content;
}

class _LiteralScanner {
  _LiteralScanner(this.src);

  final String src;
  int i = 0;
  int line = 1;
  final List<_Literal> literals = <_Literal>[];

  static bool _isIdentStart(int c) =>
      (c >= 0x41 && c <= 0x5A) ||
      (c >= 0x61 && c <= 0x7A) ||
      c == 0x5F ||
      c == 0x24;

  static bool _isIdentPart(int c) =>
      _isIdentStart(c) || (c >= 0x30 && c <= 0x39);

  static bool _isQuote(int c) => c == 0x27 || c == 0x22;

  bool _at(String s, int pos) =>
      pos + s.length <= src.length && src.substring(pos, pos + s.length) == s;

  void scan() {
    while (i < src.length) {
      final c = src.codeUnitAt(i);
      if (c == 0x0A) {
        line++;
        i++;
        continue;
      }
      if (c == 0x2F && i + 1 < src.length) {
        final next = src.codeUnitAt(i + 1);
        if (next == 0x2F) {
          i += 2;
          while (i < src.length && src.codeUnitAt(i) != 0x0A) {
            i++;
          }
          continue;
        }
        if (next == 0x2A) {
          _skipBlockComment();
          continue;
        }
      }
      if (c == 0x72 &&
          i + 1 < src.length &&
          _isQuote(src.codeUnitAt(i + 1)) &&
          (i == 0 || !_isIdentPart(src.codeUnitAt(i - 1)))) {
        i++;
        _parseString(raw: true);
        continue;
      }
      if (_isQuote(c)) {
        _parseString(raw: false);
        continue;
      }
      i++;
    }
  }

  void _skipBlockComment() {
    i += 2;
    var depth = 1;
    while (i < src.length && depth > 0) {
      if (src.codeUnitAt(i) == 0x0A) {
        line++;
        i++;
      } else if (i + 1 < src.length &&
          src.codeUnitAt(i) == 0x2F &&
          src.codeUnitAt(i + 1) == 0x2A) {
        depth++;
        i += 2;
      } else if (i + 1 < src.length &&
          src.codeUnitAt(i) == 0x2A &&
          src.codeUnitAt(i + 1) == 0x2F) {
        depth--;
        i += 2;
      } else {
        i++;
      }
    }
  }

  void _skipLineComment() {
    i += 2;
    while (i < src.length && src.codeUnitAt(i) != 0x0A) {
      i++;
    }
  }

  void _parseString({required bool raw}) {
    final quote = src.codeUnitAt(i);
    final q = String.fromCharCode(quote);
    final triple = _at('$q$q$q', i);
    final closing = triple ? '$q$q$q' : q;
    final startLine = line;
    i += closing.length;
    final content = StringBuffer();
    while (i < src.length) {
      if (_at(closing, i)) {
        i += closing.length;
        break;
      }
      final c = src.codeUnitAt(i);
      if (!raw && c == 0x5C) {
        i++;
        if (i >= src.length) break;
        final e = src.codeUnitAt(i);
        if (e == 0x0A) {
          line++;
          i++;
          continue;
        }
        content.write(_decodeEscape(String.fromCharCode(e)));
        i++;
        continue;
      }
      if (!raw && c == 0x24) {
        if (i + 1 < src.length && src.codeUnitAt(i + 1) == 0x7B) {
          i += 2;
          _skipInterpolation();
          continue;
        }
        if (i + 1 < src.length && _isIdentStart(src.codeUnitAt(i + 1))) {
          i++;
          while (i < src.length && _isIdentPart(src.codeUnitAt(i))) {
            i++;
          }
          continue;
        }
        content.write(r'$');
        i++;
        continue;
      }
      if (c == 0x0A) line++;
      content.writeCharCode(c);
      i++;
    }
    literals.add(
      _Literal(line: startLine, raw: raw, content: content.toString()),
    );
  }

  String _decodeEscape(String ch) => switch (ch) {
    'n' => '\n',
    't' => '\t',
    'r' => '\r',
    _ => ch,
  };

  void _skipInterpolation() {
    var depth = 1;
    while (i < src.length && depth > 0) {
      final c = src.codeUnitAt(i);
      if (c == 0x7B) {
        depth++;
        i++;
      } else if (c == 0x7D) {
        depth--;
        i++;
      } else if (c == 0x2F && i + 1 < src.length) {
        final next = src.codeUnitAt(i + 1);
        if (next == 0x2F) {
          _skipLineComment();
        } else if (next == 0x2A) {
          _skipBlockComment();
        } else {
          i++;
        }
      } else if (c == 0x72 &&
          i + 1 < src.length &&
          _isQuote(src.codeUnitAt(i + 1)) &&
          (i == 0 || !_isIdentPart(src.codeUnitAt(i - 1)))) {
        i++;
        _parseString(raw: true);
      } else if (_isQuote(c)) {
        _parseString(raw: false);
      } else {
        if (c == 0x0A) line++;
        i++;
      }
    }
  }
}

List<_Literal> _scanStringLiterals(String source) =>
    (_LiteralScanner(source)..scan()).literals;

bool _isAsciiLetter(int c) =>
    (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A);

List<String> _literalHits(_Literal literal) {
  final out = <String>[];
  final text = literal.content;
  if (text.contains('¥') || text.contains('￥')) {
    out.add('字面 ¥/￥');
  }
  var hasDollar = false;
  for (var i = 0; i < text.length; i++) {
    if (text.codeUnitAt(i) != 0x24) continue;
    // raw string 末尾紧邻结束引号的 `$` 是正则结尾锚点，不算货币符号。
    if (literal.raw && i == text.length - 1) continue;
    hasDollar = true;
    break;
  }
  if (hasDollar) out.add(r'字面 $');
  var hasIso = false;
  for (final m in _isoCode.allMatches(text)) {
    final start = m.start;
    final end = m.end;
    final prevOk = start == 0 || !_isAsciiLetter(text.codeUnitAt(start - 1));
    final nextOk = end >= text.length || !_isAsciiLetter(text.codeUnitAt(end));
    if (prevOk && nextOk) {
      hasIso = true;
      break;
    }
  }
  if (hasIso) out.add('字面 ISO 代码');
  return out;
}

final RegExp _rule4Receiver = _receiverCode;
final RegExp _rule4Scope = _scopeReceiverCode;
final RegExp _rule4Display = _displayReceiverCode;

class _Hit {
  _Hit(this.file, this.line, this.rule, this.detail);

  final String file;
  final int line;
  final int rule;
  final String detail;

  String get key => '$file|$line|$rule';
}

List<_Hit> _collectHits(Map<String, String> files) {
  final hits = <_Hit>[];
  for (final entry in files.entries) {
    final rel = entry.key;
    if (!isScannedPath(rel)) continue;
    final source = entry.value.replaceAll('\r\n', '\n');
    final lines = source.split('\n');
    for (var idx = 0; idx < lines.length; idx++) {
      final lineNo = idx + 1;
      final text = lines[idx];
      // 规则 1：已删除组件/API 标识符。
      for (final m in _deletedIdentifier.allMatches(text)) {
        hits.add(_Hit(rel, lineNo, 1, m.group(0)!));
      }
      // 规则 2：Hero 胶囊调用位置（定义/首页/陈列页以外的命中会无登记失败）。
      for (final m in _pillCall.allMatches(text)) {
        hits.add(_Hit(rel, lineNo, 2, m.group(0)!));
      }
      // 规则 3：输入后缀单位（仅 pages/** 与 design/components/**）。
      if (rel.startsWith('app/lib/src/pages/') ||
          rel.startsWith('app/lib/src/design/components/')) {
        for (final m in _suffixDecl.allMatches(text)) {
          final expr = text.substring(m.end);
          if (_suffixForbidden.hasMatch(expr)) {
            hits.add(_Hit(rel, lineNo, 3, expr.trim()));
          }
        }
      }
      // 规则 4：按接收者白名单匹配币种表达式的 .code/.symbol。
      for (final m in _rule4Receiver.allMatches(text)) {
        final receiver = m.group(1)!;
        if (currencyReceiverWhitelist.contains(receiver)) {
          hits.add(_Hit(rel, lineNo, 4, m.group(0)!));
        }
      }
      for (final m in _rule4Scope.allMatches(text)) {
        hits.add(_Hit(rel, lineNo, 4, m.group(0)!));
      }
      for (final m in _rule4Display.allMatches(text)) {
        hits.add(_Hit(rel, lineNo, 4, m.group(0)!));
      }
      // 规则 5：.unit 成员访问或 unit: 展示。
      for (final m in _unitAccess.allMatches(text)) {
        hits.add(_Hit(rel, lineNo, 5, m.group(0)!));
      }
      // 规则 7：记账页/数据源无币种选择与换算入口。
      if (rel == _createPagePath) {
        for (final m in _createWheel.allMatches(text)) {
          hits.add(_Hit(rel, lineNo, 7, m.group(0)!));
        }
      }
      if (rel == _createDataSourcePath) {
        for (final m in _createSourceCurrency.allMatches(text)) {
          hits.add(_Hit(rel, lineNo, 7, m.group(0)!));
        }
      }
    }
    // 规则 6：只匹配 Dart 字符串字面量内容（跳过注释并剥离插值）。
    for (final literal in _scanStringLiterals(source)) {
      for (final detail in _literalHits(literal)) {
        hits.add(_Hit(rel, literal.line, 6, detail));
      }
    }
  }
  return hits;
}

String? _allowReasonOfLine(String? rawLine) {
  if (rawLine == null) return null;
  final m = _allowNote.firstMatch(rawLine);
  if (m == null) return null;
  return m.group(1)!.trim();
}

/// 用内存源码映射执行全部规则并校验豁免登记一致性，返回 `文件:行` 违规消息。
List<String> scanCurrencyDisplay(
  Map<String, String> files, {
  GuardAllowlist allowlist = GuardAllowlist.empty,
}) {
  final violations = <String>[];
  final normalizedFiles = <String, String>{
    for (final entry in files.entries)
      entry.key: entry.value.replaceAll('\r\n', '\n'),
  };
  final lineCache = <String, List<String>>{
    for (final entry in normalizedFiles.entries)
      entry.key: entry.value.split('\n'),
  };
  final rawHits = _collectHits(normalizedFiles);
  final activeHits = <_Hit>[
    for (final hit in rawHits)
      if (!_isExcluded(allowlist, hit.file, hit.rule)) hit,
  ];
  final activeKeys = <String>{for (final h in activeHits) h.key};
  final lineAllowByKey = <String, LineAllowEntry>{};
  for (final entry in allowlist.lineAllows) {
    lineAllowByKey['${entry.file}|${entry.line}|${entry.rule}'] = entry;
  }

  // 1) 未登记命中 / 行内注释原因不符。
  final seenHitKeys = <String>{};
  for (final hit in activeHits) {
    if (!seenHitKeys.add(hit.key)) continue;
    final entry = lineAllowByKey[hit.key];
    final where = '${hit.file}:${hit.line} 规则 ${hit.rule}';
    if (entry == null) {
      violations.add('$where 未登记命中：${hit.detail}');
      continue;
    }
    final rawLine = lineCache[hit.file]![hit.line - 1];
    final reason = _allowReasonOfLine(rawLine);
    if (reason == null) {
      violations.add(
        '$where 缺少 currency-display-allow 行内注释（应登记：${entry.reason}）',
      );
    } else if (reason != entry.reason) {
      violations.add('$where 原因不符：行内注释「$reason」≠ allowlist「${entry.reason}」');
    }
  }

  // 2) 登记行对规则不命中 / 缺注释 / 原因不符。
  for (final entry in allowlist.lineAllows) {
    final where = '${entry.file}:${entry.line} 规则 ${entry.rule}';
    final rawLines = lineCache[entry.file];
    if (rawLines == null || entry.line < 1 || entry.line > rawLines.length) {
      violations.add('$where 登记行不存在');
      continue;
    }
    final reason = _allowReasonOfLine(rawLines[entry.line - 1]);
    if (reason == null) {
      violations.add('$where 缺少 currency-display-allow 行内注释');
    } else if (reason != entry.reason) {
      violations.add('$where 原因不符：行内注释「$reason」≠ allowlist「${entry.reason}」');
    }
    final key = '${entry.file}|${entry.line}|${entry.rule}';
    if (!activeKeys.contains(key)) {
      violations.add('$where 登记行对该规则不命中');
    }
  }

  // 3) 源码里出现 allow 注释却没有对应命中/登记。
  for (final entry in normalizedFiles.entries) {
    final rel = entry.key;
    if (!isScannedPath(rel)) continue;
    final lines = lineCache[rel]!;
    for (var idx = 0; idx < lines.length; idx++) {
      final reason = _allowReasonOfLine(lines[idx]);
      if (reason == null) continue;
      final lineNo = idx + 1;
      final referenced = allowlist.lineAllows.any(
        (e) =>
            e.file == rel &&
            e.line == lineNo &&
            e.reason == reason &&
            activeKeys.contains('${e.file}|${e.line}|${e.rule}'),
      );
      if (!referenced) {
        violations.add('$rel:$lineNo currency-display-allow 注释无对应命中或未登记');
      }
    }
  }
  return violations;
}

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

Map<String, String> _readRepoLibSources(Directory root) {
  final files = <String, String>{};
  final base = Directory('${root.path}/app/lib/src');
  for (final entity in base.listSync(recursive: true).whereType<File>()) {
    if (!entity.path.endsWith('.dart')) continue;
    final rel = entity.path
        .substring(root.path.length + 1)
        .replaceAll('\\', '/');
    if (!isScannedPath(rel)) continue;
    files[rel] = entity.readAsStringSync();
  }
  return files;
}

Map<String, String> _mem(String path, String content) => <String, String>{
  path: content,
};

void main() {
  group('规则 1：已删除组件/API 标识符', () {
    test('正例：出现 CurrencyAmountBlock/showUnit 等标识符命中', () {
      for (final id in <String>[
        'CurrencyAmountBlock',
        'CurrencyInlineAmount',
        'resolveDetailAmount',
        'CurrencyResolution',
        'showUnit',
      ]) {
        final violations = scanCurrencyDisplay(
          _mem('app/lib/src/pages/x.dart', 'final a = $id;'),
        );
        expect(violations.single, contains('x.dart:1 规则 1'), reason: id);
      }
    });

    test('负例：带后缀的相似标识符不误报', () {
      final violations = scanCurrencyDisplay(
        _mem(
          'app/lib/src/pages/x.dart',
          'final showUnitLater = 1; final CurrencyResolutionX = 2;',
        ),
      );
      expect(violations, isEmpty);
    });
  });

  group('规则 2：Hero 胶囊位置', () {
    test('正例：首页/陈列页/定义文件之外调用 CurrencyPill( 命中', () {
      final violations = scanCurrencyDisplay(
        _mem(
          'app/lib/src/pages/list_page.dart',
          'final p = CurrencyPill("CNY");',
        ),
      );
      expect(violations.where((v) => v.contains('规则 2')), isNotEmpty);
      final card = scanCurrencyDisplay(
        _mem('app/lib/src/pages/calendar_page.dart', 'CardCurrencyHeader('),
      );
      expect(card.single, contains('规则 2'));
    });

    test('负例：定义文件按 file-exclusion 规则 2 排除', () {
      final violations = scanCurrencyDisplay(
        _mem(
          'app/lib/src/design/components/currency_pill.dart',
          'const CurrencyPill(this.code);',
        ),
        allowlist: const GuardAllowlist(
          fileExclusions: <FileExclusionEntry>[
            FileExclusionEntry(
              pattern: 'app/lib/src/design/components/currency_pill.dart',
              rule: 2,
              reason: '胶囊定义',
            ),
          ],
        ),
      );
      expect(violations, isEmpty);
    });
  });

  group('规则 3：输入后缀单位', () {
    test('正例：suffixText: currency?.unit ?? "" 命中', () {
      final violations = scanCurrencyDisplay(
        _mem(
          'app/lib/src/pages/accounts_page.dart',
          "suffixText: currency?.unit ?? '',",
        ),
      );
      expect(
        violations.where((v) => v.contains('accounts_page.dart:1 规则 3')),
        hasLength(1),
      );
    });

    test('负例：非币种后缀 periodDay/cycleExecuteCount/installmentPeriods 不命中', () {
      final violations = scanCurrencyDisplay(
        _mem(
          'app/lib/src/pages/cycles_page.dart',
          'suffix: s.periodDay, suffix: s.cycleExecuteCount, '
              'suffix: s.installmentPeriods,',
        ),
      );
      expect(violations, isEmpty);
    });

    test('负例：components 之外的目录不套用规则 3', () {
      final violations = scanCurrencyDisplay(
        _mem('app/lib/src/widgets/x.dart', 'suffixText: s.code,'),
      );
      expect(violations, isEmpty);
    });
  });

  group('规则 4：币种表达式 .code/.symbol', () {
    test('正例：白名单接收者与 helper 返回值命中', () {
      final reads = <String>[
        'final c = currency.code;',
        'final c = effective.symbol;',
        'final c = CurrencyScope.currencyOf(context).code;',
        'final c = displayCurrencyForBookDto(book).code;',
        'final c = targetCurrency?.code;',
      ];
      for (final src in reads) {
        final violations = scanCurrencyDisplay(
          _mem('app/lib/src/pages/x.dart', src),
        );
        expect(violations.single, contains('规则 4'), reason: src);
      }
    });

    test('负例：非币种 .code/.symbol 不命中', () {
      final src = '''
final a = FxException.code;
final b = issue.code;
final c = callback.code;
final d = e.code;
final f = error.code;
final g = item.symbol;
''';
      final violations = scanCurrencyDisplay(
        _mem('app/lib/src/pages/x.dart', src),
      );
      expect(violations, isEmpty);
    });
  });

  group('规则 5：.unit / unit:', () {
    test('正例：.unit 访问与 unit: 展示命中', () {
      final hits = scanCurrencyDisplay(
        _mem(
          'app/lib/src/pages/x.dart',
          'final a = currency?.unit;\nfinal b = unit: 1',
        ),
      );
      expect(hits.where((v) => v.contains('规则 5')), hasLength(2));
    });

    test('负例：united / unitText 不命中', () {
      final violations = scanCurrencyDisplay(
        _mem('app/lib/src/pages/x.dart', 'final united = unitText;'),
      );
      expect(violations, isEmpty);
    });
  });

  group('规则 6：字面量符号/ISO 代码（含 \$ 插值过滤）', () {
    test('正例：¥、raw \$12 / \$ USD、转义 \\\$、CNY 命中', () {
      final positives = <String>[
        "final a = '¥ 12';",
        r"final b = r'$12';",
        r"final c = r'$ USD';",
        r"final d = '\$';",
        "final e = 'CNY';",
        "final f = '共 ￥3 笔';",
      ];
      for (final src in positives) {
        final violations = scanCurrencyDisplay(
          _mem('app/lib/src/pages/x.dart', src),
        );
        expect(
          violations.where((v) => v.contains('规则 6')),
          isNotEmpty,
          reason: src,
        );
      }
    });

    test('负例：插值、\$identifier、raw 结尾锚点与普通文字不命中', () {
      final negatives = <String>[
        "final a = '共 \$count 笔';",
        "final b = '\${s.foo}';",
        r"final c = '$amount';",
        "final d = '''\n共 \${s.foo} 笔\n''';",
        r"final e = RegExp(r'0+$');",
        r"final f = RegExp(r'^\d+$');",
        r"final g = RegExp(r'^[A-Z]{3}$');",
        "final h = '日元';",
      ];
      for (final src in negatives) {
        final violations = scanCurrencyDisplay(
          _mem('app/lib/src/pages/x.dart', src),
        );
        expect(violations, isEmpty, reason: src);
      }
    });

    test('负例：注释中的 CNY/¥ 不命中', () {
      final violations = scanCurrencyDisplay(
        _mem('app/lib/src/pages/x.dart', '// 旧 CNY/¥ 说明\nfinal a = 1;'),
      );
      expect(violations, isEmpty);
    });

    test('正例：插值表达式里的 currency.code 仍按规则 4 命中', () {
      final violations = scanCurrencyDisplay(
        _mem('app/lib/src/pages/x.dart', "final a = '\${currency.code}';"),
      );
      expect(violations.single, contains('规则 4'));
    });

    test('file-exclusion：l10n.dart 含 CNY 不报，生成物跳过', () {
      const allowlist = GuardAllowlist(
        fileExclusions: <FileExclusionEntry>[
          FileExclusionEntry(
            pattern: 'app/lib/src/l10n.dart',
            rule: 6,
            reason: '历史/合法元数据文案',
          ),
        ],
      );
      final files = <String, String>{
        'app/lib/src/l10n.dart': "String get x => 'CNY';",
        'app/lib/src/rust/api.dart': "const x = 'USD';",
        'app/lib/src/frb_generated.dart': "const x = 'JPY';",
      };
      expect(scanCurrencyDisplay(files, allowlist: allowlist), isEmpty);
      final fake = scanCurrencyDisplay(
        _mem('app/lib/src/pages/x.dart', "const x = 'USD';"),
        allowlist: allowlist,
      );
      expect(fake.single, contains('x.dart:1 规则 6'));
    });
  });

  group('规则 7：记账页/数据源无币种选择与换算', () {
    test('正例：create_page 出现轮盘/换算调用命中', () {
      final violations = scanCurrencyDisplay(
        _mem(
          _createPagePath,
          'CurrencyWheelPicker.show(context: context);\n_pickCurrency();',
        ),
      );
      expect(violations.where((v) => v.contains('规则 7')), hasLength(2));
    });

    test('正例：create_data_source 出现 loadCurrencies/convertAmount 命中', () {
      final violations = scanCurrencyDisplay(
        _mem(_createDataSourcePath, 'Future<List> loadCurrencies() {}'),
      );
      expect(violations.single, contains('规则 7'));
    });

    test('负例：其他文件不在规则 7 扫描范围', () {
      final violations = scanCurrencyDisplay(
        _mem('app/lib/src/pages/create/other.dart', 'loadCurrencies();'),
      );
      expect(violations, isEmpty);
    });
  });

  group('allowlist line-allow schema 与登记一致性', () {
    test('正例：命中行带一致注释且登记在册时通过', () {
      const allowlist = GuardAllowlist(
        lineAllows: <LineAllowEntry>[
          LineAllowEntry(
            file: 'app/lib/src/pages/x.dart',
            line: 1,
            rule: 6,
            reason: '元数据',
          ),
        ],
      );
      final files = _mem(
        'app/lib/src/pages/x.dart',
        "final a = 'CNY'; // currency-display-allow: 元数据",
      );
      expect(scanCurrencyDisplay(files, allowlist: allowlist), isEmpty);
      expect(validateAllowlistSchema(allowlist, files), isEmpty);
    });

    test('未登记命中失败', () {
      final violations = scanCurrencyDisplay(
        _mem('app/lib/src/pages/x.dart', "final a = 'CNY';"),
      );
      expect(violations.single, contains('x.dart:1 规则 6 未登记命中'));
    });

    test('登记行对该规则不命中失败', () {
      const allowlist = GuardAllowlist(
        lineAllows: <LineAllowEntry>[
          LineAllowEntry(
            file: 'app/lib/src/pages/x.dart',
            line: 1,
            rule: 6,
            reason: '元数据',
          ),
        ],
      );
      final files = _mem('app/lib/src/pages/x.dart', 'final a = 1;');
      final violations = scanCurrencyDisplay(files, allowlist: allowlist);
      expect(violations.where((v) => v.contains('登记行对该规则不命中')), hasLength(1));
    });

    test('原因不符失败', () {
      const allowlist = GuardAllowlist(
        lineAllows: <LineAllowEntry>[
          LineAllowEntry(
            file: 'app/lib/src/pages/x.dart',
            line: 1,
            rule: 6,
            reason: '登记原因',
          ),
        ],
      );
      final files = _mem(
        'app/lib/src/pages/x.dart',
        "final a = 'CNY'; // currency-display-allow: 另一个原因",
      );
      final violations = scanCurrencyDisplay(files, allowlist: allowlist);
      expect(violations.any((v) => v.contains('原因不符')), isTrue);
    });

    test('行号不符失败', () {
      const allowlist = GuardAllowlist(
        lineAllows: <LineAllowEntry>[
          LineAllowEntry(
            file: 'app/lib/src/pages/x.dart',
            line: 2,
            rule: 6,
            reason: '元数据',
          ),
        ],
      );
      final files = _mem(
        'app/lib/src/pages/x.dart',
        "final a = 'CNY'; // currency-display-allow: 元数据\nfinal b = 1;",
      );
      final violations = scanCurrencyDisplay(files, allowlist: allowlist);
      expect(violations.any((v) => v.contains('x.dart:1 规则 6 未登记命中')), isTrue);
      expect(
        violations.any((v) => v.contains('x.dart:2 规则 6 登记行对该规则不命中')),
        isTrue,
      );
    });

    test('注释缺少登记也失败', () {
      final violations = scanCurrencyDisplay(
        _mem(
          'app/lib/src/pages/x.dart',
          'final a = 1; // currency-display-allow: 孤注',
        ),
      );
      expect(violations.single, contains('无对应命中或未登记'));
    });

    test('schema 校验：重复登记/越界/原因空/不允许的 file-exclusion', () {
      final files = _mem('app/lib/src/pages/x.dart', 'final a = 1;');
      final errors = validateAllowlistSchema(
        GuardAllowlist(
          lineAllows: const <LineAllowEntry>[
            LineAllowEntry(
              file: 'app/lib/src/pages/x.dart',
              line: 1,
              rule: 6,
              reason: 'a',
            ),
            LineAllowEntry(
              file: 'app/lib/src/pages/x.dart',
              line: 1,
              rule: 6,
              reason: 'b',
            ),
            LineAllowEntry(
              file: 'app/lib/src/pages/x.dart',
              line: 9,
              rule: 8,
              reason: '',
            ),
          ],
          fileExclusions: const <FileExclusionEntry>[
            FileExclusionEntry(
              pattern: 'app/lib/src/pages/charts_page.dart',
              rule: 6,
              reason: '试图豁免普通业务页',
            ),
            FileExclusionEntry(
              pattern: 'app/lib/src/pages/x.dart',
              rule: 1,
              reason: '规则 1 不允许整文件豁免',
            ),
          ],
        ),
        files,
      );
      expect(errors.any((e) => e.contains('重复登记')), isTrue);
      expect(errors.any((e) => e.contains('规则编号越界')), isTrue);
      expect(errors.any((e) => e.contains('原因为空')), isTrue);
      expect(
        errors.where((e) => e.contains('file-exclusion 不允许整文件豁免')),
        hasLength(2),
      );
    });

    test('schema 解析：markdown 表格读取与错误列数报错', () {
      const doc = '''
| 文件 | 行 | 规则 | 原因 |
|---|---|---|---|
| `app/lib/src/pages/x.dart` | 1 | 6 | 元数据 |

| 文件或 glob | 规则 | 原因 |
|---|---|---|
| `app/lib/src/l10n.dart` | 6 | 历史文案 |
''';
      final parsed = parseAllowlistMarkdown(doc);
      expect(parsed.lineAllows, hasLength(1));
      expect(parsed.lineAllows.single.file, 'app/lib/src/pages/x.dart');
      expect(parsed.lineAllows.single.line, 1);
      expect(parsed.lineAllows.single.rule, 6);
      expect(parsed.lineAllows.single.reason, '元数据');
      expect(parsed.fileExclusions, hasLength(1));
      expect(parsed.fileExclusions.single.pattern, 'app/lib/src/l10n.dart');
      expect(
        () => parseAllowlistMarkdown(
          '| 文件 | 行 | 规则 | 原因 |\n|---|---|---|---|\n| a | b | c |',
        ),
        throwsA(isA<FormatException>()),
      );
    });
  });

  group('仓库现状', () {
    late Directory root;
    late Map<String, String> files;
    late GuardAllowlist allowlist;

    setUpAll(() {
      root = _repoRoot();
      files = _readRepoLibSources(root);
      final doc = File(
        '${root.path}/docs/maintenance/currency-display-allowlist.md',
      );
      expect(doc.existsSync(), isTrue);
      allowlist = parseAllowlistMarkdown(doc.readAsStringSync());
    });

    test('旧组件/旧展示文件已删除', () {
      expect(
        File('${root.path}/app/lib/src/currency_display.dart').existsSync(),
        isFalse,
      );
      expect(
        File(
          '${root.path}/app/lib/src/design/components/currency_amount_block.dart',
        ).existsSync(),
        isFalse,
      );
    });

    test('allowlist schema 合法且覆盖全部允许的 file-exclusion', () {
      expect(validateAllowlistSchema(allowlist, files), isEmpty);
      final actual = <String>{
        for (final e in allowlist.fileExclusions) '${e.rule}|${e.pattern}',
      };
      final allowed = <String>{
        for (final entry in allowedFileExclusions.entries)
          for (final pattern in entry.value) '${entry.key}|$pattern',
      };
      expect(actual, allowed);
    });

    test('扫描 app/lib/src 无未登记违规', () {
      final violations = scanCurrencyDisplay(files, allowlist: allowlist);
      expect(violations, isEmpty, reason: violations.join('\n'));
    });
  });
}
