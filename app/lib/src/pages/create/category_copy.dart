// 跨账本复制分类（只复制组名与二级分类名，按名称去重）。
//
// 缺分类账本（首装第二本 / 导入无分类）没有可用分类；复制比逐条新建快，且
// 与「分类管理」的建分类规则一致。图标/颜色/排序属账本内自定义，不在这里复制，
// 与 ADR-0048「历史账本保留自定义字典」的边界一致。
library;

import '../../rust/api.dart';

/// 复制统计：新建组/分类数，以及因重名或空白名跳过的分类数。
typedef CategoryCopyResult = ({int groups, int categories, int skipped});

/// 把 [fromBookId] 的 [detailTypes] 各档分类复制到 [toBookId]。
///
/// - 组按 trim 后名称去重；目标账本已有同名组时只补缺失的二级分类；
/// - 二级分类按 `(detail_type, trim 后名称)` 在目标全部组与来源全部组上全局去重，
///   与 Rust `insert_group_on` / `insert_category_on` 的整账本同类型 trim 查重口径一致；
///   已存在或来源内重复的同名分类只保留首次出现，后续跳过并计入 [CategoryCopyResult.skipped]；
/// - 空白组名整组跳过、空白分类名跳过，同样计入 skipped，不把空名送给 Rust 触发拒绝；
/// - 中途失败直接抛出，已写入的部分保留（再次复制会跳过已有项，重复冲突下可重试收敛）。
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
  var skipped = 0;
  for (final type in detailTypes) {
    final source = await loadTree(fromBookId, type);
    if (source.isEmpty) continue;
    final target = await loadTree(toBookId, type);
    // 目标树按 book_id 取组、按 group_id 取分类，覆盖整账本该类型全部组，
    // 与 Rust 查重作用域一致；名称统一 trim 后比较。
    final usedNames = <String>{
      for (final group in target)
        for (final category in group.categories) category.name.trim(),
    };
    final byName = <String, CategoryGroupTreeDto>{
      for (final group in target) group.name.trim(): group,
    };
    for (final group in source) {
      final groupName = group.name.trim();
      if (groupName.isEmpty) {
        // 空组名会被 Rust 拒绝；整组无法落库，组内分类视为跳过。
        skipped += group.categories.length;
        continue;
      }
      var existing = byName[groupName];
      var groupId = existing?.id ?? 0;
      if (existing == null) {
        groupId = await addGroup(toBookId, type, groupName);
        groups += 1;
        existing = CategoryGroupTreeDto(
          id: groupId,
          name: groupName,
          detailType: type,
          categories: const <CategoryDto>[],
        );
        byName[groupName] = existing;
      }
      for (final category in group.categories) {
        final nameKey = category.name.trim();
        if (nameKey.isEmpty) {
          skipped += 1;
          continue;
        }
        // usedNames.add 是全局唯一权威去重点：首次出现放行，之后（目标已存在或
        // 来源跨组重复）一律跳过，避免送入 Rust 触发整账本同类型查重错误。
        if (!usedNames.add(nameKey)) {
          skipped += 1;
          continue;
        }
        await addCategory(toBookId, groupId, nameKey);
        categories += 1;
      }
    }
  }
  return (groups: groups, categories: categories, skipped: skipped);
}
