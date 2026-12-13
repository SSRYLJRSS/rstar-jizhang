// 分类样式解析回归（F3-04）：落库 icon/color → UI 图标/颜色。
//
// 覆盖：图标下标、导入资源名末尾数字、调色板精确匹配、未知颜色不覆盖。

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/category_style.dart';
import 'package:rstar_flutter/src/design/tokens.dart';
import 'package:rstar_flutter/src/pages/create/category_icon.dart';
import 'package:rstar_flutter/src/rust/api.dart';

CategoryStyleDto _style(int id, {String icon = '', String color = ''}) =>
    CategoryStyleDto(id: id, icon: icon, color: color);

void main() {
  test('图标下标与资源名末尾数字都映射到候选图标', () {
    final styles = parseCategoryStyles(<CategoryStyleDto>[
      _style(1, icon: '2'),
      _style(2, icon: 'iw7c_123'),
    ]);
    expect(styles[1]!.icon, categoryIconChoices[2]);
    expect(
      styles[2]!.icon,
      categoryIconChoices[123 % categoryIconChoices.length],
    );
  });

  test('调色板颜色精确匹配；未知颜色留空由调用方兜底', () {
    final color = Tokens.categoryPalette[3];
    final hex =
        '#${color.toARGB32().toRadixString(16).padLeft(8, '0').toUpperCase()}';
    final styles = parseCategoryStyles(<CategoryStyleDto>[
      _style(1, color: hex),
      _style(2, color: '#010203'),
      _style(3),
    ]);
    expect(styles[1]!.color, color);
    expect(styles[2]!.color, isNull);
    // 完全空的样式不进入映射（走名称/id 兜底）。
    expect(styles.containsKey(3), isFalse);
  });

  test('非数字落库值解析为未设置（null），不是 0/-1', () {
    // 种子分类的 icon 列存的是分类名本身。
    expect(categoryIconIndexFrom('午餐'), isNull);
    expect(categoryIconIndexFrom(''), isNull);
    expect(categoryIconIndexFrom('iw7c_abc'), isNull);
    // 数字与导入资源名仍按基线解析。
    expect(categoryIconIndexFrom('3'), 3);
    expect(categoryIconIndexFrom('iw7c_123'), 123 % 14);

    final styles = parseCategoryStyles(<CategoryStyleDto>[
      _style(1, icon: '午餐', color: ''),
    ]);
    expect(styles[1]!.icon, isNull);
    expect(styles[1]!.iconText, '午餐');

    // 三个入口一致：共享解析为未设置 → 展示层按名匹配同一个语义图标。
    expect(categoryIconOf(styles[1], '午餐'), Icons.rice_bowl_outlined);
    expect(categoryIconOf(null, '午餐'), Icons.rice_bowl_outlined);
  });

  test('颜色下标解析：非调色板颜色返回 null', () {
    final color = Tokens.categoryPalette[5];
    final hex =
        '#${color.toARGB32().toRadixString(16).padLeft(8, '0').toUpperCase()}';
    expect(categoryPaletteIndexFrom(hex), 5);
    expect(categoryPaletteIndexFrom('#010203'), isNull);
    expect(categoryPaletteIndexFrom(''), isNull);
  });

  test('表单写回：没动图标时原样写回，未设置时写空串', () {
    // 种子分类只改颜色 → 原始分类名原样写回，不固化成数字。
    expect(
      categoryIconTextForSave(
        iconTouched: false,
        icon: null,
        originalIconText: '午餐',
      ),
      '午餐',
    );
    // 显式选过图标的分类只改颜色 → 原数字保持不变。
    expect(
      categoryIconTextForSave(
        iconTouched: false,
        icon: 3,
        originalIconText: '3',
      ),
      '3',
    );
    // 用户主动点「未设置」→ 空串（之后按分类名匹配）。
    expect(
      categoryIconTextForSave(
        iconTouched: true,
        icon: null,
        originalIconText: '午餐',
      ),
      '',
    );
    // 用户选了候选图标 → 数字下标。
    expect(
      categoryIconTextForSave(
        iconTouched: true,
        icon: 5,
        originalIconText: '午餐',
      ),
      '5',
    );
  });
}
