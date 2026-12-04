// 跨账本复制分类（只复制组名与二级分类名，按名称去重）。
//
// 缺分类账本（首装第二本 / 导入无分类）没有可用分类；复制比逐条新建快，且
// 与「分类管理」的建分类规则一致。图标/颜色/排序属账本内自定义，不在这里复制，
// 与 ADR-0048「历史账本保留自定义字典」的边界一致。
library;

import '../../rust/api.dart';

/// 复制统计（新建数量；已存在同名项跳过）。
typedef CategoryCopyResult = ({int groups, int categories});

/// 把 [fromBookId] 的 [detailTypes] 各档分类复制到 [toBookId]。
///
/// - 组按名称去重；目标账本已有同名组时只补缺失的二级分类；
/// - 二级分类按组内名称去重，不会重复插入；
/// - 中途失败直接抛出，已写入的部分保留（再次复制会跳过已有项，天然可重试）。
Future<CategoryCopyResult> copyCategories({
  required int fromBookId,
  required int toBookId,
  required List<int> detailTypes,
  required Future<List<CategoryGroupTreeDto>> Function(int bookId, int type)
  loadTree,
  required Future<int> Function(int bookId, int detailType, String name)
  addGroup,
  required Future<int> Function(int bookId, int groupId, String name)
  addCategory,
}) async {
  var groups = 0;
  var categories = 0;
  for (final type in detailTypes) {
    final source = await loadTree(fromBookId, type);
    if (source.isEmpty) continue;
    final target = await loadTree(toBookId, type);
    final byName = <String, CategoryGroupTreeDto>{
      for (final group in target) group.name: group,
    };
    for (final group in source) {
      var existing = byName[group.name];
      var groupId = existing?.id ?? 0;
      if (existing == null) {
        groupId = await addGroup(toBookId, type, group.name);
        groups += 1;
        existing = CategoryGroupTreeDto(
          id: groupId,
          name: group.name,
          detailType: type,
          categories: const <CategoryDto>[],
        );
        byName[group.name] = existing;
      }
      final names = <String>{for (final c in existing.categories) c.name};
      for (final category in group.categories) {
        if (!names.add(category.name)) continue;
        await addCategory(toBookId, groupId, category.name);
        categories += 1;
      }
    }
  }
  return (groups: groups, categories: categories);
}
