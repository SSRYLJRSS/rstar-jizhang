// 币种胶囊配色主题扩展（3A-1）：把中性胶囊的浅/深两档挂到 ThemeData 上。
//
// 为什么用 ThemeExtension：币种胶囊按 ADR-0083 仅首页 Hero 使用（保留行/小档
// 配色元数据），颜色只应随主题亮暗切换；组件从扩展取值，测试可用自定义扩展验证不写死浅色。
library;

import 'package:material_ui/material_ui.dart';

import 'tokens.dart';

/// 币种胶囊配色表（主档 + 弱档）。
class PillPalette extends ThemeExtension<PillPalette> {
  /// 创建胶囊配色表。
  const PillPalette({
    required this.foreground,
    required this.background,
    required this.mutedForeground,
    required this.mutedBackground,
  });

  /// 主档前景（代码文字）。
  final Color foreground;

  /// 主档底色。
  final Color background;

  /// 弱档前景（保留配色，Hero 使用主档）。
  final Color mutedForeground;

  /// 弱档底色。
  final Color mutedBackground;

  /// 按亮暗取令牌默认值。
  static PillPalette forBrightness(Brightness brightness) =>
      brightness == Brightness.dark
      ? const PillPalette(
          foreground: Tokens.pillForegroundDark,
          background: Tokens.pillBackgroundDark,
          mutedForeground: Tokens.pillMutedForegroundDark,
          mutedBackground: Tokens.pillMutedBackgroundDark,
        )
      : const PillPalette(
          foreground: Tokens.pillForegroundLight,
          background: Tokens.pillBackgroundLight,
          mutedForeground: Tokens.pillMutedForegroundLight,
          mutedBackground: Tokens.pillMutedBackgroundLight,
        );

  /// 读取当前主题的胶囊配色；主题未注册扩展时按亮暗回退令牌默认值。
  static PillPalette of(BuildContext context) {
    final theme = Theme.of(context);
    return theme.extension<PillPalette>() ?? forBrightness(theme.brightness);
  }

  @override
  PillPalette copyWith({
    Color? foreground,
    Color? background,
    Color? mutedForeground,
    Color? mutedBackground,
  }) => PillPalette(
    foreground: foreground ?? this.foreground,
    background: background ?? this.background,
    mutedForeground: mutedForeground ?? this.mutedForeground,
    mutedBackground: mutedBackground ?? this.mutedBackground,
  );

  @override
  PillPalette lerp(covariant PillPalette? other, double t) {
    if (other == null) return this;
    return PillPalette(
      foreground: Color.lerp(foreground, other.foreground, t) ?? foreground,
      background: Color.lerp(background, other.background, t) ?? background,
      mutedForeground:
          Color.lerp(mutedForeground, other.mutedForeground, t) ??
          mutedForeground,
      mutedBackground:
          Color.lerp(mutedBackground, other.mutedBackground, t) ??
          mutedBackground,
    );
  }
}
