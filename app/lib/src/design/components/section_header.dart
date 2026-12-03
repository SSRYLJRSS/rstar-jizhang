// 分组标题（WP-16）：设置 / 管理页的「小写分组标题」。
//
// 观感口径（§A3「分组列表」/ §B2「加入分组标题（小写灰字）」）：
// 13sp 左右、次要色、不抢内容；右侧可挂一个操作（如「全部 >」）。
library;

import 'package:material_ui/material_ui.dart';

import '../tokens.dart';

/// 分组标题：`SectionHeader('数据')`。
///
/// - [title]：标题文案（由调用方从 l10n 传入）；
/// - [trailing]：右侧操作（可选）；
/// - [padding]：外边距（默认左缩进 4dp、上 16dp、下 8dp，与整宽卡片对齐）。
class SectionHeader extends StatelessWidget {
  /// 创建分组标题。
  const SectionHeader(
    this.title, {
    super.key,
    this.trailing,
    this.padding = const EdgeInsets.fromLTRB(
      Tokens.s4,
      Tokens.s16,
      Tokens.s4,
      Tokens.s8,
    ),
  });

  /// 标题。
  final String title;

  /// 右侧操作。
  final Widget? trailing;

  /// 外边距。
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: padding,
      child: Row(
        children: <Widget>[
          Expanded(
            child: Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.labelMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
          ?trailing,
        ],
      ),
    );
  }
}
