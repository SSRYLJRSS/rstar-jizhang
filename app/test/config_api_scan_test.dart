// config API 键扫描 + 动态样本（ADR-0112 §2）：扫描 Dart 配置读写实参中的
// 字面量/常量/模板，全部必须登记在 Rust `config_domain.rs` 唯一状态机；
// 动态参数靠运行时 fail-closed，并用跨前缀合成样本验证分类边界。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

String _readFirst(List<String> candidates) {
  for (final path in candidates) {
    final file = File(path);
    if (file.existsSync()) return file.readAsStringSync();
  }
  throw StateError('file not found: ${candidates.join(' | ')}');
}

String _readConfigDomainSource() => _readFirst(<String>[
  '../crates/rstar-storage/src/config_domain.rs',
  'crates/rstar-storage/src/config_domain.rs',
]);

List<String> _extractRustArray(String source, String name) {
  final match = RegExp(
    'pub const $name: &\\[&str\\] = &\\[(.*?)\\n\\];',
    dotAll: true,
  ).firstMatch(source);
  if (match == null) throw StateError('missing array: $name');
  return RegExp(r'"([^"]+)"')
      .allMatches(match.group(1)!)
      .map((m) => m.group(1)!)
      .toList();
}

String _stripComments(String text) {
  final out = StringBuffer();
  String? quote;
  var i = 0;
  while (i < text.length) {
    final ch = text[i];
    if (quote != null) {
      out.write(ch);
      if (ch == r'\' && i + 1 < text.length) {
        out.write(text[i + 1]);
        i += 2;
        continue;
      }
      if (ch == quote) quote = null;
      i++;
      continue;
    }
    if (ch == "'" || ch == '"') {
      quote = ch;
      out.write(ch);
      i++;
      continue;
    }
    if (ch == '/' && i + 1 < text.length && text[i + 1] == '/') {
      while (i < text.length && text[i] != '\n') {
        i++;
      }
      continue;
    }
    if (ch == '/' && i + 1 < text.length && text[i + 1] == '*') {
      i += 2;
      while (i + 1 < text.length && !(text[i] == '*' && text[i + 1] == '/')) {
        i++;
      }
      i += 2;
      continue;
    }
    out.write(ch);
    i++;
  }
  return out.toString();
}

String _unquote(String raw) {
  final inner = raw.substring(1, raw.length - 1);
  return inner
      .replaceAll(r"\'", "'")
      .replaceAll(r'\"', '"')
      .replaceAll(r'\\', r'\');
}

int _matchingParen(String text, int open) {
  var depth = 0;
  String? quote;
  for (var i = open; i < text.length; i++) {
    final ch = text[i];
    if (quote != null) {
      if (ch == r'\') {
        i++;
      } else if (ch == quote) {
        quote = null;
      }
      continue;
    }
    if (ch == "'" || ch == '"') {
      quote = ch;
    } else if (ch == '(') {
      depth++;
    } else if (ch == ')') {
      depth--;
      if (depth == 0) return i;
    }
  }
  return -1;
}

bool _isIdent(String ch) => RegExp(r'[A-Za-z0-9_]').hasMatch(ch);

String? _extractKeyExpr(String call) {
  var depth = 0;
  String? quote;
  for (var i = 0; i < call.length; i++) {
    final ch = call[i];
    if (quote != null) {
      if (ch == r'\') {
        i++;
      } else if (ch == quote) {
        quote = null;
      }
      continue;
    }
    if (ch == "'" || ch == '"') {
      quote = ch;
      continue;
    }
    if (ch == '(' || ch == '[' || ch == '{') {
      depth++;
      continue;
    }
    if (ch == ')' || ch == ']' || ch == '}') {
      depth--;
      continue;
    }
    if (depth == 0 &&
        call.startsWith('key', i) &&
        (i == 0 || !_isIdent(call[i - 1]))) {
      var j = i + 3;
      while (j < call.length && call[j] == ' ') {
        j++;
      }
      if (j >= call.length || call[j] != ':') continue;
      j++;
      final start = j;
      var exprDepth = 0;
      String? exprQuote;
      for (; j < call.length; j++) {
        final c = call[j];
        if (exprQuote != null) {
          if (c == r'\') {
            j++;
          } else if (c == exprQuote) {
            exprQuote = null;
          }
          continue;
        }
        if (c == "'" || c == '"') {
          exprQuote = c;
        } else if (c == '(' || c == '[' || c == '{') {
          exprDepth++;
        } else if (c == ')' || c == ']' || c == '}') {
          exprDepth--;
        } else if (c == ',' && exprDepth == 0) {
          return call.substring(start, j).trim();
        }
      }
      return call.substring(start).trim();
    }
  }
  return null;
}

class _ResolvedKey {
  const _ResolvedKey.literal(this.value) : prefix = false, isDynamic = false;
  const _ResolvedKey.prefix(this.value) : prefix = true, isDynamic = false;
  const _ResolvedKey.dynamic(this.value) : prefix = false, isDynamic = true;

  final String value;
  final bool prefix;
  final bool isDynamic;
}

_ResolvedKey _resolveLiteral(String raw) {
  final value = _unquote(raw);
  if (!value.contains(r'$')) return _ResolvedKey.literal(value);
  final pre = value.substring(0, value.indexOf(r'$'));
  if (pre.isEmpty) return _ResolvedKey.dynamic(raw);
  return _ResolvedKey.prefix(pre);
}

_ResolvedKey _resolveExpr(
  String expr,
  Map<String, String?> consts,
  String fileSource,
) {
  var trimmed = expr.trim();
  if (trimmed.startsWith('(') && trimmed.endsWith(')')) {
    trimmed = trimmed.substring(1, trimmed.length - 1).trim();
  }
  if (trimmed.length >= 2 &&
      (trimmed[0] == "'" || trimmed[0] == '"') &&
      trimmed[trimmed.length - 1] == trimmed[0]) {
    return _resolveLiteral(trimmed);
  }
  final ident = RegExp(r'^(?:[A-Za-z_]\w*\.)?([A-Za-z_]\w*)$')
      .firstMatch(trimmed);
  if (ident != null) {
    final raw = consts[ident.group(1)!];
    if (raw != null) return _resolveLiteral(raw);
    return _ResolvedKey.dynamic(trimmed);
  }
  final helper = RegExp(r'^([A-Za-z_]\w*)\s*\([^()]*\)$').firstMatch(trimmed);
  if (helper != null) {
    final name = RegExp.escape(helper.group(1)!);
    final body = RegExp(
      '\\b$name\\s*\\([^)]*\\)\\s*(?:=>|\\{\\s*return)\\s*([\'"][^\'"]*[\'"])',
    ).firstMatch(fileSource);
    if (body != null) return _resolveLiteral(body.group(1)!);
  }
  return _ResolvedKey.dynamic(trimmed);
}

void main() {
  test('Dart config API 键扫描全部登记在 config_domain 状态机', () {
    final domainSource = _readConfigDomainSource();
    final settings = _extractRustArray(
      domainSource,
      'SETTINGS_CONFIG_EXACT_KEYS',
    ).toSet();
    final ledger = _extractRustArray(
      domainSource,
      'LEDGER_CONFIG_EXACT_KEYS',
    ).toSet();
    final ledgerPrefixes = _extractRustArray(
      domainSource,
      'LEDGER_CONFIG_PREFIXES',
    );
    final excluded = _extractRustArray(
      domainSource,
      'EXCLUDED_CONFIG_EXACT_KEYS',
    ).toSet();
    final excludedPrefixes = _extractRustArray(
      domainSource,
      'EXCLUDED_CONFIG_PREFIXES',
    );

    final rootCandidates = <String>['lib/src', '../app/lib/src'];
    Directory? root;
    for (final candidate in rootCandidates) {
      final dir = Directory(candidate);
      if (dir.existsSync()) {
        root = dir;
        break;
      }
    }
    expect(root, isNotNull, reason: 'app/lib/src not found');
    final files =
        root!
            .listSync(recursive: true)
            .whereType<File>()
            .where((f) => f.path.endsWith('.dart'))
            .where((f) => !f.path.replaceAll(r'\', '/').contains('/rust/'))
            .toList()
          ..sort((a, b) => a.path.compareTo(b.path));
    expect(files, isNotEmpty);

    final sources = <String, String>{
      for (final file in files)
        file.path: _stripComments(file.readAsStringSync()),
    };
    final consts = <String, String?>{};
    final constPattern = RegExp(
      r'''^\s*(?:static\s+)?(?:const|final)\s+(?:String\s+)?([A-Za-z_]\w*)\s*=\s*(['"][^'"]*['"])\s*;''',
      multiLine: true,
    );
    for (final text in sources.values) {
      for (final match in constPattern.allMatches(text)) {
        final name = match.group(1)!;
        final value = match.group(2)!;
        if (consts.containsKey(name) && consts[name] != value) {
          consts[name] = null;
        } else {
          consts[name] = value;
        }
      }
    }

    final literals = <String>{};
    final prefixes = <String>{};
    final violations = <String>[];
    final callPattern = RegExp(r'\b(?:get|set)Config\s*\(');
    for (final entry in sources.entries) {
      final text = entry.value;
      for (final match in callPattern.allMatches(text)) {
        final open = match.end - 1;
        final close = _matchingParen(text, open);
        if (close < 0) continue;
        final call = text.substring(open + 1, close);
        final expr = _extractKeyExpr(call);
        if (expr == null) continue;
        final resolved = _resolveExpr(expr, consts, text);
        if (resolved.isDynamic) continue;
        final line = '\n'.allMatches(text.substring(0, match.start)).length + 1;
        if (resolved.prefix) {
          prefixes.add(resolved.value);
          final known = <String>[...ledgerPrefixes, ...excludedPrefixes].any(
            (p) =>
                resolved.value.startsWith(p) &&
                resolved.value.length >= p.length,
          );
          if (!known) {
            violations.add('${entry.key}:$line 未登记独立前缀 ${resolved.value}');
          }
        } else {
          final value = resolved.value;
          literals.add(value);
          final known =
              excluded.contains(value) ||
              excludedPrefixes.any(value.startsWith) ||
              settings.contains(value) ||
              ledger.contains(value) ||
              ledgerPrefixes.any(value.startsWith);
          if (!known) {
            violations.add('${entry.key}:$line 未登记键 $value');
          }
        }
      }
    }

    expect(violations, isEmpty, reason: violations.join('\n'));
    expect(
      literals,
      containsAll(<String>[
        'theme_mode',
        'create_default_kind',
        'hide_amount',
        'ui_report_preset',
        'ui_report_views',
        'alipan_auto',
        'cloud_plain_upload_ack',
      ]),
    );
    expect(
      prefixes,
      containsAll(<String>['saved_filters_', 'search_history_', 'holiday_']),
    );
    expect(literals.length, greaterThanOrEqualTo(40));
  });

  test('动态键跨前缀合成样本分类边界', () {
    final domainSource = _readConfigDomainSource();
    final settings = _extractRustArray(
      domainSource,
      'SETTINGS_CONFIG_EXACT_KEYS',
    ).toSet();
    final ledger = _extractRustArray(
      domainSource,
      'LEDGER_CONFIG_EXACT_KEYS',
    ).toSet();
    final ledgerPrefixes = _extractRustArray(
      domainSource,
      'LEDGER_CONFIG_PREFIXES',
    );
    final excluded = _extractRustArray(
      domainSource,
      'EXCLUDED_CONFIG_EXACT_KEYS',
    ).toSet();
    final excludedPrefixes = _extractRustArray(
      domainSource,
      'EXCLUDED_CONFIG_PREFIXES',
    );
    String? domainOf(String key) {
      if (excluded.contains(key) || excludedPrefixes.any(key.startsWith)) {
        return 'excluded';
      }
      if (settings.contains(key)) return 'settings';
      if (ledger.contains(key) || ledgerPrefixes.any(key.startsWith)) {
        return 'ledger';
      }
      return null;
    }

    const expected = <String, String?>{
      'auto_event:old-v1': 'excluded',
      'auto_event:v2:event': 'excluded',
      'auto_confirmed:1': 'excluded',
      'auto_claim:1': 'excluded',
      'auto_xchan:pkg': 'excluded',
      'auto_rp:v1:abc': 'excluded',
      'auto_draft:1': 'ledger',
      'auto_draft_row:1': 'excluded',
      'auto_draft_book_deleted1': 'excluded',
      'cloud_plain_upload_ack': 'excluded',
      'alipan_token_bundle': 'excluded',
      'alipan_auto': 'settings',
      'fx_recent_currency_ids': 'ledger',
      'saved_filters_1': 'ledger',
      'search_history_1': 'ledger',
      'create_default_account_7': 'ledger',
      'book_icon_3': 'ledger',
      'import_fp:1:abcdef': 'ledger',
      'report_month_note:2026-01': 'ledger',
      'holiday_2026': 'excluded',
      'ocr_draft_x': 'excluded',
      'backup_db_kept': 'excluded',
      'photo_sync_last_ms': 'excluded',
      'ui_report_preset': 'settings',
      'ui_report_future': null,
      'ui_report_': null,
      'future_setting': null,
    };
    for (final entry in expected.entries) {
      expect(domainOf(entry.key), entry.value, reason: entry.key);
    }
  });
}
