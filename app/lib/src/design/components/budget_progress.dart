// 预算进度条（WP-16）：正常 / 超支 / 带「今天」刻度三种形态。
//
// 口径（§03 首页 §2 ⑤「进度条（2dp，圆角）」→ 新语言提升为 6dp 连续圆角）：
// - 进度 = 已花 / 总额（仅展示用浮点比例；金额本身仍是 int 分，不参与浮点存储）；
// - 超支（已花 > 总额）整条转 error 色，进度条满格；
// - `markerLabel + markerRatio` 在指定位置画「今天」刻度线（2dp 竖线 + 下方小字）。
library;

import 'package:material_ui/material_ui.dart';

import '../../l10n.dart';
import '../tokens.dart';

/// 预算进度条：`BudgetProgressBar(usedCents: 120000, totalCents: 200000,
/// markerLabel: '今天', markerRatio: 0.6)`。
///
/// - [usedCents]：已花（分）；
/// - [totalCents]：总额（分；≤ 0 视为未设预算，进度按满格且不判超支）；
/// - [markerLabel]：刻度文案（如「今天」）；
/// - [markerRatio]：刻度位置（0~1，默认 0.5）；
/// - [height]：条高（默认 [Tokens.progressBarHeight]）。
class BudgetProgressBar extends StatelessWidget {
  /// 创建预算进度条。
  const BudgetProgressBar({
    super.key,
    required this.usedCents,
    required this.totalCents,
    this.markerLabel,
    this.markerRatio,
    this.height = Tokens.progressBarHeight,
  });

  /// 已花（分）。
  final int usedCents;

  /// 总额（分）。
  final int totalCents;

  /// 刻度文案。
  final String? markerLabel;

  /// 刻度位置（0~1）。
  final double? markerRatio;

  /// 条高。
  final double height;

  /// 是否超支（总额未设时不算超支）。
  bool get overspent => totalCents > 0 && usedCents > totalCents;

  /// 展示用进度（0~1）。
  double get ratio {
    if (totalCents <= 0) return 1;
    if (usedCents <= 0) return 0;
    return (usedCents / totalCents).clamp(0.0, 1.0);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final marker = markerLabel == null
        ? null
        : (markerRatio ?? 0.5).clamp(0.0, 1.0);
    final trackHeight = Tokens.progressMarkerHeight;

    final percent = (ratio * 100).round();
    return Semantics(
      label: '${stringsOf(context).budgetsTitle} $percent%',
      value: '$percent%',
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          SizedBox(
            height: trackHeight,
            child: LayoutBuilder(
              builder: (context, constraints) {
                final width = constraints.maxWidth;
                return Stack(
                  clipBehavior: Clip.none,
                  children: <Widget>[
                    Align(
                      alignment: Alignment.centerLeft,
                      child: Container(
                        height: height,
                        decoration: BoxDecoration(
                          color: scheme.surfaceContainerHighest,
                          borderRadius: Tokens.brFull,
                        ),
                      ),
                    ),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: FractionallySizedBox(
                        widthFactor: ratio,
                        child: Container(
                          height: height,
                          decoration: BoxDecoration(
                            color: overspent ? scheme.error : scheme.primary,
                            borderRadius: Tokens.brFull,
                          ),
                        ),
                      ),
                    ),
                    if (marker != null)
                      Positioned(
                        left: (width - Tokens.progressMarkerWidth) * marker,
                        top: 0,
                        child: Container(
                          width: Tokens.progressMarkerWidth,
                          height: trackHeight,
                          decoration: BoxDecoration(
                            color: scheme.onSurfaceVariant,
                            borderRadius: Tokens.brFull,
                          ),
                        ),
                      ),
                  ],
                );
              },
            ),
          ),
          if (marker != null && markerLabel != null) ...<Widget>[
            const SizedBox(height: Tokens.s4),
            Align(
              alignment: Alignment(marker * 2 - 1, 0),
              child: Text(
                markerLabel!,
                style: TextStyle(
                  fontSize: Tokens.fontCaption,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
