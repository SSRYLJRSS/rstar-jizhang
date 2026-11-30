// 收支配色主题扩展（WP-21c）：把「支出红 / 收入绿」与「红涨绿跌」两套语义色挂到 ThemeData 上。
//
// 为什么用 ThemeExtension 而不是给页面加参数（WP-21c 任务书 A）：
// 全应用的金额色都经 `Tokens.expenseOf(context)` / `Tokens.incomeOf(context)` 取，
// 而这两个函数在 `Theme.of(context)` 里查本扩展——主题换一次，账户页、明细页、图表页、
// 记一笔金额、首页日分组合计等**所有**渲染点同时跟随，不需要逐页传参或逐页改。
//
// 取值口径（`docs/ui-spec/02-design-language.md` §B3）：浅色用低饱和一档，
// 深色提亮；具体常量仍在 `tokens.dart`，本扩展只持有「构建主题时选好的最终色」。
library;

import 'package:material_ui/material_ui.dart';

/// 金额语义色（支出 / 收入）。
///
/// 由 `buildLightTheme({swapAmountColors})` / `buildDarkTheme({swapAmountColors})` 注册；
/// 默认 `swapAmountColors = false`（支出红、收入绿），与 WP-21a 之前的行为一致。
class AmountPalette extends ThemeExtension<AmountPalette> {
  /// 创建配色表（[expense] / [income] 已是最终展示色）。
  const AmountPalette({required this.expense, required this.income});

  /// 支出色（swap 开启时取收入常量 → 绿色）。
  final Color expense;

  /// 收入色（swap 开启时取支出常量 → 红色）。
  final Color income;

  @override
  AmountPalette copyWith({Color? expense, Color? income}) => AmountPalette(
    expense: expense ?? this.expense,
    income: income ?? this.income,
  );

  @override
  AmountPalette lerp(covariant AmountPalette? other, double t) {
    if (other == null) return this;
    return AmountPalette(
      expense: Color.lerp(expense, other.expense, t) ?? expense,
      income: Color.lerp(income, other.income, t) ?? income,
    );
  }
}
