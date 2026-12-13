// 金额输入状态机与展示格式化（纯 Dart，无 Flutter 依赖；WP-12）。
//
// 逐条对齐 crates/rstar-android/src/amount.rs（WP-05 的 Rust 原版）：
// 内部一律 int 分（ADR-8），本模块只负责「按键序列 → 金额分值」的规范化，
// 禁止 f64——全部整数字符串拼接。单测见 test/amount_test.dart（移植 Rust 用例）。
library;

/// 缓冲区总长上限（整数最多 10 位 + 小数点 + 2 位小数），保证分值不溢出 int（i64）。
const int maxAmountLen = 13;

/// 金额输入状态。
///
/// 内部保存规范化十进制文本：至多一个小数点、小数至多两位、整数部分无前导零。
/// 空状态显示为 `0`、分值为 0（保存前由 UI 校验 `> 0`）。
class AmountInput {
  String _buf = '';

  /// 是否处于负号状态。只有 [toggleSign] 会打开；空缓冲时不产生数值。
  bool _negative = false;

  AmountInput();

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
    if (_buf.length >= maxAmountLen) return false;
    final frac = fractionLen;
    if (frac != null && frac >= 2) return false; // 小数最多两位
    _buf += d.toString();
    return true;
  }

  /// 按下小数点，返回是否改变了状态。
  bool pushDot() {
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

/// 分 → 元文案（固定两位小数）：`12345` → `"123.45"`，`-7` → `"-0.07"`，`0` → `"0.00"`。
///
/// Dart 复刻 Rust `format_cents`：取绝对值做 100 整除（元）/ 100 取余（分），
/// 负号前置、不借位——仅在展示层做整数字符串拼接，不引入浮点。
String formatCents(int cents) {
  final neg = cents < 0;
  final abs = cents.abs();
  final frac = (abs % 100).toString().padLeft(2, '0');
  return '${neg ? '-' : ''}${abs ~/ 100}.$frac';
}

/// 把金额（分）灌入输入缓冲（编辑回填；对齐 Rust `CreatePage::push_cents`）：
/// 规范化成元文本 → 去掉多余的尾零与小数点 → 逐字符压入状态机。
///
/// 明细金额不变量为非负（存储层保证）；防御性跳过负号。
void prefillCents(AmountInput input, int cents) {
  input.clear();
  var txt = formatCents(cents);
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
