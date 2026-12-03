// 金额文本组件（WP-16）：金额一律以 **int 分** 入参，组件内部只做格式化，绝不重算金额。
//
// 展示口径（ADR-0017 D3）：
// - 千分位 + 固定两位小数：`-1,234.56`、`0.00`、`+88.00`；
// - 支出红 / 收入绿 / 中性取 `onSurface`（深浅两档由 Tokens 提供）；
// - 数字统一 tabular figures（等宽数字），避免列表内数字跳动。
library;

import 'package:material_ui/material_ui.dart';

import '../../amount.dart' show formatCents;
import '../tokens.dart';

/// 金额语义（只影响颜色与可选正负号，不影响数值）。
enum MoneyKind {
  /// 中性：转账、合计、账户余额等（用 `onSurface`）。
  neutral,

  /// 支出（红）：明细金额、日卡「支」合计。
  expense,

  /// 收入（绿）：明细金额、日卡「收」合计。
  income,
}

/// 金额字号档位（取值来自 [Tokens]，不新增字号）。
enum MoneySize {
  /// 44sp：首页 / 封面结余。
  display,

  /// 40sp：记一笔金额大字。
  amount,

  /// 32sp：卡片内强调金额。
  headline,

  /// 20sp：区块金额。
  title,

  /// 15sp：列表行金额（默认）。
  body,

  /// 13sp：次要金额 / 合计小字。
  label,
}

/// 分 → 千分位两位小数文本：`-123456` → `"-1,234.56"`、`0` → `"0.00"`。
///
/// 只做字符串拼接（无浮点）；整数部分按每三位插入逗号。
String formatMoney(int cents) {
  final plain = formatCents(cents.abs());
  final dot = plain.indexOf('.');
  final integerPart = dot < 0 ? plain : plain.substring(0, dot);
  final fractionPart = dot < 0 ? '' : plain.substring(dot);
  final buffer = StringBuffer();
  for (var i = 0; i < integerPart.length; i++) {
    if (i > 0 && (integerPart.length - i) % 3 == 0) buffer.write(',');
    buffer.write(integerPart[i]);
  }
  return '$buffer$fractionPart';
}

/// 金额展示组件：`MoneyText(cents, kind: MoneyKind.expense, size: MoneySize.body, signed: true)`。
///
/// - [cents]：金额（分，int；负值显示负号）；
/// - [kind]：语义色（支出红 / 收入绿 / 中性）；
/// - [size]：字号档（见 [MoneySize]）；
/// - [signed]：是否强制带正负号——支出档补 `-`、收入/中性档补 `+`；0 恒不带号；
/// - [color]：覆盖语义色（深色封面上的白字等）；
/// - [textAlign]：对齐方式（默认左对齐，父级可改）。
class MoneyText extends StatelessWidget {
  /// 创建金额文本。
  const MoneyText(
    this.cents, {
    super.key,
    this.kind = MoneyKind.neutral,
    this.size = MoneySize.body,
    this.signed = false,
    this.color,
    this.textAlign = TextAlign.start,
  });

  /// 金额（分）。
  final int cents;

  /// 语义（颜色）。
  final MoneyKind kind;

  /// 字号档。
  final MoneySize size;

  /// 是否强制带正负号。
  final bool signed;

  /// 覆盖颜色（为 null 时按 [kind] 取语义色）。
  final Color? color;

  /// 文本对齐。
  final TextAlign textAlign;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final resolvedColor =
        color ??
        switch (kind) {
          MoneyKind.expense => Tokens.expenseOf(context),
          MoneyKind.income => Tokens.incomeOf(context),
          MoneyKind.neutral => theme.colorScheme.onSurface,
        };
    return Text(
      text,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      textAlign: textAlign,
      style: TextStyle(
        fontSize: _fontSize,
        fontWeight: _weight,
        height: Tokens.lineTight,
        color: resolvedColor,
        fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
      ),
    );
  }

  /// 带符号的展示文本（0 恒为 `0.00`，不带号）。
  String get text {
    if (cents == 0) return formatMoney(0);
    final negative = cents < 0 || (signed && kind == MoneyKind.expense);
    final body = formatMoney(cents.abs());
    if (negative) return '-$body';
    if (signed) return '+$body';
    return body;
  }

  double get _fontSize => switch (size) {
    MoneySize.display => Tokens.fontDisplay,
    MoneySize.amount => Tokens.fontAmount,
    MoneySize.headline => Tokens.fontHeadline,
    MoneySize.title => Tokens.fontTitle,
    MoneySize.body => Tokens.fontBody,
    MoneySize.label => Tokens.fontLabel,
  };

  FontWeight get _weight => switch (size) {
    MoneySize.display ||
    MoneySize.amount ||
    MoneySize.headline => FontWeight.w600,
    MoneySize.title => FontWeight.w600,
    MoneySize.body => FontWeight.w600,
    MoneySize.label => FontWeight.w500,
  };
}
