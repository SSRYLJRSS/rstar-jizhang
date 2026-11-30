// 分类圆标（WP-16）：柔性双色渐变底 + 单色线性图标。
//
// 口径（§A3 原版实测 + §B2 新语言）：
// - 尺寸三档：24 / 40 / 48dp，图标占底 60%（40dp 底 → 24dp 图标）；
// - 形状两档：连续圆角方标（12dp，默认，苹果风）/ 全圆（原版风）；
// - 底色 = 该分类色 16% → 10% 的柔和渐变，图标用分类色原色。
library;

import 'package:material_ui/material_ui.dart';

import '../tokens.dart';

/// 圆标形状。
enum AvatarShape {
  /// 连续圆角方标（12dp），默认（§B2「圆角 12dp 方标」）。
  squircle,

  /// 全圆底色（原版风）。
  circle,
}

/// 分类圆标：`CategoryAvatar(icon: Icons.restaurant, color: ...)`。
///
/// - [icon]：分类图标；
/// - [color]：分类数据色（圆标底色与图标同源）；
/// - [size]：直径，默认 40dp（三档见 [Tokens.avatarSm] / [Tokens.avatarMd] /
///   [Tokens.avatarLg]）；
/// - [shape]：方标 / 圆底；
/// - [iconSize]：覆盖图标尺寸（默认 `size × 0.6`）。
class CategoryAvatar extends StatelessWidget {
  /// 创建分类圆标。
  const CategoryAvatar({
    super.key,
    required this.icon,
    required this.color,
    this.size = Tokens.avatarMd,
    this.shape = AvatarShape.squircle,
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
    return Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(
          shape == AvatarShape.circle ? Tokens.rFull : Tokens.avatarRadius,
        ),
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: <Color>[
            color.withValues(alpha: Tokens.alphaMedium),
            color.withValues(alpha: Tokens.alphaSoft),
          ],
        ),
      ),
      child: Icon(
        icon,
        size: iconSize ?? size * Tokens.avatarIconRatio,
        color: color,
      ),
    );
  }
}
