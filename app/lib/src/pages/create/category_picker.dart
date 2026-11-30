// 分类选择器 Sheet（WP-18）：左列一级组（主色竖条）+ 右列二级分类（圆角方标 + 对勾）。
//
// 形态（§04 §3.8 / §A3「选择器 Sheet」）：
// - 顶栏 `← 支出 🔍 ⊕ ⚙`（搜索/新建/设置本轮占位，TODO WP-22 分类管理）；
// - 左列一级组：选中项左侧 4dp 主色竖条 + 主色文字；
// - 右列二级分类：40dp 圆角方标 + 名称 + 右侧对勾；点即选中并关闭。
library;

import 'package:material_ui/material_ui.dart';

import '../../design/components/category_avatar.dart';
import '../../design/components/picker_sheet.dart';
import '../../design/tokens.dart';
import '../../l10n.dart';
import '../../rust/api.dart';
import 'category_icon.dart';

/// 分类选择结果（二级分类 + 所属一级组）。
class CategoryChoice {
  /// 创建选择结果。
  const CategoryChoice({required this.groupId, required this.category});

  /// 一级组 id。
  final int groupId;

  /// 二级分类。
  final CategoryDto category;
}

/// 分类选择器：`CategoryPickerSheet.show(context: ..., tree: ..., ...)`。
abstract final class CategoryPickerSheet {
  /// 打开分类选择器，返回选中的二级分类（取消返回 null）。
  static Future<CategoryChoice?> show({
    required BuildContext context,
    required List<CategoryGroupTreeDto> tree,
    required int groupId,
    required int categoryId,
    required String title,
  }) {
    return PickerSheet.show<CategoryChoice>(
      context: context,
      title: title,
      actions: <Widget>[
        // TODO(WP-22)：选择器内搜索 / 新建分类 / 分类设置
        IconButton(
          icon: const Icon(Icons.search),
          tooltip: stringsOf(context).globalSearch,
          onPressed: () {},
        ),
        IconButton(
          icon: const Icon(Icons.add_circle_outline),
          tooltip: stringsOf(context).newCategory,
          onPressed: () {},
        ),
        IconButton(
          icon: const Icon(Icons.settings_outlined),
          tooltip: stringsOf(context).drawerSettings,
          onPressed: () {},
        ),
      ],
      child: _CategoryPickerBody(
        tree: tree,
        initialGroupId: groupId,
        initialCategoryId: categoryId,
      ),
    );
  }
}

/// 左组右类的双列主体（固定高度，避免嵌套滚动冲突）。
class _CategoryPickerBody extends StatefulWidget {
  const _CategoryPickerBody({
    required this.tree,
    required this.initialGroupId,
    required this.initialCategoryId,
  });

  final List<CategoryGroupTreeDto> tree;
  final int initialGroupId;
  final int initialCategoryId;

  @override
  State<_CategoryPickerBody> createState() => _CategoryPickerBodyState();
}

class _CategoryPickerBodyState extends State<_CategoryPickerBody> {
  /// 左列宽（一级组名 2~4 字可容）。
  static const double _leftWidth = 108;

  late int _groupId;

  @override
  void initState() {
    super.initState();
    _groupId = _resolveInitialGroup();
  }

  int _resolveInitialGroup() {
    for (final g in widget.tree) {
      if (g.id == widget.initialGroupId) return g.id;
    }
    for (final g in widget.tree) {
      if (g.categories.isNotEmpty) return g.id;
    }
    return widget.tree.isEmpty ? 0 : widget.tree.first.id;
  }

  List<CategoryDto> get _categories {
    for (final g in widget.tree) {
      if (g.id == _groupId) return g.categories;
    }
    return const <CategoryDto>[];
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final height =
        MediaQuery.sizeOf(context).height * Tokens.sheetMaxHeightRatio -
        Tokens.sheetHeaderHeight -
        Tokens.s32;
    return SizedBox(
      height: height,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          // 左列：一级组（选中项左侧 4dp 主色竖条）
          SizedBox(
            width: _leftWidth,
            child: ListView.builder(
              itemCount: widget.tree.length,
              itemBuilder: (BuildContext context, int i) {
                final g = widget.tree[i];
                final selected = g.id == _groupId;
                return Material(
                  type: MaterialType.transparency,
                  child: InkWell(
                    onTap: () => setState(() => _groupId = g.id),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(
                        minHeight: Tokens.touchMin,
                      ),
                      child: Row(
                        children: <Widget>[
                          Container(
                            width: Tokens.s4,
                            height: Tokens.s24,
                            decoration: BoxDecoration(
                              color: selected
                                  ? scheme.primary
                                  : Tokens.transparent,
                              borderRadius: Tokens.brFull,
                            ),
                          ),
                          const SizedBox(width: Tokens.s8),
                          Expanded(
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                vertical: Tokens.s12,
                                horizontal: Tokens.s4,
                              ),
                              child: Text(
                                g.name,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: Tokens.fontLabel,
                                  fontWeight: selected
                                      ? FontWeight.w600
                                      : FontWeight.w400,
                                  color: selected
                                      ? scheme.primary
                                      : scheme.onSurface,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
          // 右列：二级分类（圆角方标 + 名称 + 对勾）
          Expanded(
            child: ListView.builder(
              itemCount: _categories.length,
              itemBuilder: (BuildContext context, int i) {
                final c = _categories[i];
                final selected = c.id == widget.initialCategoryId;
                return Material(
                  type: MaterialType.transparency,
                  child: InkWell(
                    onTap: () => Navigator.of(context)
                        .pop(CategoryChoice(groupId: _groupId, category: c)),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(
                        minHeight: Tokens.rowHeight,
                      ),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: Tokens.s16,
                          vertical: Tokens.s8,
                        ),
                        child: Row(
                          children: <Widget>[
                            CategoryAvatar(
                              icon: categoryIconFor(c.name),
                              color: Tokens.categoryColor(c.id),
                            ),
                            const SizedBox(width: Tokens.s12),
                            Expanded(
                              child: Text(
                                c.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: Tokens.fontBody,
                                  fontWeight: selected
                                      ? FontWeight.w600
                                      : FontWeight.w400,
                                  color: scheme.onSurface,
                                ),
                              ),
                            ),
                            if (selected)
                              Icon(
                                Icons.check,
                                size: Tokens.iconMd,
                                color: scheme.primary,
                              ),
                          ],
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}
