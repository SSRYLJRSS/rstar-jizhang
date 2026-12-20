// 四档页签（WP-18）：支出 / 收入 / 转账 / 借贷。
//
// 形态（docs/ui-spec/04-spec-create.md「Tabs 48dp」+ §B2「保留下划线（表单类）」）：
// - 文字页签，**不是胶囊**；选中项 primary 文字 + 2dp 下划线；
// - 四等分整宽（各约 98dp），切换 160ms 过渡（chipDuration）。
library;

import 'package:material_ui/material_ui.dart';

import '../../design/tokens.dart';

/// 下划线式四档页签：`CreateTabs(labels: [...], selectedIndex: 0, onChanged: ...)`。
class CreateTabs extends StatelessWidget {
  /// 创建四档页签。
  const CreateTabs({
    super.key,
    required this.labels,
    required this.selectedIndex,
    required this.onChanged,
  });

  /// 页签文案（调用方从 l10n 传入）。
  final List<String> labels;

  /// 当前选中下标。
  final int selectedIndex;

  /// 点击回调。
  final ValueChanged<int> onChanged;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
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
}
