// 原始 JSON/XML 扫描：汇率必须保持十进制原文，不经过 double/jsonDecode 数值。
//
// 扫描器只负责把结构拆成字符串、原文数字 token 与容器；汇率字符串原样交给
// Rust 解析，避免二进制浮点在中途改写汇率或丢精度。JSON 侧宽容空白、BOM、
// 字段顺序与未知字段，对语法、括号、字符串与数字写法严格；XML 侧识别 ECB
// daily 的 `<Cube time='...'>`、`<Cube currency='USD' rate='...'/>`（单/双引号），
// 并用标签栈校验开闭配对以拒绝截断/错配响应。XML 侧是所需 token 扫描而非完整
// XML 解析器（不解析实体、命名空间与 DTD）。
library;

import '../rust/api.dart' show FxCatalogEntryInput, FxQuoteInput;

/// JSON 允许的最大嵌套深度，防止损坏/恶意响应耗尽调用栈。
const int kFxJsonMaxDepth = 32;

/// 原始 JSON 值（数字只保留原文 token）。
sealed class FxJsonValue {
  const FxJsonValue();
}

/// JSON 字符串。
class FxJsonString extends FxJsonValue {
  /// 创建字符串值。
  const FxJsonString(this.value);

  /// 解码后的字符串。
  final String value;
}

/// JSON 数字（[raw] 为原始字面量，不转 num/double）。
class FxJsonNumber extends FxJsonValue {
  /// 创建数字值。
  const FxJsonNumber(this.raw);

  /// 原始数字字面量（可含小数点/指数，由下游决定是否接受）。
  final String raw;
}

/// JSON 布尔值。
class FxJsonBool extends FxJsonValue {
  /// 创建布尔值。
  const FxJsonBool(this.value);

  /// 值。
  final bool value;
}

/// JSON null。
class FxJsonNull extends FxJsonValue {
  /// 创建 null 值。
  const FxJsonNull();
}

/// JSON 数组。
class FxJsonArray extends FxJsonValue {
  /// 创建数组值。
  const FxJsonArray(this.items);

  /// 元素列表。
  final List<FxJsonValue> items;
}

/// JSON 对象（重复键后者覆盖前者，与常见 JSON 解析器一致）。
class FxJsonObject extends FxJsonValue {
  /// 创建对象值。
  const FxJsonObject(this.fields);

  /// 字段表。
  final Map<String, FxJsonValue> fields;
}

/// 解析整个 JSON 文档；语法不合法或尾部有残留数据时抛 [FormatException]。
FxJsonValue parseFxJson(String source) => _FxJsonParser(source).parseDocument();

class _FxJsonParser {
  _FxJsonParser(this.source);

  final String source;
  int _pos = 0;
  int _depth = 0;

  int get _length => source.length;

  Never _fail(String message) =>
      throw FormatException('FX JSON $message at $_pos');

  FxJsonValue parseDocument() {
    if (_length > 0 && source.codeUnitAt(0) == 0xFEFF) _pos = 1;
    _skipWhitespace();
    if (_pos >= _length) _fail('empty document');
    final value = _parseValue();
    _skipWhitespace();
    if (_pos != _length) _fail('trailing data');
    return value;
  }

  void _skipWhitespace() {
    while (_pos < _length) {
      final c = source.codeUnitAt(_pos);
      if (c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D) {
        _pos++;
      } else {
        break;
      }
    }
  }

  FxJsonValue _parseValue() {
    if (_pos >= _length) _fail('unexpected end');
    final c = source.codeUnitAt(_pos);
    switch (c) {
      case 0x7B: // {
        return _parseObject();
      case 0x5B: // [
        return _parseArray();
      case 0x22: // "
        return FxJsonString(_parseString());
      case 0x74: // t
        _expectLiteral('true');
        return const FxJsonBool(true);
      case 0x66: // f
        _expectLiteral('false');
        return const FxJsonBool(false);
      case 0x6E: // n
        _expectLiteral('null');
        return const FxJsonNull();
      case 0x2D: // -
        return _parseNumber();
      default:
        if (_isDigit(c)) return _parseNumber();
        _fail('unexpected character');
    }
  }

  void _expectLiteral(String literal) {
    if (_pos + literal.length > _length ||
        source.substring(_pos, _pos + literal.length) != literal) {
      _fail('invalid literal');
    }
    _pos += literal.length;
  }

  FxJsonObject _parseObject() {
    _enterContainer();
    _pos++; // {
    _skipWhitespace();
    final fields = <String, FxJsonValue>{};
    if (_pos < _length && source.codeUnitAt(_pos) == 0x7D) {
      _pos++;
      _depth--;
      return FxJsonObject(fields);
    }
    while (true) {
      _skipWhitespace();
      if (_pos >= _length || source.codeUnitAt(_pos) != 0x22) {
        _fail('object key must be a string');
      }
      final key = _parseString();
      _skipWhitespace();
      if (_pos >= _length || source.codeUnitAt(_pos) != 0x3A) {
        _fail('missing colon');
      }
      _pos++;
      _skipWhitespace();
      fields[key] = _parseValue();
      _skipWhitespace();
      if (_pos >= _length) _fail('unterminated object');
      final c = source.codeUnitAt(_pos);
      if (c == 0x2C) {
        _pos++;
        _skipWhitespace();
        if (_pos < _length && source.codeUnitAt(_pos) == 0x7D) {
          _fail('trailing comma');
        }
        continue;
      }
      if (c == 0x7D) {
        _pos++;
        _depth--;
        return FxJsonObject(fields);
      }
      _fail('expected comma or closing brace');
    }
  }

  FxJsonArray _parseArray() {
    _enterContainer();
    _pos++; // [
    _skipWhitespace();
    final items = <FxJsonValue>[];
    if (_pos < _length && source.codeUnitAt(_pos) == 0x5D) {
      _pos++;
      _depth--;
      return FxJsonArray(items);
    }
    while (true) {
      _skipWhitespace();
      items.add(_parseValue());
      _skipWhitespace();
      if (_pos >= _length) _fail('unterminated array');
      final c = source.codeUnitAt(_pos);
      if (c == 0x2C) {
        _pos++;
        _skipWhitespace();
        if (_pos < _length && source.codeUnitAt(_pos) == 0x5D) {
          _fail('trailing comma');
        }
        continue;
      }
      if (c == 0x5D) {
        _pos++;
        _depth--;
        return FxJsonArray(items);
      }
      _fail('expected comma or closing bracket');
    }
  }

  void _enterContainer() {
    _depth++;
    if (_depth > kFxJsonMaxDepth) _fail('nesting too deep');
  }

  String _parseString() {
    _pos++; // opening quote
    final out = StringBuffer();
    while (_pos < _length) {
      final c = source.codeUnitAt(_pos);
      if (c == 0x22) {
        _pos++;
        return out.toString();
      }
      if (c < 0x20) _fail('unescaped control character in string');
      if (c != 0x5C) {
        out.writeCharCode(c);
        _pos++;
        continue;
      }
      _pos++;
      if (_pos >= _length) _fail('unterminated escape');
      final esc = source.codeUnitAt(_pos);
      _pos++;
      switch (esc) {
        case 0x22:
          out.writeCharCode(0x22);
          break;
        case 0x5C:
          out.writeCharCode(0x5C);
          break;
        case 0x2F:
          out.writeCharCode(0x2F);
          break;
        case 0x62:
          out.writeCharCode(0x08);
          break;
        case 0x66:
          out.writeCharCode(0x0C);
          break;
        case 0x6E:
          out.writeCharCode(0x0A);
          break;
        case 0x72:
          out.writeCharCode(0x0D);
          break;
        case 0x74:
          out.writeCharCode(0x09);
          break;
        case 0x75:
          final unit = _readHex4();
          if (unit >= 0xD800 && unit <= 0xDBFF) {
            // 高代理项后紧跟 \uXXXX 低代理项时合并为一个码点。
            if (_pos + 6 <= _length &&
                source.codeUnitAt(_pos) == 0x5C &&
                source.codeUnitAt(_pos + 1) == 0x75) {
              final save = _pos;
              _pos += 2;
              final low = _readHex4();
              if (low >= 0xDC00 && low <= 0xDFFF) {
                final rune = 0x10000 + ((unit - 0xD800) << 10) + (low - 0xDC00);
                out.writeCharCode(rune);
                continue;
              }
              _pos = save;
            }
          }
          out.writeCharCode(unit);
          break;
        default:
          _fail('invalid escape');
      }
    }
    _fail('unterminated string');
  }

  int _readHex4() {
    if (_pos + 4 > _length) _fail('truncated unicode escape');
    var value = 0;
    for (var i = 0; i < 4; i++) {
      final c = source.codeUnitAt(_pos + i);
      final digit = _hexValue(c);
      if (digit < 0) _fail('invalid unicode escape');
      value = (value << 4) | digit;
    }
    _pos += 4;
    return value;
  }

  FxJsonNumber _parseNumber() {
    final start = _pos;
    if (source.codeUnitAt(_pos) == 0x2D) {
      _pos++;
      if (_pos >= _length) _fail('truncated number');
    }
    final first = source.codeUnitAt(_pos);
    if (first == 0x30) {
      _pos++;
      if (_pos < _length && _isDigit(source.codeUnitAt(_pos))) {
        _fail('leading zero in number');
      }
    } else if (first >= 0x31 && first <= 0x39) {
      _pos++;
      while (_pos < _length && _isDigit(source.codeUnitAt(_pos))) {
        _pos++;
      }
    } else {
      _fail('invalid number');
    }
    if (_pos < _length && source.codeUnitAt(_pos) == 0x2E) {
      _pos++;
      if (_pos >= _length || !_isDigit(source.codeUnitAt(_pos))) {
        _fail('missing fraction digits');
      }
      while (_pos < _length && _isDigit(source.codeUnitAt(_pos))) {
        _pos++;
      }
    }
    if (_pos < _length) {
      final e = source.codeUnitAt(_pos);
      if (e == 0x65 || e == 0x45) {
        _pos++;
        if (_pos < _length) {
          final sign = source.codeUnitAt(_pos);
          if (sign == 0x2B || sign == 0x2D) _pos++;
        }
        if (_pos >= _length || !_isDigit(source.codeUnitAt(_pos))) {
          _fail('missing exponent digits');
        }
        while (_pos < _length && _isDigit(source.codeUnitAt(_pos))) {
          _pos++;
        }
      }
    }
    return FxJsonNumber(source.substring(start, _pos));
  }
}

bool _isDigit(int c) => c >= 0x30 && c <= 0x39;

int _hexValue(int c) {
  if (c >= 0x30 && c <= 0x39) return c - 0x30;
  if (c >= 0x41 && c <= 0x46) return c - 0x37;
  if (c >= 0x61 && c <= 0x66) return c - 0x57;
  return -1;
}

/// 校验 `YYYY-MM-DD` 是否为真实存在的日历日期。
bool isValidIsoDate(String raw) => parseIsoDateOnly(raw) != null;

/// 解析 `YYYY-MM-DD` 为本地零点；非法返回 null。
DateTime? parseIsoDateOnly(String raw) {
  if (raw.length != 10) return null;
  if (raw.codeUnitAt(4) != 0x2D || raw.codeUnitAt(7) != 0x2D) return null;
  for (var i = 0; i < 10; i++) {
    if (i == 4 || i == 7) continue;
    final c = raw.codeUnitAt(i);
    if (c < 0x30 || c > 0x39) return null;
  }
  final year = int.parse(raw.substring(0, 4));
  final month = int.parse(raw.substring(5, 7));
  final day = int.parse(raw.substring(8, 10));
  if (year < 1 || month < 1 || month > 12 || day < 1) return null;
  final maxDay = _daysInMonth(year, month);
  if (day > maxDay) return null;
  return DateTime(year, month, day);
}

int _daysInMonth(int year, int month) {
  const days = <int>[31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31];
  if (month == 2) {
    final leap = (year % 4 == 0 && year % 100 != 0) || year % 400 == 0;
    return leap ? 29 : 28;
  }
  return days[month - 1];
}

/// 把本地日期格式化为 `YYYY-MM-DD`。
String formatIsoDate(DateTime date) {
  final y = date.year.toString().padLeft(4, '0');
  final m = date.month.toString().padLeft(2, '0');
  final d = date.day.toString().padLeft(2, '0');
  return '$y-$m-$d';
}

/// ECB daily XML 中的一条报价。
class EcbXmlQuote {
  /// 创建报价。
  const EcbXmlQuote({required this.currency, required this.rateDecimal});

  /// 币种代码。
  final String currency;

  /// 汇率十进制原文。
  final String rateDecimal;
}

/// ECB daily XML 解析结果（[date] 为 `<Cube time='...'>` 的日期，缺失为空串）。
class EcbXmlDaily {
  /// 创建解析结果。
  const EcbXmlDaily({required this.date, required this.quotes});

  /// 报价日期 `YYYY-MM-DD`。
  final String date;

  /// 报价列表（按出现顺序去重）。
  final List<EcbXmlQuote> quotes;
}

/// 扫描 ECB eurofxref daily XML 的 `<Cube>` 标签；结构损坏时抛 [FormatException]。
EcbXmlDaily parseEcbDailyXml(String xml) {
  final length = xml.length;
  var pos = 0;
  String? date;
  final quotes = <EcbXmlQuote>[];
  final seen = <String>{};
  final tagStack = <String>[];
  while (pos < length) {
    final lt = xml.indexOf('<', pos);
    if (lt < 0) break;
    if (xml.startsWith('<!--', lt)) {
      final end = xml.indexOf('-->', lt + 4);
      if (end < 0) throw const FormatException('unterminated XML comment');
      pos = end + 3;
      continue;
    }
    if (xml.startsWith('<?', lt)) {
      final end = xml.indexOf('?>', lt + 2);
      if (end < 0) {
        throw const FormatException('unterminated processing instruction');
      }
      pos = end + 2;
      continue;
    }
    if (xml.startsWith('<![CDATA[', lt)) {
      final end = xml.indexOf(']]>', lt + 9);
      if (end < 0) throw const FormatException('unterminated CDATA');
      pos = end + 3;
      continue;
    }
    if (xml.startsWith('<!', lt)) {
      final end = xml.indexOf('>', lt + 2);
      if (end < 0) throw const FormatException('unterminated declaration');
      pos = end + 1;
      continue;
    }
    if (xml.startsWith('</', lt)) {
      var i = lt + 2;
      if (i >= length || !_isXmlNameChar(xml.codeUnitAt(i))) {
        throw const FormatException('invalid closing XML tag');
      }
      while (i < length && _isXmlNameChar(xml.codeUnitAt(i))) {
        i++;
      }
      final closeName = xml.substring(lt + 2, i);
      while (i < length && _isXmlSpace(xml.codeUnitAt(i))) {
        i++;
      }
      if (i >= length || xml.codeUnitAt(i) != 0x3E) {
        throw const FormatException('unterminated closing XML tag');
      }
      if (tagStack.isEmpty || tagStack.last != closeName) {
        throw const FormatException('mismatched closing XML tag');
      }
      tagStack.removeLast();
      pos = i + 1;
      continue;
    }
    var i = lt + 1;
    if (i >= length || !_isXmlNameChar(xml.codeUnitAt(i))) {
      throw const FormatException('invalid XML tag name');
    }
    while (i < length && _isXmlNameChar(xml.codeUnitAt(i))) {
      i++;
    }
    final tagName = xml.substring(lt + 1, i);
    final attrs = <String, String>{};
    var selfClosing = false;
    while (true) {
      while (i < length && _isXmlSpace(xml.codeUnitAt(i))) {
        i++;
      }
      if (i >= length) throw const FormatException('unterminated XML tag');
      final c = xml.codeUnitAt(i);
      if (c == 0x3E) {
        i++;
        break;
      }
      if (c == 0x2F) {
        if (i + 1 >= length || xml.codeUnitAt(i + 1) != 0x3E) {
          throw const FormatException('invalid self-closing XML tag');
        }
        selfClosing = true;
        i += 2;
        break;
      }
      final nameStart = i;
      while (i < length && _isXmlNameChar(xml.codeUnitAt(i))) {
        i++;
      }
      if (i == nameStart) {
        throw const FormatException('invalid XML attribute');
      }
      final attrName = xml.substring(nameStart, i);
      while (i < length && _isXmlSpace(xml.codeUnitAt(i))) {
        i++;
      }
      if (i >= length || xml.codeUnitAt(i) != 0x3D) {
        throw const FormatException('XML attribute missing =');
      }
      i++;
      while (i < length && _isXmlSpace(xml.codeUnitAt(i))) {
        i++;
      }
      if (i >= length) {
        throw const FormatException('XML attribute missing quote');
      }
      final quote = xml.codeUnitAt(i);
      if (quote != 0x22 && quote != 0x27) {
        throw const FormatException('XML attribute must be quoted');
      }
      i++;
      final valueStart = i;
      while (i < length && xml.codeUnitAt(i) != quote) {
        if (xml.codeUnitAt(i) == 0x3C) {
          throw const FormatException('invalid character in XML attribute');
        }
        i++;
      }
      if (i >= length) {
        throw const FormatException('unterminated XML attribute value');
      }
      final value = xml.substring(valueStart, i);
      i++;
      if (attrs.containsKey(attrName)) {
        throw const FormatException('duplicate XML attribute');
      }
      attrs[attrName] = value;
    }
    pos = i;
    if (!selfClosing) tagStack.add(tagName);
    if (tagName != 'Cube') continue;
    final time = attrs['time'];
    if (time != null && time.isNotEmpty) {
      if (date != null && date != time) {
        throw const FormatException('conflicting Cube time');
      }
      date = time;
    }
    final hasCurrency = attrs.containsKey('currency');
    final hasRate = attrs.containsKey('rate');
    if (!hasCurrency && !hasRate) continue;
    if (!hasCurrency || !hasRate) {
      throw const FormatException('incomplete Cube quote');
    }
    final currency = attrs['currency']!.trim();
    final rate = attrs['rate']!.trim();
    if (currency.isEmpty || rate.isEmpty) {
      throw const FormatException('empty Cube quote');
    }
    if (!seen.add(currency.toUpperCase())) continue;
    quotes.add(EcbXmlQuote(currency: currency, rateDecimal: rate));
  }
  if (tagStack.isNotEmpty) {
    throw FormatException('unclosed XML tag: ${tagStack.last}');
  }
  return EcbXmlDaily(date: date ?? '', quotes: quotes);
}

bool _isXmlNameChar(int c) {
  return (c >= 0x30 && c <= 0x39) ||
      (c >= 0x41 && c <= 0x5A) ||
      (c >= 0x61 && c <= 0x7A) ||
      c == 0x5F ||
      c == 0x2D ||
      c == 0x2E ||
      c == 0x3A;
}

bool _isXmlSpace(int c) => c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D;

/// 扫描 JSON 对象数组并构造 Frankfurter 报价（只取 `date/base/quote/rate`）。
///
/// 顶层不是数组或 JSON 语法损坏时抛 [FormatException]；单条元素缺字段/类型不对/
/// 非 CNY 基准时跳过，不因一条坏数据丢弃整批报价。
List<FxQuoteInput> scanFrankfurterRatesJson(String body) {
  final root = parseFxJson(body);
  if (root is! FxJsonArray) {
    throw const FormatException('FX JSON rates root must be an array');
  }
  final out = <FxQuoteInput>[];
  for (final item in root.items) {
    if (item is! FxJsonObject) continue;
    final fields = item.fields;
    final dateValue = fields['date'];
    final baseValue = fields['base'];
    final quoteValue = fields['quote'];
    final rateValue = fields['rate'];
    if (dateValue is! FxJsonString ||
        baseValue is! FxJsonString ||
        quoteValue is! FxJsonString) {
      continue;
    }
    if (baseValue.value != 'CNY') continue;
    final String rateRaw;
    if (rateValue is FxJsonNumber) {
      rateRaw = rateValue.raw;
    } else if (rateValue is FxJsonString) {
      // 容忍字符串形态的十进制原文，仍不经过 double。
      rateRaw = rateValue.value;
    } else {
      continue;
    }
    final quote = quoteValue.value.trim();
    final date = dateValue.value.trim();
    if (quote.isEmpty || date.isEmpty) continue;
    out.add(
      FxQuoteInput(quoteCode: quote, rateDecimal: rateRaw, rateDate: date),
    );
  }
  return out;
}

/// 扫描 Frankfurter `/v2/currencies` 目录并过滤（type/代码形状/名称/有效期）。
///
/// 只输出交给 Rust `fx_merge_catalog` 的 `code/name/symbol`；小数位白名单在 Rust。
List<FxCatalogEntryInput> scanFrankfurterCatalogJson(
  String body, {
  required String todayIso,
}) {
  if (!isValidIsoDate(todayIso)) {
    throw ArgumentError.value(todayIso, 'todayIso', 'must be YYYY-MM-DD');
  }
  final root = parseFxJson(body);
  if (root is! FxJsonArray) {
    throw const FormatException('FX JSON catalog root must be an array');
  }
  final today = parseIsoDateOnly(todayIso)!;
  final entries = <FxCatalogEntryInput>[];
  final seen = <String>{};
  for (final item in root.items) {
    if (item is! FxJsonObject) continue;
    final fields = item.fields;
    final typeValue = fields['type'];
    if (typeValue is! FxJsonString || typeValue.value != 'currency') continue;
    final codeValue = fields['iso_code'];
    if (codeValue is! FxJsonString) continue;
    final code = codeValue.value.trim();
    if (!RegExp(r'^[A-Z]{3}$').hasMatch(code)) continue;
    final nameValue = fields['name'];
    if (nameValue is! FxJsonString) continue;
    final name = nameValue.value.trim();
    if (name.isEmpty) continue;
    final symbolValue = fields['symbol'];
    String symbol;
    if (symbolValue == null || symbolValue is FxJsonNull) {
      symbol = '';
    } else if (symbolValue is FxJsonString) {
      symbol = symbolValue.value.trim();
    } else {
      continue;
    }
    final startText = _optionalCatalogDate(fields['start_date']);
    final endText = _optionalCatalogDate(fields['end_date']);
    if (startText == _invalidDate || endText == _invalidDate) continue;
    if (startText != null && startText.isNotEmpty) {
      final start = parseIsoDateOnly(startText)!;
      if (today.isBefore(start)) continue;
    }
    if (endText != null && endText.isNotEmpty) {
      final end = parseIsoDateOnly(endText)!;
      if (today.isAfter(end)) continue;
    }
    if (!seen.add(code)) continue;
    entries.add(FxCatalogEntryInput(code: code, name: name, symbol: symbol));
  }
  return entries;
}

/// 可选日期字段哨兵：区分「缺失（null）」与「非法日期」。
const String _invalidDate = '\u0000invalid';

String? _optionalCatalogDate(Object? value) {
  if (value == null || value is FxJsonNull) return null;
  if (value is! FxJsonString) return _invalidDate;
  final raw = value.value.trim();
  if (raw.isEmpty) return null;
  if (!isValidIsoDate(raw)) return _invalidDate;
  return raw;
}
