// 统计小格（WP-16）：三列等宽头部卡的单元（收入 / 支出 / 结余）。
//
// 形态（§05 §1「Header 卡」）：
//   上：13sp 次要色标签；下：20sp 数额（等宽数字）。
// 只展示，不重算；金额档用 int 分入参。
library;

import 'package:material_ui/material_ui.dart';

import '../tokens.dart';
import 'money_text.dart';

/// 统计小格：`StatTile(label: '收入', valueCents: 12345, kind: MoneyKind.income)`。
///
/// [value]（文本）与 [valueCents]（分）二选一；
/// - [label]：标签；
/// - [value]：非金额文本（笔数、百分比等）；
/// - [valueCents]：金额（分）；
/// - [kind]：金额语义色；
/// - [signed]：金额是否带号（支出补 `-`、收入补 `+`）；
/// - [align]：文本对齐（默认居中）。
///
/// 金额只显示数值，不画币种胶囊；所属卡片头统一挂一枚币种胶囊。
class StatTile extends StatelessWidget {
  /// 创建统计小格。
  const StatTile({
    super.key,
    required this.label,
    this.value,
    this.valueCents,
    this.kind = MoneyKind.neutral,
    this.signed = false,
    this.align = TextAlign.center,
  }) : assert(
         value != null || valueCents != null,
         'StatTile 需要 value 或 valueCents 之一',
       );

  /// 标签。
  final String label;

  /// 非金额文本。
  final String? value;

  /// 金额（分）。
  final int? valueCents;

  /// 金额语义色。
  final MoneyKind kind;

  /// 金额是否带号。
  final bool signed;

  /// 文本对齐。
  final TextAlign align;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final valueCents = this.valueCents;
    final value = this.value;
    final crossAxisAlignment = switch (align) {
      TextAlign.left || TextAlign.start => CrossAxisAlignment.start,
      TextAlign.right || TextAlign.end => CrossAxisAlignment.end,
      _ => CrossAxisAlignment.center,
    };
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: crossAxisAlignment,
      children: <Widget>[
        Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          textAlign: align,
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: Tokens.s4),
        if (valueCents != null)
          // 三列等宽时每列很窄（约 110dp）：长金额按比例缩小而不是省略成「-118,3…」
          FittedBox(
            fit: BoxFit.scaleDown,
            child: MoneyText(
              valueCents,
              kind: kind,
              size: MoneySize.title,
              signed: signed,
              textAlign: align,
              showUnit: false,
            ),
          )
        else
          Text(
            value ?? '',
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            textAlign: align,
            style: theme.textTheme.titleLarge,
          ),
      ],
    );
  }
}
