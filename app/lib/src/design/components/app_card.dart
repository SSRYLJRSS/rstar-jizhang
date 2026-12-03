// 卡片容器（WP-16 / v5.2）：整宽内容卡的统一外观。
//
// 层级口径（ui-migration-v5/01-target-design.md §3.1）：
// - 三档变体统一为「卡片表面（浅 #FFFFFF / 深 #191C20）+ 1px 发丝线
//   （浅 黑 7% / 深 白 9%）+ 浅色 `0 1px 2px` 6% 阴影 / 深色无阴影」；
// - 保留 `variant` 参数只为兼容既有调用方，视觉不再分叉；
// - 页面不得再用额外 `Container` 包一层相同样式（避免卡片套卡片）。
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
    // v5.2（ui-migration-v5/01-target-design.md §3.1）：三档统一为
    // 「卡片表面 + 1px 发丝线 + 浅色极淡阴影 / 深色无阴影」。
    // 档位差异只保留在语义上，避免同屏出现多套卡片底色。
    final fill = scheme.surface;
    final hasGradient = gradient != null;
    final shape = RoundedSuperellipseBorder(
      borderRadius: Tokens.br16,
      side: hasGradient
          ? BorderSide.none
          : BorderSide(
              color: Tokens.hairlineOf(context),
              width: Tokens.borderWidth,
            ),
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
        color: hasGradient ? null : fill,
        gradient: gradient,
        shape: shape,
        // 浅色统一 `0 1px 2px` 6% 阴影；深色返回空列表（禁投影）。
        shadows: hasGradient
            ? null
            : Tokens.shadowsFor(Theme.of(context).brightness),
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
