// 四档页签（WP-18）：支出 / 收入 / 转账 / 借贷。
//
// 形态（历史记一笔规格「Tabs 48dp」+ §B2「保留下划线（表单类）」，内部文档已清理）：
// - 默认下划线：文字页签，**不是胶囊**；选中项 primary 文字 + 2dp 下划线；
//   四等分整宽（各约 98dp），切换 160ms 过渡（chipDuration）；
// - 可选 segmented：浅灰轨道圆角分段 + 选中 primary alphaMedium 柔底 + primary 字。
library;

import 'package:material_ui/material_ui.dart';

import '../../design/tokens.dart';

/// 页签视觉样式：下划线（默认，首页沿用）或浅灰轨道圆角分段（面板用）。
enum CreateTabsStyle {
  /// 文字 + 2dp 下划线（默认，保持既有渲染）。
  underline,

  /// 浅灰轨道圆角分段 + 主色柔底选中。
  segmented,
}

/// 共享四档页签：`CreateTabs(labels: [...], selectedIndex: 0, onChanged: ...)`。
class CreateTabs extends StatelessWidget {
  /// 创建四档页签。
  const CreateTabs({
    super.key,
    required this.labels,
    required this.selectedIndex,
    required this.onChanged,
    this.style = CreateTabsStyle.underline,
  });

  /// 页签文案（调用方从 l10n 传入）。
  final List<String> labels;

  /// 当前选中下标。
  final int selectedIndex;

  /// 点击回调。
  final ValueChanged<int> onChanged;

  /// 页签样式（默认 [CreateTabsStyle.underline]）。
  final CreateTabsStyle style;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    if (style == CreateTabsStyle.segmented) {
      return _buildSegmented(scheme);
    }
    return Row(
      children: <Widget>[
        for (var i = 0; i < labels.length; i++)
          Expanded(
            child: Semantics(
              selected: i == selectedIndex,
              button: true,
              child: InkWell(
                onTap: () => onChanged(i),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(
                    minHeight: Tokens.actionMin,
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: <Widget>[
                        Text(
                          labels[i],
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: Tokens.fontBody,
                            fontWeight: i == selectedIndex
                                ? FontWeight.w600
                                : FontWeight.w400,
                            color: i == selectedIndex
                                ? scheme.primary
                                : scheme.onSurfaceVariant,
                          ),
                        ),
                        const SizedBox(height: Tokens.s4),
                        // 2dp 下划线（仅选中项着色，宽度收到文字量级）
                        AnimatedContainer(
                          duration: Tokens.chipDuration,
                          curve: Tokens.chipCurve,
                          height: Tokens.progressMarkerWidth,
                          width: Tokens.s32,
                          decoration: BoxDecoration(
                            color: i == selectedIndex
                                ? scheme.primary
                                : Tokens.transparent,
                            borderRadius: Tokens.brFull,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildSegmented(ColorScheme scheme) {
    return Container(
      padding: const EdgeInsets.all(Tokens.s4),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest,
        borderRadius: Tokens.br12,
      ),
      child: Row(
        children: <Widget>[
          for (var i = 0; i < labels.length; i++)
            Expanded(
              child: Semantics(
                selected: i == selectedIndex,
                button: true,
                child: InkWell(
                  onTap: () => onChanged(i),
                  borderRadius: Tokens.br12,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(
                      minHeight: Tokens.actionMin,
                    ),
                    child: AnimatedContainer(
                      duration: Tokens.chipDuration,
                      curve: Tokens.chipCurve,
                      alignment: Alignment.center,
                      padding: const EdgeInsets.symmetric(
                        horizontal: Tokens.s8,
                        vertical: Tokens.s4,
                      ),
                      decoration: BoxDecoration(
                        color: i == selectedIndex
                            ? scheme.primary.withValues(
                                alpha: Tokens.alphaMedium,
                              )
                            : Tokens.transparent,
                        borderRadius: Tokens.br12,
                      ),
                      child: Text(
                        labels[i],
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: Tokens.fontBody,
                          fontWeight: i == selectedIndex
                              ? FontWeight.w600
                              : FontWeight.w400,
                          color: i == selectedIndex
                              ? scheme.primary
                              : scheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
