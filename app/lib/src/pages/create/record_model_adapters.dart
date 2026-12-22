// 记一笔页 DTO → 共享中立模型适配（bridge 类型只留在页面/适配层）。
library;

import '../../category_style.dart';
import '../../design/tokens.dart';
import '../../record/model/record_models.dart';
import '../../rust/api.dart';

/// 分类 DTO → 中立分类模型（解析已保存图标/颜色，未设置按名称与 id 兜底）。
RecordCategory recordCategoryFromDto(
  CategoryDto dto,
  Map<int, CategoryStyle> styles,
) {
  final id = dto.id.toInt();
  final style = styles[id];
  return RecordCategory(
    id: id,
    groupId: dto.groupId.toInt(),
    name: dto.name,
    style: RecordCategoryStyle(
      icon: categoryIconOf(style, dto.name),
      color: style?.color ?? Tokens.categoryColor(id),
    ),
  );
}

/// 分类 DTO 列表 → 中立分类列表。
List<RecordCategory> recordCategoriesFromDto(
  List<CategoryDto> categories,
  Map<int, CategoryStyle> styles,
) => <RecordCategory>[
  for (final c in categories) recordCategoryFromDto(c, styles),
];

/// 分类树 DTO → 中立分类树（保持组序与组内顺序）。
List<RecordCategoryGroup> recordTreeFromDto(
  List<CategoryGroupTreeDto> tree, [
  Map<int, CategoryStyle> styles = const <int, CategoryStyle>{},
]) => <RecordCategoryGroup>[
  for (final g in tree)
    RecordCategoryGroup(
      id: g.id.toInt(),
      name: g.name,
      categories: recordCategoriesFromDto(g.categories, styles),
    ),
];

/// 账户 DTO 列表 → 中立账户列表（保留 kind 与 balanceCents）。
List<RecordAccount> recordAccountsFromDto(List<AccountDto> accounts) =>
    <RecordAccount>[
      for (final a in accounts)
        RecordAccount(
          id: a.id.toInt(),
          name: a.name,
          kind: a.kind.toInt(),
          balanceCents: a.balanceCents.toInt(),
        ),
    ];
