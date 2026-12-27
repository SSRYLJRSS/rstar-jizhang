// 空态（WP-16）：插画位 + 一行文案 + 可选操作。
//
// 形态（§A3「空态」/ §03 §2 ④）：内容居中、插画（原版为恐龙/云，这里用图标占位）、
// 一行 15sp 次要色文案；需要时右下挂一个操作（重试 / 记一笔）。
library;

import 'package:material_ui/material_ui.dart';

import '../tokens.dart';

/// 空态：`EmptyState(message: '本月还没有记录', action: FilledButton(...))`。
///
/// - [message]：文案（调用方从 l10n 传入）；
/// - [illustration]：插画位（默认 [Icons.inbox_outlined] 占位）；
/// - [action]：操作按钮（可选）；
/// - [compact]：紧凑模式（列表内嵌用，插画与间距缩小）。
class EmptyState extends StatelessWidget {
  /// 创建空态。
  const EmptyState({
    super.key,
    required this.message,
    this.illustration,
    this.action,
    this.compact = false,
  });

  /// 文案。
  final String message;

  /// 插画位。
  final Widget? illustration;

  /// 操作按钮。
  final Widget? action;

  /// 紧凑模式。
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final illustrationSize = compact ? Tokens.iconEmpty / 2 : Tokens.iconEmpty;
    return Center(
      child: Padding(
        padding: EdgeInsets.symmetric(
          horizontal: Tokens.s24,
          vertical: compact ? Tokens.s16 : Tokens.s32,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            illustration ??
                Icon(
                  Icons.inbox_outlined,
                  size: illustrationSize,
                  color: theme.colorScheme.outline,
                ),
            SizedBox(height: compact ? Tokens.s8 : Tokens.s16),
            Text(
              message,
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyLarge?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            if (action != null) ...<Widget>[
              const SizedBox(height: Tokens.s16),
              action!,
            ],
          ],
        ),
      ),
    );
  }
}
