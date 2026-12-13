// 分类选择器 Sheet（UI-04）：左列一级组、右列二级分类，跨大类搜索。
//
// 形态（docs/ui-migration-v5/02-page-specs.md §3.3）：
// - 复用 PickerSheet（safe area / 28dp 顶圆角 / 键盘 inset / 50%～90% 限高），
//   scrollable: false，由 DualPanePicker 自己建立双列与搜索结果滚动；
// - 左列一级大类、右列二级小类，两列独立滚动；当前大类有选中态；
// - 搜索跨全部大类，结果行显示「大类 / 小类」；无结果由通用组件给出提示与清除；
// - 点二级分类立即返回同一分类 id（连同所属大类），页面据此只更新分类字段。
library;

import 'package:material_ui/material_ui.dart';

import '../../design/components/category_avatar.dart';
import '../../design/components/dual_pane_picker.dart';
import '../../design/components/picker_sheet.dart';
import '../../design/tokens.dart';
import '../../category_style.dart';
import '../../rust/api.dart';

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
  ///
  /// [manageLabel] / [onManage] 同时传入时，顶栏右侧出现「管理分类」：点击先关闭
  /// 选择器，再由调用方跳转分类管理页；返回后由调用方重载分类树并重新打开选择器
  /// （本 sheet 的列表是构造时的快照，不会自己刷新）。
  static Future<CategoryChoice?> show({
    required BuildContext context,
    required List<CategoryGroupTreeDto> tree,
    required int groupId,
    required int categoryId,
    required String title,
    Map<int, CategoryStyle> styles = const <int, CategoryStyle>{},
    String? manageLabel,
    VoidCallback? onManage,
  }) {
    return PickerSheet.show<CategoryChoice>(
      context: context,
      title: title,
      scrollable: false,
      actions: <Widget>[
        if (manageLabel != null && onManage != null)
          Builder(
            builder: (sheetContext) => TextButton(
              onPressed: () {
                Navigator.of(sheetContext).pop();
                onManage();
              },
              child: Text(manageLabel),
            ),
          ),
      ],
      child: _CategoryPickerBody(
        tree: tree,
        styles: styles,
        initialGroupId: groupId,
        initialCategoryId: categoryId,
      ),
    );
  }
}

/// 双列主体：DualPanePicker + 跨组搜索结果过滤。
class _CategoryPickerBody extends StatefulWidget {
  const _CategoryPickerBody({
    required this.tree,
    required this.styles,
    required this.initialGroupId,
    required this.initialCategoryId,
  });

  final List<CategoryGroupTreeDto> tree;
  final Map<int, CategoryStyle> styles;
  final int initialGroupId;
  final int initialCategoryId;

  @override
  State<_CategoryPickerBody> createState() => _CategoryPickerBodyState();
}

class _CategoryPickerBodyState extends State<_CategoryPickerBody> {
  late final List<DualPaneGroup<CategoryDto>> _groups =
      <DualPaneGroup<CategoryDto>>[
        for (final g in widget.tree)
          DualPaneGroup<CategoryDto>(
            id: g.id,
            title: g.name,
            items: g.categories,
          ),
      ];

  /// 当前搜索的跨组命中（空查询时为 null，恢复双列）。
  List<DualPaneSearchHit<CategoryDto>>? _hits;

  void _onSearchChanged(String query) {
    final keyword = query.trim().toLowerCase();
    if (keyword.isEmpty) {
      setState(() => _hits = null);
      return;
    }
    final hits = <DualPaneSearchHit<CategoryDto>>[];
    for (final group in _groups) {
      for (final item in group.items) {
        if (item.name.toLowerCase().contains(keyword)) {
          hits.add(DualPaneSearchHit<CategoryDto>(group: group, item: item));
        }
      }
    }
    setState(() => _hits = hits);
  }

  @override
  Widget build(BuildContext context) {
    return DualPanePicker<CategoryDto>(
      groups: _groups,
      titleOf: (CategoryDto c) => c.name,
      idOf: (CategoryDto c) => c.id,
      selectedId: widget.initialCategoryId,
      initialGroupId: widget.initialGroupId,
      leadingOf: (CategoryDto c) {
        final style = widget.styles[c.id.toInt()];
        return CategoryAvatar(
          icon: categoryIconOf(style, c.name),
          color: style?.color ?? Tokens.categoryColor(c.id.toInt()),
        );
      },
      onSelected: (DualPaneGroup<CategoryDto> group, CategoryDto item) {
        Navigator.of(context)
            .pop(CategoryChoice(groupId: group.id as int, category: item));
      },
      onSearchChanged: _onSearchChanged,
      searchResults: _hits,
    );
  }
}
