// 属性 chip 与横向滚动 chip 行（WP-18）。
//
// 形态（§A2「chip 高 32dp 全圆」/ §A3「chip：浅灰底」）：
// - 高 [Tokens.chipHeight]、全圆角、`surfaceContainerHighest` 底、13sp 次要色文字；
// - 行内横向滚动（不换行，口径同原版记一笔属性行）。
library;

import 'package:material_ui/material_ui.dart';

import '../../design/tokens.dart';

/// 属性 chip：`AttrChip(label: '今天 周日', onTap: ...)`。
class AttrChip extends StatelessWidget {
  /// 创建属性 chip。
  const AttrChip({
    super.key,
    required this.label,
    this.icon,
    this.onTap,
    this.highlighted = false,
  });

  /// 文案（调用方从 l10n / 业务数据传入）。
  final String label;

  /// 前置小图标（可空）。
  final IconData? icon;

  /// 点击回调（null = 仅展示，不可点）。
  final VoidCallback? onTap;

  /// 是否用主色文字强调（如已选中的币种 / 有待办属性）。
  final bool highlighted;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final foreground = highlighted ? scheme.primary : scheme.onSurfaceVariant;
    final content = Container(
      height: Tokens.chipHeight,
      padding: const EdgeInsets.symmetric(horizontal: Tokens.s12),
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest,
        borderRadius: Tokens.brFull,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          if (icon != null) ...<Widget>[
            Icon(icon, size: Tokens.iconSm, color: foreground),
            const SizedBox(width: Tokens.s4),
          ],
          ConstrainedBox(
            // 长文案（商家名 / 常用备注）在 chip 内截断，避免撑破横滚行
            constraints: const BoxConstraints(maxWidth: Tokens.s32 * 7),
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: Tokens.fontLabel,
                fontWeight: FontWeight.w500,
                color: foreground,
              ),
            ),
          ),
        ],
      ),
    );
    if (onTap == null) return content;
    return Material(
      type: MaterialType.transparency,
      child: InkWell(
        onTap: onTap,
        customBorder: const StadiumBorder(),
        child: content,
      ),
    );
  }
}

/// 横向滚动 chip 行：`AttrChipRow(children: [...])`。
class AttrChipRow extends StatelessWidget {
  /// 创建 chip 行。
  const AttrChipRow({super.key, required this.children});

  /// 行内 chip（空列表时不占位）。
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    if (children.isEmpty) return const SizedBox.shrink();
    return SizedBox(
      height: Tokens.chipHeight,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: Tokens.s16),
        itemCount: children.length,
        separatorBuilder: (_, _) => const SizedBox(width: Tokens.s8),
        itemBuilder: (_, int i) => children[i],
      ),
    );
  }
}
