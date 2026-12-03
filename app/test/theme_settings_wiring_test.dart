// WP-21c 设置接线单测：收支配色主题扩展 / 字体大小档位 / 导航顺序解析。
//
// 只测纯 Dart 与 ThemeData（不触发 Rust）：接线是否正确靠「主题扩展 -> Tokens -> 组件」
// 这一条链路的取值来锁定，页面渲染走真机验收。

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/design/amount_palette.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/design/tokens.dart';
import 'package:rstar_flutter/src/theme_controller.dart';

void main() {
  group('AmountPalette（收支配色 / 红涨绿跌）', () {
    test('默认：支出红、收入绿（浅色档）', () {
      final palette = buildLightTheme().extension<AmountPalette>();
      expect(palette, isNotNull);
      expect(palette!.expense, Tokens.expenseLight);
      expect(palette.income, Tokens.incomeLight);
    });

    test('swap=true：支出绿、收入红（浅色档）', () {
      final palette = buildLightTheme(swapAmountColors: true)
          .extension<AmountPalette>()!;
      expect(palette.expense, Tokens.incomeLight);
      expect(palette.income, Tokens.expenseLight);
    });

    test('深色档同样遵守 swap（取深色常量）', () {
      final normal = buildDarkTheme().extension<AmountPalette>()!;
      expect(normal.expense, Tokens.expenseDark);
      expect(normal.income, Tokens.incomeDark);

      final swapped = buildDarkTheme(swapAmountColors: true)
          .extension<AmountPalette>()!;
      expect(swapped.expense, Tokens.incomeDark);
      expect(swapped.income, Tokens.expenseDark);
    });
  });

  group('ThemeSettings.fontScale（字体大小档位）', () {
    test('小 / 标准 / 大 → 0.9 / 1.0 / 1.15', () {
      expect(
        const ThemeSettings(fontSize: ThemeController.fontSizeSmall).fontScale,
        0.9,
      );
      expect(const ThemeSettings().fontScale, 1.0);
      expect(
        const ThemeSettings(fontSize: ThemeController.fontSizeLarge).fontScale,
        1.15,
      );
    });

    test('未知档位回落标准档', () {
      expect(const ThemeSettings(fontSize: 'huge').fontScale, 1.0);
    });
  });

  group('ThemeController.parseNavOrder（主页导航顺序）', () {
    test('合法顺序原样返回', () {
      expect(ThemeController.parseNavOrder('report,home,account'), <String>[
        ThemeController.navKeyReport,
        ThemeController.navKeyHome,
        ThemeController.navKeyAccount,
      ]);
      expect(
        ThemeController.parseNavOrder(ThemeController.defaultNavOrder),
        <String>[
          ThemeController.navKeyHome,
          ThemeController.navKeyAccount,
          ThemeController.navKeyReport,
        ],
      );
    });

    test('未知键忽略、重复键去重、缺失 Tab 按默认顺序补齐', () {
      expect(ThemeController.parseNavOrder('account,bogus,account'), <String>[
        ThemeController.navKeyAccount,
        ThemeController.navKeyHome,
        ThemeController.navKeyReport,
      ]);
      expect(ThemeController.parseNavOrder(''), <String>[
        ThemeController.navKeyHome,
        ThemeController.navKeyAccount,
        ThemeController.navKeyReport,
      ]);
    });
  });
}
