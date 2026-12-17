// 封面卡（WP-16）：首页顶部「本月结余」渐变卡。
//
// 形态（§03 §2 ① / §B2）：
// - 整宽 133dp 高、16dp 连续圆角、左右边距由外层控制；
// - 背景 = 蓝调渐变（可选图片叠加一层暗色渐变保证白字可读）；
// - 左上下标签 + 44sp 结余大字，左下「本月收入 / 本月支出」；
// - 卡头右侧挂 balance 币种胶囊，内部金额只显示数值；
// - **封面文字恒为白色**（深浅色一致，ADR-0017 D2）。
library;

import 'package:material_ui/material_ui.dart';

import '../../currency.dart';
import '../tokens.dart';
import 'currency_amount_block.dart';
import 'currency_pill.dart';
import 'money_text.dart';

/// 封面卡：`CoverCard(balanceCents: 123456, incomeCents: 500000,
/// expenseCents: 376544, balanceLabel: '本月结余', incomeLabel: '本月收入',
/// expenseLabel: '本月支出', onTap: ...)`。
///
/// - [balanceCents]：结余（分，只展示）；
/// - [incomeCents]：本月收入（分）；
/// - [expenseCents]：本月支出（分）；
/// - [balanceLabel] / [incomeLabel] / [expenseLabel]：文案（调用方从 l10n 传入；
///   为 null 时不显示对应行）；
/// - [onTap]：点封面（进入首页自定义）；
/// - [image]：封面图（可选，叠加在渐变之上）。
class CoverCard extends StatelessWidget {
  /// 创建封面卡。
  const CoverCard({
    super.key,
    required this.balanceCents,
    required this.incomeCents,
    required this.expenseCents,
    this.balanceLabel,
    this.incomeLabel,
    this.expenseLabel,
    this.onTap,
    this.image,
  });

  /// 结余（分）。
  final int balanceCents;

  /// 本月收入（分）。
  final int incomeCents;

  /// 本月支出（分）。
  final int expenseCents;

  /// 结余标签。
  final String? balanceLabel;

  /// 收入标签。
  final String? incomeLabel;

  /// 支出标签。
  final String? expenseLabel;

  /// 点击回调。
  final VoidCallback? onTap;

  /// 封面图（可选）。
  final Widget? image;

  @override
  Widget build(BuildContext context) {
    final labelStyle = TextStyle(
      fontSize: Tokens.fontLabel,
      color: Tokens.coverLabel,
    );
    final image = this.image;
    final balanceLabel = this.balanceLabel;
    final incomeLabel = this.incomeLabel;
    final expenseLabel = this.expenseLabel;
    final currencyCode = CurrencyScope.currencyOf(context).code;

    return SizedBox(
      height: Tokens.coverHeight,
      child: Material(
        clipBehavior: Clip.antiAlias,
        shape: const RoundedSuperellipseBorder(borderRadius: Tokens.br16),
        child: Ink(
          decoration: const BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: <Color>[
                Tokens.coverGradientStart,
                Tokens.coverGradientEnd,
              ],
            ),
          ),
          child: Stack(
            fit: StackFit.expand,
            children: <Widget>[
              ?image,
              if (image != null)
                DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: <Color>[
                        Tokens.coverGradientEnd.withValues(
                          alpha: Tokens.alphaMedium,
                        ),
                        Tokens.coverGradientEnd.withValues(
                          alpha: Tokens.alphaSoft,
                        ),
                      ],
                    ),
                  ),
                ),
              InkWell(
                onTap: onTap,
                child: Padding(
                  padding: const EdgeInsets.all(Tokens.s16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      if (balanceLabel != null) ...<Widget>[
                        CardCurrencyHeader(
                          label: balanceLabel,
                          code: currencyCode,
                          tier: CurrencyPillTier.balance,
                          labelStyle: labelStyle,
                        ),
                        const SizedBox(height: Tokens.s4),
                      ],
                      MoneyText(
                        balanceCents,
                        size: MoneySize.display,
                        color: Tokens.onCover,
                        showUnit: false,
                      ),
                      const Spacer(),
                      FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerLeft,
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            if (incomeLabel != null)
                              _SmallTotal(
                                label: incomeLabel,
                                cents: incomeCents,
                                labelStyle: labelStyle,
                              ),
                            if (incomeLabel != null && expenseLabel != null)
                              const SizedBox(width: Tokens.s20),
                            if (expenseLabel != null)
                              _SmallTotal(
                                label: expenseLabel,
                                cents: expenseCents,
                                labelStyle: labelStyle,
                              ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 封面卡底部小合计（恒白色）。
class _SmallTotal extends StatelessWidget {
  const _SmallTotal({
    required this.label,
    required this.cents,
    required this.labelStyle,
  });

  final String label;
  final int cents;
  final TextStyle labelStyle;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Text(label, style: labelStyle),
        const SizedBox(width: Tokens.s4),
        MoneyText(
          cents,
          size: MoneySize.label,
          color: Tokens.onCover,
          showUnit: false,
        ),
      ],
    );
  }
}
