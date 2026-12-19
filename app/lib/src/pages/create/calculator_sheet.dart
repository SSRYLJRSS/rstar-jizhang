// 小计算器弹层（WP-18）：2×2 运算符（+ − × ÷），整数分计算，结果回填金额。
//
// 口径（docs/ui-spec/04-spec-create.md）：
// - 只用 [AmountInput]（i64 分）与 BigInt 中间量，**禁浮点**；
// - 乘：分 × 分 ÷ 100（截断）；除：分 × 100 ÷ 分（截断），除数为 0 给出错误提示；
// - 「填入金额」把结果（> 0）回传调用方；取消返回 null。
library;

import 'package:material_ui/material_ui.dart';

import '../../amount.dart';
import '../../currency.dart';
import '../../design/components/money_text.dart';
import '../../design/tokens.dart';
import '../../l10n.dart';

/// 小计算器：`CalculatorSheet.show(context: ...)` → 结果分值（取消为 null）。
abstract final class CalculatorSheet {
  /// 打开计算器弹层。
  ///
  /// [initialCents] > 0 时预填当前金额；[currency] 显式指定账本有效币种
  /// （跨账本编辑时避免沿用全局作用域币种）。
  static Future<int?> show({
    required BuildContext context,
    int initialCents = 0,
    CurrencyInfo? currency,
  }) {
    return showModalBottomSheet<int>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Tokens.transparent,
      barrierColor: Tokens.scrim,
      sheetAnimationStyle: const AnimationStyle(
        duration: Tokens.sheetDuration,
        curve: Tokens.pageCurve,
      ),
      builder: (_) =>
          _CalculatorBody(initialCents: initialCents, currency: currency),
    );
  }
}

/// 计算器主体（状态全在整数分域内）。
class _CalculatorBody extends StatefulWidget {
  const _CalculatorBody({this.initialCents = 0, this.currency});

  final int initialCents;
  final CurrencyInfo? currency;

  @override
  State<_CalculatorBody> createState() => _CalculatorBodyState();
}

class _CalculatorBodyState extends State<_CalculatorBody> {
  /// 已确定的左操作数（分）。
  int _lhs = 0;

  /// 待执行运算符（null = 尚未选）。
  String? _op;

  /// 当前输入的右操作数 / 单操作数。
  AmountInput _input = AmountInput();
  CurrencyInfo? _currency;
  bool _ready = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final next = widget.currency ?? CurrencyScope.maybeCurrencyOf(context);
    _currency = next;
    final d = next?.decimals ?? 2;
    if (!_ready) {
      _ready = true;
      _input = AmountInput(decimals: d);
      if (widget.initialCents > 0) {
        prefillCents(_input, widget.initialCents, decimals: d);
      }
      return;
    }
    if (_input.decimals == d) return;
    final old = _input;
    final rebuilt = AmountInput(decimals: d);
    if (!old.isEmpty) {
      prefillCents(rebuilt, old.cents, decimals: d);
      if (old.negative && !rebuilt.isEmpty) rebuilt.toggleSign();
    }
    _input = rebuilt;
  }

  /// 「=」的结果（非空时展示结果，继续输入则重新开始）。
  int? _result;

  /// 错误提示（如除以 0 / 溢出）。
  String? _error;

  /// i64 上限（金额上限，溢出时报错误提示）。
  static final BigInt _i64Max = BigInt.from(9223372036854775807);
  static final BigInt _i64Min = BigInt.from(-9223372036854775807);

  /// 当前展示文本。
  String get _display {
    final result = _result;
    if (result != null) {
      return moneyTextOf(result, currency: _currency);
    }
    final op = _op;
    if (op == null) return _input.display;
    final rhs = _input.isEmpty ? '' : ' ${_input.display}';
    return '${moneyTextOf(_lhs, currency: _currency)} $op$rhs';
  }

  /// 按数字键。
  void _pushDigit(int d) {
    setState(() {
      _error = null;
      if (_result != null) {
        // 「=」之后再按数字 = 开始新算式
        _result = null;
        _op = null;
        _lhs = 0;
        _input.clear();
      }
      _input.pushDigit(d);
    });
  }

  /// 按小数点。
  void _pushDot() {
    setState(() {
      _error = null;
      if (_result != null) {
        _result = null;
        _op = null;
        _lhs = 0;
        _input.clear();
      }
      _input.pushDot();
    });
  }

  /// 按「C」：清空全部操作数、运算符、结果与错误状态。
  void _clearAll() {
    setState(() {
      _lhs = 0;
      _op = null;
      _result = null;
      _error = null;
      _input.clear();
    });
  }

  /// 按退格：有错误/结果时清状态；有输入时删末位；空输入且挂运算符时撤回运算符。
  void _pushBack() {
    setState(() {
      if (_error != null) {
        _error = null;
        return;
      }
      if (_result != null) {
        _result = null;
        _op = null;
        _lhs = 0;
        _input.clear();
        return;
      }
      if (!_input.isEmpty) {
        _input.pushBackspace();
        return;
      }
      if (_op != null) {
        final prev = _lhs;
        _op = null;
        _lhs = 0;
        _input.clear();
        if (prev != 0) {
          prefillCents(_input, prev.abs(), decimals: _input.decimals);
          if (prev < 0 && !_input.isEmpty) _input.toggleSign();
        }
      }
    });
  }

  /// 结算并写入 `_lhs` / `_result`；失败时写 `_error` 并返回 null。
  int? _evaluate(int a, int b, String op) {
    final s = stringsOf(context);
    final outcome = _compute(a, b, op);
    switch (outcome.error) {
      case _CalcError.divideByZero:
        _error = s.calcErrDivideByZero;
        return null;
      case _CalcError.overflow:
        _error = s.calcErrOverflow;
        return null;
      case null:
        return outcome.value;
    }
  }

  /// 按运算符：空输入重复按运算符只替换 `_op`（不乘 0 清零），否则先结算再挂起。
  void _pushOperator(String op) {
    setState(() {
      _error = null;
      final pendingResult = _result;
      if (pendingResult != null) {
        _lhs = pendingResult;
        _result = null;
      } else if (_op == null) {
        if (_input.isEmpty) return;
        _lhs = _input.cents;
      } else if (_input.isEmpty) {
        // UX-09a：如 `120 × +` 仅替换待执行运算符，不把左操作数与 0 相乘。
        _op = op;
        return;
      } else {
        final computed = _evaluate(_lhs, _input.cents, _op!);
        if (computed == null) return;
        _lhs = computed;
      }
      _op = op;
      _input.clear();
    });
  }

  /// 按「=」：结算当前算式并展示结果；空右操作数直接保留左操作数。
  void _equals() {
    setState(() {
      _error = null;
      final op = _op;
      if (op == null) {
        _result = _input.cents;
        return;
      }
      if (_input.isEmpty) {
        _result = _lhs;
        _op = null;
        return;
      }
      final computed = _evaluate(_lhs, _input.cents, op);
      if (computed == null) return;
      _result = computed;
      _op = null;
      _input.clear();
    });
  }

  /// 「填入金额」：尚未按「=」时先自动求值，再返回正数结果（出错停留本弹层）。
  void _apply() {
    if (_result == null) {
      _equals();
    }
    if (_error != null) return;
    final value = _result;
    if (value == null || value <= 0) {
      setState(() => _error = stringsOf(context).amountMustBePositive);
      return;
    }
    Navigator.of(context).pop(value);
  }

  /// 整数分四则运算（BigInt 中间量防溢出；除零或越界显式返回错误码）。
  ({int? value, _CalcError? error}) _compute(int a, int b, String op) {
    final BigInt x = BigInt.from(a);
    final BigInt y = BigInt.from(b);
    BigInt raw;
    switch (op) {
      case '+':
        raw = x + y;
      case '−':
        raw = x - y;
      case '×':
        // 分 × 分 ÷ 100（截断），保持单位仍是分（0 位币种同样以 ×100 存储）
        raw = (x * y) ~/ BigInt.from(100);
      case '÷':
        if (y == BigInt.zero) {
          return (value: null, error: _CalcError.divideByZero);
        }
        raw = (x * BigInt.from(100)) ~/ y;
      default:
        raw = x;
    }
    if (raw > _i64Max || raw < _i64Min) {
      return (value: null, error: _CalcError.overflow);
    }
    return (value: raw.toInt(), error: null);
  }

  bool get _canApply {
    final result = _result;
    if (result != null) return result > 0;
    if (_op != null) {
      return _input.isEmpty ? _lhs > 0 : true;
    }
    return _input.cents > 0;
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final display = _display;
    return Padding(
      padding: const EdgeInsets.only(bottom: Tokens.s8),
      child: ConstrainedBox(
        // 红线：限高 90% 屏高 + 内部滚动（小屏可用）
        constraints: BoxConstraints(
          maxHeight:
              MediaQuery.sizeOf(context).height * Tokens.sheetMaxHeightRatio,
        ),
        child: Material(
          color: scheme.surfaceContainerLow,
          clipBehavior: Clip.antiAlias,
          shape: const RoundedSuperellipseBorder(borderRadius: Tokens.brTop28),
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(Tokens.s16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Text(s.calculatorTitle, style: theme.textTheme.titleLarge),
                const SizedBox(height: Tokens.s16),
                // 展示区：算式 / 结果（等宽数字，右对齐）
                Text(
                  display,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.end,
                  style: TextStyle(
                    fontSize: Tokens.fontTitle,
                    fontWeight: FontWeight.w600,
                    color: scheme.onSurface,
                    fontFeatures: const <FontFeature>[
                      FontFeature.tabularFigures(),
                    ],
                  ),
                ),
                if (_error != null) ...<Widget>[
                  const SizedBox(height: Tokens.s4),
                  Text(
                    _error!,
                    textAlign: TextAlign.end,
                    style: TextStyle(
                      fontSize: Tokens.fontLabel,
                      color: scheme.error,
                    ),
                  ),
                ],
                const SizedBox(height: Tokens.s16),
                _keyRow(<(String, VoidCallback)>[
                  ('7', () => _pushDigit(7)),
                  ('8', () => _pushDigit(8)),
                  ('9', () => _pushDigit(9)),
                  ('÷', () => _pushOperator('÷')),
                ]),
                const SizedBox(height: Tokens.s4),
                _keyRow(<(String, VoidCallback)>[
                  ('4', () => _pushDigit(4)),
                  ('5', () => _pushDigit(5)),
                  ('6', () => _pushDigit(6)),
                  ('×', () => _pushOperator('×')),
                ]),
                const SizedBox(height: Tokens.s4),
                _keyRow(<(String, VoidCallback)>[
                  ('1', () => _pushDigit(1)),
                  ('2', () => _pushDigit(2)),
                  ('3', () => _pushDigit(3)),
                  ('−', () => _pushOperator('−')),
                ]),
                const SizedBox(height: Tokens.s4),
                _keyRow(<(String, VoidCallback)>[
                  ('0', () => _pushDigit(0)),
                  ('.', _pushDot),
                  ('⌫', _pushBack),
                  ('+', () => _pushOperator('+')),
                ]),
                const SizedBox(height: Tokens.s8),
                SizedBox(
                  height: Tokens.keyHeight,
                  child: Row(
                    children: <Widget>[
                      Expanded(
                        child: Semantics(
                          label: s.calcClearKey,
                          button: true,
                          child: Tooltip(
                            message: s.calcClearKey,
                            child: TextButton(
                              key: const ValueKey<String>('calculator.clear'),
                              onPressed: _clearAll,
                              style: TextButton.styleFrom(
                                backgroundColor: scheme.surfaceContainerHighest,
                                foregroundColor: scheme.onSurface,
                                shape: const RoundedRectangleBorder(
                                  borderRadius: Tokens.br16,
                                ),
                              ),
                              child: const Text('C'),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: Tokens.s4),
                      Expanded(
                        flex: 3,
                        child: SizedBox(
                          height: Tokens.keyHeight,
                          child: FilledButton(
                            onPressed: _equals,
                            child: const Text('='),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: Tokens.s12),
                Row(
                  children: <Widget>[
                    Expanded(
                      child: TextButton(
                        onPressed: () => Navigator.of(context).pop(),
                        child: Text(s.cancel),
                      ),
                    ),
                    const SizedBox(width: Tokens.s12),
                    Expanded(
                      child: FilledButton(
                        onPressed: _canApply ? _apply : null,
                        child: Text(s.calculatorApply),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 一行四键（数字键 / 运算符键同形，运算符由调用方决定语义）。
  ///
  /// 按键用中性表面色 + onSurface 文字：原版键盘也是浅灰键、深色字。
  /// 早期用 `FilledButton.tonal` 导致整盘刷成主色、层级全失（装机验收发现）。
  Widget _keyRow(List<(String, VoidCallback)> keys) {
    final scheme = Theme.of(context).colorScheme;
    return SizedBox(
      height: Tokens.keyHeight,
      child: Row(
        children: <Widget>[
          for (var i = 0; i < keys.length; i++) ...<Widget>[
            if (i > 0) const SizedBox(width: Tokens.s4),
            Expanded(
              child: TextButton(
                onPressed: keys[i].$2,
                style: TextButton.styleFrom(
                  backgroundColor: scheme.surfaceContainerHighest,
                  foregroundColor: scheme.onSurface,
                  shape: const RoundedRectangleBorder(
                    borderRadius: Tokens.br16,
                  ),
                ),
                child: Text(keys[i].$1),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// 整数分计算错误种类。
enum _CalcError { divideByZero, overflow }
