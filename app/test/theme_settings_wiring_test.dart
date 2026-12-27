// WP-21c 设置接线单测：收支配色主题扩展 / 字体大小档位 / 导航顺序解析。
//
// 只测纯 Dart 与 ThemeData（不触发 Rust）：接线是否正确靠「主题扩展 -> Tokens -> 组件」
// 这一条链路的取值来锁定，页面渲染走真机验收。

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show TextScaler;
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

  group('ThemeSettings.resolveTextScaler（B02 字体缩放模式）', () {
    test('五档固定倍率独立替换 0.80/0.90/1.00/1.10/1.20，不与系统 2.0x 叠加', () {
      const system = TextScaler.linear(2.0);
      const cases = <String, double>{
        ThemeController.fontScaleModeFixedXs: 0.80,
        ThemeController.fontScaleModeFixedS: 0.90,
        ThemeController.fontScaleModeFixedM: 1.00,
        ThemeController.fontScaleModeFixedL: 1.10,
        ThemeController.fontScaleModeFixedXl: 1.20,
      };
      for (final entry in cases.entries) {
        final resolved = ThemeSettings(fontScaleMode: entry.key)
            .resolveTextScaler(system);
        expect(
          resolved.scale(100) / 100,
          closeTo(entry.value, 1e-9),
          reason: entry.key,
        );
        expect(
          resolved.scale(100) / 100,
          isNot(closeTo(entry.value * 2.0, 1e-9)),
          reason: '${entry.key} 不应叠加系统 2.0x',
        );
      }
    });

    test('默认与非法/旧值均回落中档 1.00，系统 2.0x 下仍为 1.00', () {
      const system = TextScaler.linear(2.0);
      expect(
        (const ThemeSettings()).fontScaleMode,
        ThemeController.fontScaleModeFixedM,
      );
      expect(
        const ThemeSettings().resolveTextScaler(system).scale(10),
        closeTo(10.0, 1e-9),
      );
      for (final raw in <String>['huge', '', 'fixed_small']) {
        expect(
          ThemeSettings(fontScaleMode: raw).resolveTextScaler(system).scale(10),
          closeTo(10.0, 1e-9),
          reason: raw,
        );
      }
      expect(
        const ThemeSettings(fontScaleMode: 'fixed_large')
            .resolveTextScaler(system)
            .scale(10),
        closeTo(11.0, 1e-9),
      );
    });

    test('system 精确钳制到 0.85–2.0', () {
      const settings = ThemeSettings(
        fontScaleMode: ThemeController.fontScaleModeSystem,
      );
      double effective(double system) =>
          settings.resolveTextScaler(TextScaler.linear(system)).scale(10) / 10;
      expect(effective(0.5), closeTo(0.85, 1e-9));
      expect(effective(0.85), closeTo(0.85, 1e-9));
      expect(effective(1.5), closeTo(1.5, 1e-9));
      expect(effective(2.0), closeTo(2.0, 1e-9));
      expect(effective(3.0), closeTo(2.0, 1e-9));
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
