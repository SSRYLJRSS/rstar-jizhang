// 胶囊页签（WP-16）：报表维度、周期页签等用。
//
// 形态（§A3「胶囊页签」/ §B2）：
// - 选中：主色填充 + 白字；未选：透明底 + 1dp outlineVariant 描边；
// - 最小高 32dp（随字号增高，不裁剪文字）、全圆（[Tokens.rFull]），选中切换 160ms；
// - 横向可滚动（项目数多时不挤压）。
library;

import 'package:material_ui/material_ui.dart';

import '../tokens.dart';

/// 胶囊页签：`PillTabs(items: ['支出', '收入'], selectedIndex: 0, onChanged: ...)`。
///
/// - [items]：页签文案（调用方从 l10n 传入）；
/// - [selectedIndex]：当前选中下标；
/// - [onChanged]：点击回调；
/// - [padding]：横向外边距（默认左右 8dp）。
class PillTabs extends StatelessWidget {
  /// 创建胶囊页签。
  const PillTabs({
    super.key,
    required this.items,
    required this.selectedIndex,
    required this.onChanged,
    this.padding = const EdgeInsets.symmetric(horizontal: Tokens.s8),
  });

  /// 页签文案。
  final List<String> items;

  /// 当前选中下标。
  final int selectedIndex;

  /// 点击回调。
  final ValueChanged<int> onChanged;

  /// 横向外边距。
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    if (items.isEmpty) return const SizedBox.shrink();
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: padding,
      child: Row(
        children: <Widget>[
          for (var i = 0; i < items.length; i++)
            Padding(
              padding: EdgeInsets.only(
                right: i == items.length - 1 ? 0 : Tokens.s8,
              ),
              child: _Pill(
                label: items[i],
                selected: i == selectedIndex,
                onTap: () => onChanged(i),
              ),
            ),
        ],
      ),
    );
  }
}

/// 单个胶囊（选中态切换有 160ms 过渡）。
class _Pill extends StatelessWidget {
  const _Pill({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Semantics(
      selected: selected,
      button: true,
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          onTap: onTap,
          borderRadius: Tokens.brFull,
          // 透明命中区扩到 48dp 高，视觉胶囊仍按 chipHeight 居中绘制。
          child: ConstrainedBox(
            constraints: const BoxConstraints(
              minWidth: Tokens.touchTarget,
              minHeight: Tokens.touchTarget,
            ),
            child: Align(
              widthFactor: 1,
              heightFactor: 1,
              child: AnimatedContainer(
                duration: Tokens.chipDuration,
                curve: Tokens.chipCurve,
                constraints: const BoxConstraints(minHeight: Tokens.chipHeight),
                padding: const EdgeInsets.symmetric(
                  horizontal: Tokens.s16,
                  vertical: Tokens.s4,
                ),
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: selected ? scheme.primary : Tokens.transparent,
                  borderRadius: Tokens.brFull,
                  border: Border.all(
                    color: selected
                        ? Tokens.transparent
                        : scheme.outlineVariant,
                    width: Tokens.borderWidth,
                  ),
                ),
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: Tokens.fontLabel,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                    color: selected
                        ? scheme.onPrimary
                        : scheme.onSurfaceVariant,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
