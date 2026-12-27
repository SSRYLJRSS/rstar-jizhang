// 一级分类分组行（分类管理页左列与双列选择器左列共用）。
//
// 规格（owner 2026-12-15 拍板 · 选项 3；item 51 在此基础上把一级字号提到 15sp）：
// - 48dp 最小行高；选中 = 直角浅底（fill）+ 3×24dp 直角主色竖条 + 主色加粗；
//   未选 = 透明底 + 透明竖条占位 + 主文字色；
// - 竖条贴行首常占位，文字单行省略（15sp，对齐 Tokens.fontBody 一级正文档），
//   水平内缩 4dp，避免选中态左右跳动；
// - 无行间横线；两列之间的竖向分隔由外层布局负责；
// - 语义：button + selected（分类管理页与选择器同样可读）。
library;

import 'package:material_ui/material_ui.dart';

import '../tokens.dart';

/// 一级分类分组行：左侧常占位竖条 + 单行省略标题。
class CategoryGroupTile extends StatelessWidget {
  /// 创建一级分组行。
  const CategoryGroupTile({
    super.key,
    required this.title,
    required this.selected,
    required this.onTap,
    this.onDoubleTap,
  });

  /// 分组名称。
  final String title;

  /// 是否为当前选中分组。
  final bool selected;

  /// 点击回调（切换选中 / 展开分组）。
  final VoidCallback onTap;

  /// 双击回调（分类管理页用于改名；选择器不传）。
  final VoidCallback? onDoubleTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Semantics(
      button: true,
      selected: selected,
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          onTap: onTap,
          onDoubleTap: onDoubleTap,
          child: Container(
            constraints: const BoxConstraints(minHeight: Tokens.touchTarget),
            decoration: BoxDecoration(
              color: selected ? Tokens.fillOf(context) : Tokens.transparent,
            ),
            child: Row(
              children: <Widget>[
                // 竖线始终占位：未选中时透明，避免文字左右跳动。
                Container(
                  width: Tokens.selectionBarWidth,
                  height: Tokens.selectionBarHeight,
                  color: selected ? scheme.primary : Tokens.transparent,
                ),
                const SizedBox(width: Tokens.s8),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      vertical: Tokens.s12,
                      horizontal: Tokens.s4,
                    ),
                    child: Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: Tokens.fontBody,
                        fontWeight: selected
                            ? FontWeight.w600
                            : FontWeight.w400,
                        color: selected ? scheme.primary : scheme.onSurface,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: Tokens.s8),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
