// WP-11/12 测试：金额展示格式（对齐 Rust amount.rs::format_cents 口径）+ 应用冒烟。
//
// 注意：完整页面对接 Rust 需要加载 librstar_bridge.so，宿主单测环境不可用；
// 这里只测纯 Dart 层（format_cents / AmountInput / l10n）与 MaterialApp 装配，
// Rust 侧闭环由 cargo test -p rstar-bridge（连接级单测）+ 模拟器装机走查覆盖。
// 金额状态机专项见 test/amount_test.dart，文案表完整性见 test/l10n_test.dart。

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/main.dart';
import 'package:rstar_flutter/src/amount.dart';

import 'support/l10n_test_harness.dart';

void main() {
  group('formatCents（分 → 元文案，对齐 rstar-android/src/amount.rs）', () {
    test('基本样例', () {
      expect(formatCents(0), '0.00');
      expect(formatCents(5), '0.05');
      expect(formatCents(1234), '12.34');
      expect(formatCents(1234567), '12345.67');
    });
    test('负数不借位', () {
      expect(formatCents(-7), '-0.07');
      expect(formatCents(-1234), '-12.34');
    });
  });

  testWidgets('RstarApp 装配：Material 3 根组件可构建（未触发 Rust 调用前不崩）', (tester) async {
    setTestPlatformLocale(kTestLocaleZh);
    addTearDown(clearTestPlatformLocale);
    // 只构建应用骨架；HomePage 首帧为加载态（open_db 未完成前无 Rust 调用断言）
    await tester.pumpWidget(const RstarApp());
    expect(find.byType(MaterialApp), findsOneWidget);
  });
}
