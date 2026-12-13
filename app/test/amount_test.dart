// 金额输入状态机单测（WP-12）：移植 crates/rstar-android/src/amount.rs 的 Rust 用例，
// 保证 Dart 版键盘与旧版规则逐条一致（两位小数、前导零、退格回溯、上限饱和）。

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/amount.dart';

/// 键序列（'0'-'9' / '.' / 'BS'）→ 输入状态 → 分值。
int centsOf(List<String> keys) {
  final a = AmountInput();
  for (final k in keys) {
    pushKey(a, k);
  }
  return a.cents;
}

/// 按单键（测试辅助；与键盘页 onKey 同一分发规则）。
void pushKey(AmountInput a, String k) {
  switch (k) {
    case '.':
      a.pushDot();
    case 'BS':
      a.pushBackspace();
    default:
      a.pushDigit(int.parse(k));
  }
}

void main() {
  test('整数序列与首位 0 占位（integer_sequence）', () {
    expect(centsOf(['1', '2', '3']), 12300);
    expect(centsOf(['0']), 0);
  });

  test('小数序列，第三位小数被忽略（decimal_sequence）', () {
    expect(centsOf(['1', '2', '.', '3']), 1230);
    expect(centsOf(['1', '2', '.', '3', '4']), 1234);
    expect(centsOf(['1', '.', '0', '0', '5']), 100);
  });

  test('先按小数点 → 0.（dot_first_becomes_zero_dot）', () {
    expect(centsOf(['.', '0', '7']), 7);
    // 第二个小数点被忽略
    expect(centsOf(['.', '.']), 0);
  });

  test('前导零折叠（leading_zeros_collapse）', () {
    expect(centsOf(['0', '0']), 0);
    expect(centsOf(['0', '0', '7']), 700);
    expect(centsOf(['0', '5', '.', '1']), 510);
  });

  test('退格逐位回溯，空态退格无操作（backspace_walks_back）', () {
    final a = AmountInput();
    for (final k in ['1', '2', '.', '3', '4']) {
      pushKey(a, k);
    }
    expect(a.display, '12.34');
    expect(a.pushBackspace(), true);
    expect(a.display, '12.3');
    expect(a.pushBackspace(), true);
    expect(a.display, '12.');
    expect(a.pushBackspace(), true);
    expect(a.display, '12');
    expect(a.pushBackspace(), true);
    expect(a.display, '1');
    expect(a.pushBackspace(), true);
    expect(a.isEmpty, true);
    expect(a.display, '0');
    // 空态退格是无操作
    expect(a.pushBackspace(), false);
  });

  test('clear 重置（clear_resets）', () {
    final a = AmountInput();
    for (final k in ['9', '9']) {
      pushKey(a, k);
    }
    a.clear();
    expect(a.isEmpty, true);
    expect(a.cents, 0);
  });

  test('已含小数点再按无效；两位小数上限（fraction_rules）', () {
    final a = AmountInput();
    for (final k in ['1', '.', '2']) {
      pushKey(a, k);
    }
    expect(a.pushDot(), false);
    expect(a.pushDigit(5), true);
    expect(a.pushDigit(6), false);
    expect(a.cents, 125);
  });

  test('± 切换：空缓冲不产生数值，非空时取负（toggle_sign）', () {
    final a = AmountInput();
    expect(a.negative, false);
    a.toggleSign();
    expect(a.negative, true);
    expect(a.isEmpty, true);
    expect(a.cents, 0);
    expect(a.display, '0');
    // 只按符号再输入：整个金额为负。
    a.pushDigit(1);
    a.pushDigit(2);
    expect(a.display, '-12');
    expect(a.cents, -1200);
    // 再切一次恢复正数；符号不破坏缓冲。
    a.toggleSign();
    expect(a.negative, false);
    expect(a.display, '12');
    expect(a.cents, 1200);
  });

  test('± 再按一次取消；小数与负号共存；clear 复位符号', () {
    final a = AmountInput();
    for (final k in ['1', '.', '2', '5']) {
      pushKey(a, k);
    }
    a.toggleSign();
    expect(a.display, '-1.25');
    expect(a.cents, -125);
    a.clear();
    expect(a.isEmpty, true);
    expect(a.negative, false);
    expect(a.cents, 0);
  });

  test('编辑回填：分 → 按键序列 → 状态机（对齐 push_cents）', () {
    final a = AmountInput();
    prefillCents(a, 1234);
    expect(a.display, '12.34');
    expect(a.cents, 1234);
    // 整数不带回显（无小数点）
    final b = AmountInput();
    prefillCents(b, 12300);
    expect(b.display, '123');
    expect(b.cents, 12300);
    // 负号防御性跳过
    final c = AmountInput();
    prefillCents(c, -7);
    expect(c.display, '0.07');
    expect(c.cents, 7);
  });
}
