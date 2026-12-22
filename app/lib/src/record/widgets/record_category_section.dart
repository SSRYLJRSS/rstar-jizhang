// 共享分类展示组件：分类行、常用分类网格与分类 chip（组件不持有分类树）。
library;

import 'package:material_ui/material_ui.dart';

import '../../design/components/category_avatar.dart';
import '../../design/tokens.dart';
import '../model/record_models.dart';
import 'record_field_row.dart';

/// 分类行：圆标 + 分类名 + 右箭头（金额已在上方独立金额区）。
class RecordCategoryRow extends StatelessWidget {
  /// 创建分类行。
  const RecordCategoryRow({
    super.key,
    required this.category,
    this.rowKey,
    this.valueKey,
    this.trailingKey,
    this.onTap,
    this.focusNode,
  });

  /// 当前显示分类（未选时由调用方传入带「未分类」名称的占位模型）。
  final RecordCategory category;

  /// 整行 key。
  final Key? rowKey;

  /// 分类名文本 key。
  final Key? valueKey;

  /// 右箭头 key。
  final Key? trailingKey;

  /// 点击回调。
  final VoidCallback? onTap;

  /// 触发控件焦点节点。
  final FocusNode? focusNode;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final icon = category.icon ?? Icons.category_outlined;
    final color = category.color ?? Tokens.categoryColor(category.id);
    return CreateFieldRow(
      key: rowKey,
      leading: CategoryAvatar(icon: icon, color: color),
      value: Text(
        category.name,
        key: valueKey,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: Tokens.fontBody,
          fontWeight: FontWeight.w500,
          color: scheme.onSurface,
        ),
      ),
      showChevron: true,
      trailingKey: trailingKey,
      onTap: onTap,
      focusNode: focusNode,
    );
  }
}

/// 常用分类网格：标题 +「全部分类」+ 四列 chip（顺序由调用方给定）。
class RecordCommonCategoryGrid extends StatelessWidget {
  /// 创建常用分类网格。
  const RecordCommonCategoryGrid({
    super.key,
    required this.categories,
    required this.selectedId,
    required this.title,
    required this.allCategoriesLabel,
    required this.onSelect,
    required this.onAllCategories,
    this.allCategoriesKey,
    this.allFocusNode,
  });

  /// 展示的分类（调用方已按首页规则排序并截取前 N 个）。
  final List<RecordCategory> categories;

  /// 当前选中分类 id。
  final int? selectedId;

  /// 网格标题（常用分类）。
  final String title;

  /// 「全部分类」按钮文案。
  final String allCategoriesLabel;

  /// 选中分类回调。
  final ValueChanged<RecordCategory> onSelect;

  /// 打开完整分类选择器回调。
  final VoidCallback onAllCategories;

  /// 「全部分类」按钮 key。
  final Key? allCategoriesKey;

  /// 「全部分类」按钮焦点节点。
  final FocusNode? allFocusNode;

  @override
  Widget build(BuildContext context) {
    const perRow = 4;
    final rows = (categories.length / perRow).ceil();
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(Tokens.s12, 0, Tokens.s12, Tokens.s12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: <Widget>[
              Expanded(
                child: Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: Tokens.fontLabel,
                    fontWeight: FontWeight.w500,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
              // 窄屏大字号下按钮文案会撑出标题行；与标题共享弹性宽度并缩放。
              Flexible(
                child: TextButton(
                  key: allCategoriesKey,
                  focusNode: allFocusNode,
                  onPressed: onAllCategories,
                  style: TextButton.styleFrom(
                    minimumSize: const Size(
                      Tokens.touchTarget,
                      Tokens.touchTarget,
                    ),
                    padding: const EdgeInsets.symmetric(horizontal: Tokens.s8),
                    textStyle: const TextStyle(fontSize: Tokens.fontLabel),
                  ),
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(allCategoriesLabel),
                  ),
                ),
              ),
            ],
          ),
          for (var row = 0; row < rows; row++) ...<Widget>[
            if (row > 0) const SizedBox(height: Tokens.s8),
            Row(
              children: <Widget>[
                for (var col = 0; col < perRow; col++) ...<Widget>[
                  if (col > 0) const SizedBox(width: Tokens.s8),
                  Expanded(
                    child: row * perRow + col < categories.length
                        ? RecordCategoryChip(
                            key: ValueKey<String>(
                              'record.categoryChip.'
                              '${categories[row * perRow + col].id}',
                            ),
                            label: categories[row * perRow + col].name,
                            selected:
                                categories[row * perRow + col].id == selectedId,
                            onTap: () =>
                                onSelect(categories[row * perRow + col]),
                          )
                        : ConstrainedBox(
                            constraints: const BoxConstraints(
                              minHeight: Tokens.chipHeight,
                            ),
                            child: const SizedBox.shrink(),
                          ),
                  ),
                ],
              ],
            ),
          ],
        ],
      ),
    );
  }
}

/// 常用分类单个 chip（选中 = 主色底白字；语义带 selected/button/label）。
class RecordCategoryChip extends StatelessWidget {
  /// 创建分类 chip。
  const RecordCategoryChip({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  /// 分类名。
  final String label;

  /// 是否选中。
  final bool selected;

  /// 点击回调。
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Semantics(
      button: true,
      selected: selected,
      label: label,
      onTap: onTap,
      excludeSemantics: true,
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          onTap: onTap,
          customBorder: const StadiumBorder(),
          // 透明命中区扩到 48×48，视觉胶囊仍按 chipHeight 随字号增高。
          child: ConstrainedBox(
            constraints: const BoxConstraints(
              minWidth: Tokens.touchTarget,
              minHeight: Tokens.touchTarget,
            ),
            child: Align(
              // 高度按胶囊收缩、在命中区内居中；Align 会放宽宽度约束，
              // 视觉胶囊须用满网格单元宽，不能按文字收缩。
              heightFactor: 1,
              child: SizedBox(
                width: double.infinity,
                child: LayoutBuilder(
                  builder: (BuildContext context, BoxConstraints constraints) {
                    // 窄单元叠加大字号时按可用宽度收窄，保留首字与省略号。
                    final dense = constraints.maxWidth < 72;
                    return AnimatedContainer(
                      duration: Tokens.chipDuration,
                      curve: Tokens.chipCurve,
                      constraints: const BoxConstraints(
                        minHeight: Tokens.chipHeight,
                      ),
                      alignment: Alignment.center,
                      padding: EdgeInsets.symmetric(
                        horizontal: dense ? Tokens.s4 : Tokens.s8,
                        vertical: Tokens.s4,
                      ),
                      decoration: BoxDecoration(
                        color: selected
                            ? scheme.primary
                            : scheme.surfaceContainerHighest,
                        borderRadius: Tokens.brFull,
                      ),
                      child: Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: Tokens.fontLabel,
                          fontWeight: selected
                              ? FontWeight.w600
                              : FontWeight.w500,
                          color: selected
                              ? scheme.onPrimary
                              : scheme.onSurfaceVariant,
                        ),
                      ),
                    );
                  },
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
