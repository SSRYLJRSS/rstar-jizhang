// 金额输入状态机与展示格式化（纯 Dart，无 Flutter 依赖；WP-12）。
//
// 逐条对齐 crates/rstar-android/src/amount.rs（WP-05 的 Rust 原版）：
// 内部一律 int 分（ADR-8），本模块只负责「按键序列 → 金额分值」的规范化，
// 禁止 f64——全部整数字符串拼接。单测见 test/amount_test.dart（移植 Rust 用例）。
//
// 多国货币（ADR-0077 §7 / ADR-0083）：小数位由币种驱动——0 位币种不接受小数点、
// 输入整数主单位按 `intPart * 100` 落分；2 位保持既有规则。展示用 [MoneyText]
// 恒输出纯数字，本文件只提供纯数值格式化（供输入框回显与计算器）。
library;

/// 两外位小数的缓冲区总长上限（整数最多 10 位 + 小数点 + 2 位小数）。
const int maxAmountLen = 13;

/// 0 位小数的缓冲区总长上限（整数最多 10 位）。
const int _maxAmountLenZeroDecimals = 10;

final RegExp _integerAmountPattern = RegExp(r'^\d+$');
final RegExp _decimalAmountPattern = RegExp(r'^\d+(\.\d{0,2})?$');

/// 金额输入状态。
///
/// 内部保存规范化十进制文本：至多一个小数点（仅 2 位币种）、小数至多两位、
/// 整数部分无前导零。空状态分值为 0（保存前由 UI 校验 `> 0`）。
class AmountInput {
  /// 创建金额输入状态。
  ///
  /// [decimals] 仅支持 0 或 2（币种表只允许这两档）。
  AmountInput({this.decimals = 2})
    : assert(decimals == 0 || decimals == 2, 'decimals 仅支持 0 或 2');

  /// 币种小数位（0 或 2）。
  final int decimals;

  String _buf = '';

  /// 是否处于负号状态。只有 [toggleSign] 会打开；空缓冲时不产生数值。
  bool _negative = false;

  /// 缓冲区长度上限：0 位 10、2 位 13。
  int get maxLength => decimals == 0 ? _maxAmountLenZeroDecimals : maxAmountLen;

  /// 空态展示文本：按小数位输出 `0.00` 或 `0`。
  String get emptyDisplay => formatCents(0, decimals: decimals);

  /// 清空（连同负号一起复位）。
  void clear() {
    _buf = '';
    _negative = false;
  }

  /// 是否为空（未输入任何有效数字；只按了 ± 仍算空）。
  bool get isEmpty => _buf.isEmpty;

  /// 当前是否带负号。
  bool get negative => _negative;

  /// 切换正负号。空缓冲时只记录状态，不影响 [cents] / [display]。
  void toggleSign() {
    _negative = !_negative;
  }

  /// 按下一个数字键（0-9），返回是否改变了状态。
  bool pushDigit(int d) {
    if (d < 0 || d > 9) return false;
    if (_buf.isEmpty) {
      // 首个数字：0 只作占位，非 0 直接进入
      _buf += d.toString();
      return true;
    }
    if (_buf == '0') {
      if (d == 0) return false; // "0" 上再按 0 保持占位
      _buf = d.toString();
      return true;
    }
    if (_buf.length >= maxLength) return false;
    final frac = fractionLen;
    if (frac != null && frac >= 2) return false; // 小数最多两位
    _buf += d.toString();
    return true;
  }

  /// 按下小数点，返回是否改变了状态；0 位币种拒绝小数点。
  bool pushDot() {
    if (decimals == 0) return false;
    if (_buf.contains('.')) return false;
    if (_buf.isEmpty) _buf += '0';
    _buf += '.';
    return true;
  }

  /// 按下退格，返回是否改变了状态。
  bool pushBackspace() {
    if (_buf.isEmpty) return false;
    _buf = _buf.substring(0, _buf.length - 1);
    return true;
  }

  /// 小数部分已输入的位数（无小数点时返回 null）。
  int? get fractionLen {
    final idx = _buf.indexOf('.');
    if (idx < 0) return null;
    return _buf.length - idx - 1;
  }

  /// 当前金额（分）。空状态返回 0（负号不影响空状态）。
  int get cents {
    if (_buf.isEmpty) return 0;
    if (decimals == 0) {
      final intCents = int.parse(_buf);
      final scaled = intCents * 100;
      if (scaled ~/ 100 != intCents) {
        return _negative ? -9223372036854775807 : 9223372036854775807;
      }
      return _negative ? -scaled : scaled;
    }
    final dot = _buf.indexOf('.');
    final intPart = dot < 0 ? _buf : _buf.substring(0, dot);
    final fracPart = dot < 0 ? '' : _buf.substring(dot + 1);
    final intCents = intPart.isEmpty ? 0 : int.parse(intPart);
    var fracCents = 0;
    for (var i = 0; i < fracPart.length && i < 2; i++) {
      fracCents += int.parse(fracPart[i]) * (i == 0 ? 10 : 1);
    }
    // 长度已上限（10 位整数），理论不溢出；防御性饱和对齐 Rust saturating_mul
    final scaled = intCents * 100;
    if (scaled ~/ 100 != intCents) {
      return _negative ? -9223372036854775807 : 9223372036854775807;
    }
    final value = scaled + fracCents;
    return _negative ? -value : value;
  }

  /// 输入框回显文本（原样回显用户输入；空时显示 `0`；负号前置）。
  String get display => _buf.isEmpty ? '0' : (_negative ? '-$_buf' : _buf);
}

/// 分 → 按小数位格式化的纯数值文本（无单位、无千分位）。
///
/// - 2 位：`12345` → `"123.45"`，`-7` → `"-0.07"`，`0` → `"0.00"`；
/// - 0 位：按 half-up（远离零）把分四舍五入到主单位：`12350` → `"124"`，
///   `-12345` → `"-123"`，`0` → `"0"`。
///
/// Dart 复刻 Rust `format_cents` 的整数拼接，不引入浮点。
String formatCents(int cents, {int decimals = 2}) {
  final neg = cents < 0;
  final abs = cents.abs();
  if (decimals == 0) {
    final q = abs ~/ 100;
    final r = abs % 100;
    final major = r >= 50 ? q + 1 : q;
    return '${neg ? '-' : ''}$major';
  }
  final frac = (abs % 100).toString().padLeft(2, '0');
  return '${neg ? '-' : ''}${abs ~/ 100}.$frac';
}

/// 把金额（分）灌入输入缓冲（编辑回填；对齐 Rust `CreatePage::push_cents`）：
/// 规范化成主单位文本 → 去掉多余的尾零与小数点 → 逐字符压入状态机。
///
/// 0 位币种按 half-up 取主单位整数；明细金额不变量为非负（存储层保证），
/// 防御性跳过负号。[decimals] 省略时沿用 [input] 自身的小数位。
void prefillCents(AmountInput input, int cents, {int? decimals}) {
  input.clear();
  final d = decimals ?? input.decimals;
  var txt = formatCents(cents, decimals: d);
  if (txt.contains('.')) {
    while (txt.endsWith('0')) {
      txt = txt.substring(0, txt.length - 1);
    }
    if (txt.endsWith('.')) {
      txt = txt.substring(0, txt.length - 1);
    }
  }
  for (final c in txt.split('')) {
    if (c == '.') {
      input.pushDot();
    } else if (c.codeUnitAt(0) >= 0x30 && c.codeUnitAt(0) <= 0x39) {
      input.pushDigit(c.codeUnitAt(0) - 0x30);
    }
    // 其它字符（负号）防御性跳过
  }
}

/// 统一金额文本解析：十进制主单位文本 → 分；非法/溢出返回 null。
///
/// - 先去掉千分位逗号，兼容 `1,000.00` 这类展示格式回填的输入；
/// - [decimals] 0：只接受整数（拒绝小数点与任何其他字符），按 `intPart * 100` 落分；
/// - [decimals] 2：接受最多两位小数（允许 `12.` 这种末尾小数点），超过两位或非数字返回 null；
/// - 默认拒绝前导 `-`（非负金额域）；仅显式 `allowNegative: true` 时接受负值（对账等有符号输入）；
///   空串、`-`、科学计数、空白内部字符一律 null；
/// - 结果必须落在 i64 分范围内，否则 null。
int? tryParseAmountText(
  String text, {
  int decimals = 2,
  bool allowNegative = false,
}) {
  final t = text.trim().replaceAll(',', '');
  if (t.isEmpty) return null;
  final negative = t.startsWith('-');
  if (negative && !allowNegative) return null;
  final body = negative ? t.substring(1) : t;
  if (body.isEmpty) return null;
  if (decimals == 0) {
    if (!_integerAmountPattern.hasMatch(body)) return null;
    final major = BigInt.tryParse(body);
    if (major == null) return null;
    return _withinI64(
      negative ? -(major * BigInt.from(100)) : major * BigInt.from(100),
    );
  }
  if (decimals != 2) return null;
  if (!_decimalAmountPattern.hasMatch(body)) return null;
  final parts = body.split('.');
  final major = BigInt.tryParse(parts[0]);
  if (major == null) return null;
  final fracStr = parts.length > 1 ? parts[1].padRight(2, '0') : '00';
  final frac = int.tryParse(fracStr.isEmpty ? '0' : fracStr);
  if (frac == null) return null;
  final total = major * BigInt.from(100) + BigInt.from(frac);
  return _withinI64(negative ? -total : total);
}

/// 均分金额（分）：返回 [parts] 份，[parts] <= 0 时返回空列表。
///
/// 2 位币种直接在分上 `~/` 与 `%`；0 位币种先折算主单位整数
/// （`totalCents ~/ 100`）再分配，保证各份预填成整数主单位后 parse 回分之和
/// 等于原额（避免按分均分后 half-up 四舍五入破坏合计）。余差归第一份。
List<int> splitEvenlyCents(int totalCents, int parts, {int decimals = 2}) {
  if (parts <= 0) return const <int>[];
  if (decimals == 0) {
    final totalMajor = totalCents ~/ 100;
    final base = totalMajor ~/ parts;
    final rest = totalMajor % parts;
    return <int>[
      for (var i = 0; i < parts; i++) (base + (i == 0 ? rest : 0)) * 100,
    ];
  }
  final base = totalCents ~/ parts;
  final rest = totalCents % parts;
  return <int>[for (var i = 0; i < parts; i++) base + (i == 0 ? rest : 0)];
}

int? _withinI64(BigInt value) {
  if (value > BigInt.from(9223372036854775807)) return null;
  if (value < BigInt.from(-9223372036854775808)) return null;
  return value.toInt();
}
