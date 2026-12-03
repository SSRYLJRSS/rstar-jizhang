// 分类样式解析回归（F3-04）：落库 icon/color → UI 图标/颜色。
//
// 覆盖：图标下标、导入资源名末尾数字、调色板精确匹配、未知颜色不覆盖。

import 'package:flutter_test/flutter_test.dart';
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
}
