// 卡片容器（WP-16）：整宽内容卡的统一外观（16dp 连续圆角 + 三档底色）。
//
// 层级口径（ADR-0017 D2 / §B3）：
// - filled：默认卡片，浅色 `surfaceContainerLow`，深色自然提亮；
// - outlined：需要描边区分时用（白底 + 1dp outlineVariant）；
// - elevated：浅色加极淡 elevation1 阴影，**深色自动退化为 surface 提亮、不投影**。
library;

import 'package:material_ui/material_ui.dart';

import '../tokens.dart';

/// 卡片外观档位。
enum AppCardVariant {
  /// 填充卡（默认）：靠 surface 色阶分层。
  filled,

  /// 描边卡：底色 + 1dp outlineVariant 描边。
  outlined,

  /// 抬升卡：浅色带 elevation1 阴影；深色不投影。
  elevated,
}

/// 通用卡片：`AppCard(onTap: ..., child: ...)`。
///
/// - [variant]：外观档（见 [AppCardVariant]）；
/// - [padding]：内容内边距（默认 16dp，可传 `EdgeInsets.zero` 自管）；
/// - [margin]：外边距（默认无）；
/// - [onTap]：非空时整卡可点（水波纹裁剪在连续圆角内）；
/// - [gradient]：非空时覆盖底色（封面、强调卡用）。
class AppCard extends StatelessWidget {
  /// 创建卡片。
  const AppCard({
    super.key,
    this.child,
    this.variant = AppCardVariant.filled,
    this.padding = const EdgeInsets.all(Tokens.s16),
    this.margin,
    this.onTap,
    this.gradient,
  });

  /// 卡片内容。
  final Widget? child;

  /// 外观档位。
  final AppCardVariant variant;

  /// 内容内边距。
  final EdgeInsetsGeometry padding;

  /// 外边距。
  final EdgeInsetsGeometry? margin;

  /// 点击回调（null = 不可点）。
  final VoidCallback? onTap;

  /// 渐变背景（非空时覆盖纯色底色）。
  final Gradient? gradient;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final dark = Tokens.isDark(context);
    final fill = switch (variant) {
      AppCardVariant.filled => scheme.surfaceContainerLow,
      AppCardVariant.outlined => scheme.surface,
      AppCardVariant.elevated =>
        dark ? scheme.surfaceContainerHigh : scheme.surfaceContainerLowest,
    };
    final shape = RoundedSuperellipseBorder(
      borderRadius: Tokens.br16,
      side: variant == AppCardVariant.outlined
          ? BorderSide(color: scheme.outlineVariant, width: Tokens.borderWidth)
          : BorderSide.none,
    );

    Widget content = Padding(padding: padding, child: child);
    if (onTap != null) {
      content = InkWell(
        onTap: onTap,
        customBorder: const RoundedSuperellipseBorder(
          borderRadius: Tokens.br16,
        ),
        child: content,
      );
    }

    final card = DecoratedBox(
      decoration: ShapeDecoration(
        color: gradient == null ? fill : null,
        gradient: gradient,
        shape: shape,
        shadows: variant == AppCardVariant.elevated
            ? Tokens.shadowsFor(Theme.of(context).brightness)
            : null,
      ),
      child: ClipRSuperellipse(
        borderRadius: Tokens.br16,
        child: Material(type: MaterialType.transparency, child: content),
      ),
    );

    final outerMargin = margin;
    if (outerMargin == null) return card;
    return Padding(padding: outerMargin, child: card);
  }
}
