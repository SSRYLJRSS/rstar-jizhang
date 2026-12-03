// 分类圆标（WP-16 / v5.2）：同色浅底 + 单色线性图标。
//
// 口径（ui-migration-v5/01-target-design.md §3.2，ADR-0037 决策 1）：
// - 尺寸三档：24 / 40 / 48dp，图标占底 60%（40dp 底 → 24dp 图标）；
// - 形状：**正圆**为默认（无渐变、无投影）；方标只保留给历史 gallery 演示；
// - 底色 = 该分类色 16%（浅色）/ 10%（深色）单色，图标用分类色原色。
library;

import 'package:material_ui/material_ui.dart';

import '../tokens.dart';

/// 圆标形状。
enum AvatarShape {
  /// 连续圆角方标（12dp）——历史形态，仅兼容旧调用方。
  squircle,

  /// 正圆底色（v5.2 默认）。
  circle,
}

/// 分类圆标：`CategoryAvatar(icon: Icons.restaurant, color: ...)`。
///
/// - [icon]：分类图标；
/// - [color]：分类数据色（圆标底色与图标同源）；
/// - [size]：直径，默认 40dp（三档见 [Tokens.avatarSm] / [Tokens.avatarMd] /
///   [Tokens.avatarLg]）；
/// - [shape]：默认正圆；
/// - [iconSize]：覆盖图标尺寸（默认 `size × 0.6`）。
class CategoryAvatar extends StatelessWidget {
  /// 创建分类圆标。
  const CategoryAvatar({
    super.key,
    required this.icon,
    required this.color,
    this.size = Tokens.avatarMd,
    this.shape = AvatarShape.circle,
    this.iconSize,
  });

  /// 图标。
  final IconData icon;

  /// 分类色（底色渐变与图标色）。
  final Color color;

  /// 直径（dp）。
  final double size;

  /// 形状。
  final AvatarShape shape;

  /// 图标尺寸（默认按 [Tokens.avatarIconRatio] 缩放）。
  final double? iconSize;

  @override
  Widget build(BuildContext context) {
    // v5.2：浅色 16%、深色 10% 的单色浅底；不再用渐变，也不投影。
    final backgroundAlpha = Tokens.isDark(context)
        ? Tokens.alphaSoft
        : Tokens.alphaMedium;
    return Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        shape: shape == AvatarShape.circle
            ? BoxShape.circle
            : BoxShape.rectangle,
        borderRadius: shape == AvatarShape.circle
            ? null
            : BorderRadius.circular(Tokens.avatarRadius),
        color: color.withValues(alpha: backgroundAlpha),
      ),
      child: Icon(
        icon,
        size: iconSize ?? size * Tokens.avatarIconRatio,
        color: color,
      ),
    );
  }
}
