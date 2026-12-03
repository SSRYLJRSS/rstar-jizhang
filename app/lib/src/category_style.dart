// 分类样式解析（F3-04）：把分类表 icon/color 文本映射为 UI 图标与颜色。
//
// - 图标：本应用存图标下标；导入数据可能是 `iw7c_123` 资源名，取末尾数字兜底；
// - 颜色：支持 `#RRGGBB` / `#AARRGGBB`，匹配令牌调色板；不匹配时不覆盖颜色，
//   由调用方按分类 id 取色（避免把导入的透明色 `#00000000` 渲染成黑色）。
library;

import 'package:material_ui/material_ui.dart';

import 'design/tokens.dart';
import 'pages/create/category_icon.dart';
import 'rust/api.dart';

/// 分类样式查询（生产走 bridge `listCategoryStyles`；测试可注入）。
typedef CategoryStyleLoader = Future<List<CategoryStyleDto>> Function(
  int bookId,
);

/// 一个分类的展示样式（字段为 null = 未设置/无法识别，走调用方兜底）。
class CategoryStyle {
  /// 创建样式。
  const CategoryStyle({this.icon, this.color});

  /// 图标。
  final IconData? icon;

  /// 颜色。
  final Color? color;
}

/// 解析 bridge 返回的分类样式列表（非正 id 忽略）。
Map<int, CategoryStyle> parseCategoryStyles(List<CategoryStyleDto> styles) {
  final out = <int, CategoryStyle>{};
  for (final style in styles) {
    final id = style.id.toInt();
    if (id <= 0 || (style.icon.isEmpty && style.color.isEmpty)) continue;
    out[id] = CategoryStyle(
      icon: _iconFrom(style.icon),
      color: _colorFrom(style.color),
    );
  }
  return out;
}

/// 图标标识 → 图标（未知资源名返回 null）。
IconData? _iconFrom(String raw) {
  final text = raw.trim();
  if (text.isEmpty) return null;
  final direct = int.tryParse(text);
  final digits = RegExp(r'(\d+)$').firstMatch(text)?.group(1);
  final index = direct ?? (digits == null ? null : int.tryParse(digits));
  if (index == null) return null;
  return categoryIconChoices[index.abs() % categoryIconChoices.length];
}

/// 颜色文本 → 令牌调色板颜色（不匹配返回 null）。
Color? _colorFrom(String raw) {
  final text = raw.trim().replaceFirst('#', '');
  if (text.isEmpty) return null;
  final parsed = int.tryParse(text, radix: 16);
  if (parsed == null) return null;
  final argb = text.length <= 6 ? 0xFF000000 | parsed : parsed;
  for (final color in Tokens.categoryPalette) {
    if (color.toARGB32() == argb) return color;
  }
  return null;
}
