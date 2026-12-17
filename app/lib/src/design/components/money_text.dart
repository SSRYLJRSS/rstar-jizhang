// 金额文本组件（WP-16）：金额一律以 **int 分** 入参，组件内部只做格式化，绝不重算金额。
//
// 展示口径（ADR-0017 D3 / ADR-0077 §7）：
// - 按币种小数位格式化：2 位 `-1,234.56`、0 位 `-1,234`（half-up）；
// - 单位（`符号 ISO`，如 `¥ CNY`）统一在数字右侧；符号为空退化代码；
// - 支出红 / 收入绿 / 中性取 `onSurface`（深浅两档由 Tokens 提供）；
// - 数字统一 tabular figures（等宽数字），避免列表内数字跳动；
// - 关键金额用 FittedBox(scaleDown)，单位不被省略。
library;

import 'package:material_ui/material_ui.dart';

import '../../amount.dart' show formatCents;
import '../../currency.dart';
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

/// 分 → 千分位文本（无符号；负值只取绝对值）：`-123456` → `"-1,234.56"`。
///
/// [decimals] 2 保持旧输出；0 位按 half-up 输出主单位整数（`12350` → `"124"`）。
/// [unit] 非空时拼在末尾，如 `1,234.56 ¥ CNY`。只做字符串拼接（无浮点）。
String formatMoney(int cents, {int decimals = 2, String? unit}) {
  final plain = formatCents(cents.abs(), decimals: decimals);
  final dot = plain.indexOf('.');
  final integerPart = dot < 0 ? plain : plain.substring(0, dot);
  final fractionPart = dot < 0 ? '' : plain.substring(dot);
  final buffer = StringBuffer();
  for (var i = 0; i < integerPart.length; i++) {
    if (i > 0 && (integerPart.length - i) % 3 == 0) buffer.write(',');
    buffer.write(integerPart[i]);
  }
  final body = '$buffer$fractionPart';
  if (unit == null || unit.isEmpty) return body;
  return '$body $unit';
}

/// 带符号金额文本：负号最前、单位最后；0 恒不带号。
///
/// [negative] / [positive] 由调用方按语义决定；两者都 false 时只输出数值。
String formatMoneySigned(
  int cents, {
  required bool negative,
  bool positive = false,
  int decimals = 2,
  String? unit,
}) {
  final body = formatMoney(cents.abs(), decimals: decimals, unit: unit);
  if (cents == 0) return body;
  if (negative) return '-$body';
  if (positive) return '+$body';
  return body;
}

/// 带符号的千分位数值文本（无单位、绝不自动补正号）。
///
/// 与 [formatMoney] 不同，本函数自行输出负号（负号最前）；0 恒不带号。
/// [decimals] 为 0 时按 half-up 输出整数主单位（与 [formatCents] 同口径）。
String formatMoneyNumber(int cents, {int decimals = 2}) {
  if (cents == 0) return formatCents(0, decimals: decimals);
  final body = formatMoney(cents.abs(), decimals: decimals);
  return cents < 0 ? '-$body' : body;
}

/// 无单位数值文本：符号规则与 [moneyTextOf] 一致，可被 [explicitSign] 覆盖。
///
/// [explicitSign] 为 `'-'` / `'+'` / `''` 时分别强制负号 / 正号 / 无号（0 恒无号）；
/// 为 null 时走旧规则（[cents] 为负或 `signed && expense` → `-`，`signed` 正数 → `+`）。
/// 供只读金额展示（胶囊块/行内数字）与测试使用。
String moneyNumberTextOf(
  int cents, {
  CurrencyInfo? currency,
  MoneyKind kind = MoneyKind.neutral,
  bool signed = false,
  String? explicitSign,
}) {
  final decimals = currency?.decimals ?? 2;
  if (cents == 0) return formatCents(0, decimals: decimals);
  if (explicitSign != null) {
    final body = formatMoney(cents.abs(), decimals: decimals);
    return switch (explicitSign) {
      '-' => '-$body',
      '+' => '+$body',
      _ => body,
    };
  }
  final negative = cents < 0 || (signed && kind == MoneyKind.expense);
  return formatMoneySigned(
    cents,
    negative: negative,
    positive: signed,
    decimals: decimals,
  );
}

/// 纯文本入口：按可选 [currency] 输出带单位文本；[currency] 为 null 时保留旧格式
/// （2 位小数、无单位），供无作用域的旧测试/旧调用兼容。
String moneyTextOf(
  int cents, {
  CurrencyInfo? currency,
  MoneyKind kind = MoneyKind.neutral,
  bool signed = false,
  bool showUnit = true,
}) {
  final body = moneyNumberTextOf(
    cents,
    currency: currency,
    kind: kind,
    signed: signed,
  );
  if (currency == null || !showUnit) return body;
  return '$body ${currency.unit}';
}

/// 可编辑金额输入框的纯数值预填文本：无千分位、无单位。
///
/// 2 位币种输出 `1234.56`；0 位币种按 half-up 输出整数主单位（`12350` → `124`）。
/// 与 [moneyTextOf] 的展示格式分离，避免千分位逗号进入可编辑输入框或 parse 回填失败。
String moneyInputTextOf(int cents, {CurrencyInfo? currency}) =>
    formatCents(cents, decimals: currency?.decimals ?? 2);

/// 金额展示组件：`MoneyText(cents, kind: MoneyKind.expense, size: MoneySize.body, signed: true)`。
///
/// - [cents]：金额（分，int；负值显示负号）；
/// - [kind]：语义色（支出红 / 收入绿 / 中性）；
/// - [size]：字号档（见 [MoneySize]）；
/// - [signed]：是否强制带正负号——支出档补 `-`、收入/中性档补 `+`；0 恒不带号；
/// - [color]：覆盖语义色（深色封面上的白字等）；
/// - [textAlign]：对齐方式（默认左对齐，父级可改）；
/// - [currency]：显式币种（跨账本/对比场景传入目标账本的
///   `displayCurrencyForBook` 结果；null 时 [build] 读 [CurrencyScope]）；
/// - [showUnit]：false 时只输出数值（不带 `符号 ISO`）；
/// - [explicitSign]：`'-'` / `'+'` / `''` 强制符号（0 恒不带号）；null 时沿用
///   [signed]/[kind] 旧规则（默认行为不变）。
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
    this.currency,
    this.showUnit = true,
    this.explicitSign,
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

  /// 显式币种（null 时 build 读当前作用域；无作用域保留旧输出）。
  final CurrencyInfo? currency;

  /// 是否显示单位（`符号 ISO`）。
  final bool showUnit;

  /// 显式符号覆盖（见 [moneyNumberTextOf]）；null 走旧规则。
  final String? explicitSign;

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
    final effective = currency ?? CurrencyScope.maybeCurrencyOf(context);
    final content = _format(effective);
    return FittedBox(
      fit: BoxFit.scaleDown,
      alignment: _alignment,
      child: Text(
        content,
        maxLines: 1,
        softWrap: false,
        overflow: TextOverflow.visible,
        textAlign: textAlign,
        style: TextStyle(
          fontSize: _fontSize,
          fontWeight: _weight,
          height: Tokens.lineTight,
          color: resolvedColor,
          fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
        ),
      ),
    );
  }

  /// 带符号的展示文本（0 恒不带号）。
  ///
  /// 固定只基于显式 [currency] 字段计算（不读取 context / [CurrencyScope]）；
  /// 无显式 [currency] 时保留旧格式（2 位小数、无单位）。
  String get text => _format(currency);

  String _format(CurrencyInfo? effective) {
    if (explicitSign == null) {
      return moneyTextOf(
        cents,
        currency: effective,
        kind: kind,
        signed: signed,
        showUnit: showUnit,
      );
    }
    final body = moneyNumberTextOf(
      cents,
      currency: effective,
      kind: kind,
      signed: signed,
      explicitSign: explicitSign,
    );
    if (!showUnit || effective == null) return body;
    return '$body ${effective.unit}';
  }

  AlignmentGeometry get _alignment => switch (textAlign) {
    TextAlign.end || TextAlign.right => Alignment.centerRight,
    TextAlign.center => Alignment.center,
    _ => Alignment.centerLeft,
  };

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
