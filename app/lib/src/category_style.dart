// 分类样式解析（F3-04）：把分类表 icon/color 文本映射为 UI 图标与颜色。
//
// - 图标：本应用存图标下标；导入数据可能是 `iw7c_123` 资源名，取末尾数字兜底；
//   非数字（种子数据存的是分类名本身）视为「未设置」，返回 null 交给按名匹配；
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
  const CategoryStyle({
    this.icon,
    this.color,
    this.iconText = '',
    this.colorText = '',
  });

  /// 图标。
  final IconData? icon;

  /// 颜色。
  final Color? color;

  /// 落库的原始 icon 文本（表单未改图标时原样回写，避免把种子名固化成下标）。
  final String iconText;

  /// 落库的原始 color 文本。
  final String colorText;
}

/// 六处分类图标（首页、流水、记一笔含选择器、分类管理、日历、搜索）共用的解析：
/// 落库样式优先；未设置或无法识别时按分类名匹配。
IconData categoryIconOf(CategoryStyle? style, String name) =>
    style?.icon ?? categoryIconFor(name);

/// 解析 bridge 返回的分类样式列表（非正 id 忽略）。
Map<int, CategoryStyle> parseCategoryStyles(List<CategoryStyleDto> styles) {
  final out = <int, CategoryStyle>{};
  for (final style in styles) {
    final id = style.id.toInt();
    if (id <= 0 || (style.icon.isEmpty && style.color.isEmpty)) continue;
    out[id] = CategoryStyle(
      icon: _iconFrom(style.icon),
      color: _colorFrom(style.color),
      iconText: style.icon,
      colorText: style.color,
    );
  }
  return out;
}

/// 图标标识 → 候选图标下标（未设置 / 非数字返回 null）。
///
/// 支持本应用下标与导入数据的 `iw7c_123` 资源名。不要用 `-1` 表示未设置：
/// Dart 里 `-1 % 14 == 13`，会错误指向候选表最后一项。
int? categoryIconIndexFrom(String raw) {
  final text = raw.trim();
  if (text.isEmpty) return null;
  final direct = int.tryParse(text);
  final digits = RegExp(r'(\d+)$').firstMatch(text)?.group(1);
  final index = direct ?? (digits == null ? null : int.tryParse(digits));
  if (index == null) return null;
  return index.abs() % categoryIconChoices.length;
}

/// 图标标识 → 图标（未知资源名返回 null）。
IconData? _iconFrom(String raw) {
  final index = categoryIconIndexFrom(raw);
  return index == null ? null : categoryIconChoices[index];
}

/// 颜色文本 → 令牌调色板下标（不匹配返回 null）。
int? categoryPaletteIndexFrom(String raw) {
  final text = raw.trim().replaceFirst('#', '');
  if (text.isEmpty) return null;
  final parsed = int.tryParse(text, radix: 16);
  if (parsed == null) return null;
  final argb = text.length <= 6 ? 0xFF000000 | parsed : parsed;
  for (var i = 0; i < Tokens.categoryPalette.length; i++) {
    if (Tokens.categoryPalette[i].toARGB32() == argb) return i;
  }
  return null;
}

/// 颜色文本 → 令牌调色板颜色（不匹配返回 null）。
Color? _colorFrom(String raw) {
  final index = categoryPaletteIndexFrom(raw);
  return index == null ? null : Tokens.categoryPalette[index];
}

/// 分类表单保存时决定写回的 icon 文本。
///
/// `set_category_style` 每次同时写 icon 与 color，没有「只改颜色」的参数；
/// 用户没动图标时必须把原始字符串原样写回，否则种子分类（icon = 分类名）
/// 会被固化成数字下标。用户主动点「未设置」时写空串。
String categoryIconTextForSave({
  required bool iconTouched,
  required int? icon,
  required String originalIconText,
}) {
  if (!iconTouched) return originalIconText;
  return icon == null ? '' : '$icon';
}
