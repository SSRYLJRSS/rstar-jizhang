// 分组列表行（WP-16）：设置 / 管理页卡片内的一行（图标 + 主标题 + 副标题 + 右侧）。
//
// 形态（§A3「分组列表」）：
// - 左侧线性图标（默认中性 onSurfaceVariant）、主标题 15sp、副标题 13sp 次要色；
// - 右侧可放值文本 / Switch / 任意控件，或显示 chevron；
// - 行高 ≥ 56dp，触控目标 ≥ 44dp（§B4）。
library;

import 'package:material_ui/material_ui.dart';

import '../tokens.dart';

/// 分组列表行：`GroupedListTile(icon: Icons.receipt, title: '账单', onTap: ...)`。
///
/// - [icon]：左侧图标；
/// - [title]：主标题；
/// - [subtitle]：副标题（可选）；
/// - [trailing]：右侧控件（值文本 / Switch / 自定义；可选）；
/// - [trailingMaxWidthFactor]：可选的尾部最大宽度比例（仅单文本等可收缩尾部使用；
///   多控件行不设，按固有宽度布局）；
/// - [showChevron]：右侧追加 chevron（与 [trailing] 可共存）；
/// - [onTap]：点击回调；
/// - [iconColor]：覆盖图标颜色（默认中性 onSurfaceVariant）；
/// - [padding]：内容内边距（默认左右 16dp、上下 12dp）；
/// - [subtitleMaxLines]：副标题最大行数（默认 2；含显式换行时可调大）。
class GroupedListTile extends StatelessWidget {
  /// 创建分组列表行。
  const GroupedListTile({
    super.key,
    required this.icon,
    required this.title,
    this.subtitle,
    this.trailing,
    this.trailingMaxWidthFactor,
    this.showChevron = false,
    this.onTap,
    this.iconColor,
    this.subtitleMaxLines = 2,
    this.padding = const EdgeInsets.symmetric(
      horizontal: Tokens.s16,
      vertical: Tokens.s12,
    ),
  });

  /// 左侧图标。
  final IconData icon;

  /// 主标题。
  final String title;

  /// 副标题。
  final String? subtitle;

  /// 右侧控件。
  final Widget? trailing;

  /// 尾部最大宽度比例（0..1，按行内可用宽度）；null = 不额外限宽。
  ///
  /// 只给「单个可收缩文本」这类尾部使用；多按钮/开关组合不得设置，否则
  /// 会把 Row 的固有宽度硬压到比例内导致 RenderFlex 溢出。
  final double? trailingMaxWidthFactor;

  /// 是否显示 chevron。
  final bool showChevron;

  /// 点击回调。
  final VoidCallback? onTap;

  /// 图标颜色（默认中性 onSurfaceVariant）。
  final Color? iconColor;

  /// 副标题最大行数。
  final int subtitleMaxLines;

  /// 内容内边距。
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final factor = trailingMaxWidthFactor;

    Widget buildRow(double? maxTrailingWidth) => Row(
      children: <Widget>[
        Icon(
          icon,
          size: Tokens.iconLg,
          color: iconColor ?? scheme.onSurfaceVariant,
        ),
        const SizedBox(width: Tokens.s12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.titleMedium,
              ),
              if (subtitle != null) ...<Widget>[
                const SizedBox(height: Tokens.s4),
                Text(
                  subtitle!,
                  maxLines: subtitleMaxLines,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ],
          ),
        ),
        if (trailing != null) ...<Widget>[
          const SizedBox(width: Tokens.s12),
          if (maxTrailingWidth == null)
            trailing!
          else
            ConstrainedBox(
              constraints: BoxConstraints(maxWidth: maxTrailingWidth),
              child: trailing!,
            ),
        ],
        if (showChevron) ...<Widget>[
          const SizedBox(width: Tokens.s4),
          Icon(
            Icons.chevron_right,
            size: Tokens.iconMd,
            color: scheme.onSurfaceVariant,
          ),
        ],
      ],
    );

    final content = Padding(
      padding: padding,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: Tokens.touchMin),
        // 只有显式声明可收缩尾部的行才测量可用宽度；其余行保持尾部固有宽度，
        // 多控件 trailing 不套比例约束（否则按钮行会在窄屏 2.0x 下被硬压溢出）。
        child: trailing != null && factor != null
            ? LayoutBuilder(
                builder: (BuildContext context, BoxConstraints constraints) =>
                    buildRow(constraints.maxWidth * factor.clamp(0.0, 1.0)),
              )
            : buildRow(null),
      ),
    );
    if (onTap == null) return content;
    return Material(
      type: MaterialType.transparency,
      child: InkWell(onTap: onTap, borderRadius: Tokens.br12, child: content),
    );
  }
}
