// 选择器 Sheet（WP-16）：分类 / 账户 / 币种等底部选择器的统一外壳。
//
// 形态（§A3「选择器 Sheet」/ §04 §3.8）：
// - 自底部起半屏（最小 50% 屏高），可上拉到 90% 屏高；
// - 顶部 28dp 连续圆角、拖拽把手、顶栏 `← 标题 [🔍 ⊕ ⚙]`（右侧动作由调用方传入）；
// - 内容区单子滚动（IME 避让红线：最大高度 = 屏高 × 0.9 + 单子滚动，AGENTS §5）。
library;

import 'package:material_ui/material_ui.dart';

import '../tokens.dart';

/// 选择器 Sheet：`PickerSheet.show` + `context` / `title` / `actions` / `child`。
///
/// 作为独立组件时可直接放进任意 `showModalBottomSheet`；常规用法是调 [show]。
class PickerSheet<T> extends StatelessWidget {
  /// 创建选择器 Sheet 内容。
  const PickerSheet({
    super.key,
    required this.title,
    required this.child,
    this.actions = const <Widget>[],
    this.onBack,
  });

  /// 标题（调用方从 l10n 传入）。
  final String title;

  /// 内容（默认放在单子滚动视图里）。
  final Widget child;

  /// 顶栏右侧动作（搜索 / 新建 / 设置等）。
  final List<Widget> actions;

  /// 返回回调（默认关闭 sheet）。
  final VoidCallback? onBack;

  /// 以模态底部 Sheet 打开，返回泛型结果（点条目后可 `Navigator.pop(value)`）。
  static Future<T?> show<T>({
    required BuildContext context,
    required String title,
    required Widget child,
    List<Widget> actions = const <Widget>[],
    RouteSettings? settings,
  }) {
    return showModalBottomSheet<T>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Tokens.transparent,
      barrierColor: Tokens.scrim,
      showDragHandle: false,
      routeSettings: settings,
      sheetAnimationStyle: const AnimationStyle(
        duration: Tokens.sheetDuration,
        curve: Tokens.pageCurve,
      ),
      builder: (sheetContext) =>
          PickerSheet<T>(title: title, actions: actions, child: child),
    );
  }

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final backTooltip = MaterialLocalizations.of(context).backButtonTooltip;

    return Padding(
      // IME 避让：键盘弹起时整块上移，配合下方 90% 限高 + 单子滚动
      padding: EdgeInsets.only(bottom: media.viewInsets.bottom),
      child: ConstrainedBox(
        constraints: BoxConstraints(
          minHeight: media.size.height * Tokens.sheetMinHeightRatio,
          maxHeight: media.size.height * Tokens.sheetMaxHeightRatio,
        ),
        child: Material(
          color: scheme.surfaceContainerLow,
          clipBehavior: Clip.antiAlias,
          shape: const RoundedSuperellipseBorder(borderRadius: Tokens.brTop28),
          child: Column(
            children: <Widget>[
              // 拖拽把手
              Padding(
                padding: const EdgeInsets.only(
                  top: Tokens.s8,
                  bottom: Tokens.s4,
                ),
                child: Container(
                  width: Tokens.sheetHandleWidth,
                  height: Tokens.sheetHandleHeight,
                  decoration: BoxDecoration(
                    color: scheme.outlineVariant,
                    borderRadius: Tokens.brFull,
                  ),
                ),
              ),
              // 顶栏：← 标题 动作…
              SizedBox(
                height: Tokens.sheetHeaderHeight,
                child: Row(
                  children: <Widget>[
                    IconButton(
                      icon: const Icon(Icons.arrow_back),
                      tooltip: backTooltip,
                      onPressed:
                          onBack ?? () => Navigator.of(context).maybePop(),
                    ),
                    Expanded(
                      child: Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.titleMedium,
                      ),
                    ),
                    ...actions,
                    const SizedBox(width: Tokens.s8),
                  ],
                ),
              ),
              Divider(
                height: Tokens.dividerThickness,
                thickness: Tokens.dividerThickness,
                color: scheme.outlineVariant,
              ),
              Expanded(child: SingleChildScrollView(child: child)),
            ],
          ),
        ),
      ),
    );
  }
}
