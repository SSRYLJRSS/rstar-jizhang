// 只读金额块（3A-1）：主行金额 + 币种胶囊，外币行追加折算行与弱档胶囊。
//
// 布局契约：根节点始终给出有限宽度上限（ConstrainedBox），无界父级（ListTile/
// GroupedListTile/普通 Row 尾部）默认按屏宽比例取上限，避免 Row+Flexible 在无界
// 约束下抛错或无限撑宽；金额列按实际胶囊列宽度让出空间，金额只用 FittedBox
// 缩放不省略，胶囊不参与缩放。
library;

import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../currency.dart';
import '../../l10n.dart';
import '../pill_palette.dart';
import '../tokens.dart';
import 'currency_pill.dart';
import 'money_text.dart';

/// 行尾金额块默认最大宽度：屏宽 40%，上限 160dp（320dp 屏约 128dp）。
double kTrailingAmountMaxWidth(BuildContext context) => math.min(
  Tokens.trailingAmountMaxWidth,
  MediaQuery.sizeOf(context).width * Tokens.trailingAmountWidthFactor,
);

const double _rowGap = 2;

String _codeLabel(String code) {
  final trimmed = code.trim();
  return trimmed.isEmpty ? '?' : trimmed.toUpperCase();
}

/// 只读金额块：主行数值 + 胶囊，可选折算行。
///
/// - [cents]：主行金额（分，带符号入参；[explicitSign] 非空时按其符号输出）；
/// - [currency]：主行币种（决定小数位与胶囊代码）；
/// - [kind]/[signed]/[explicitSign]：语义色与符号规则（见 [MoneyText]）；
/// - [size]：主行字号档；
/// - [maxWidth]：显式宽度上限；null 时父级有界取父宽、无界取 [kTrailingAmountMaxWidth]；
/// - [convertedCents]/[convertedCurrency]：折算行（绝对值、无号、浅色小字）；
/// - [pillTier]：主行胶囊档位。
class CurrencyAmountBlock extends StatelessWidget {
  /// 创建金额块。
  const CurrencyAmountBlock({
    super.key,
    required this.cents,
    required this.currency,
    this.kind = MoneyKind.neutral,
    this.signed = false,
    this.explicitSign,
    this.size = MoneySize.body,
    this.maxWidth,
    this.convertedCents,
    this.convertedCurrency,
    this.pillTier = CurrencyPillTier.row,
  }) : _pending = false;

  /// 创建待加载占位（不伪造数字、不伪装 CNY）。
  const CurrencyAmountBlock.pending({super.key, this.maxWidth})
    : cents = 0,
      currency = CurrencyInfo.cny,
      kind = MoneyKind.neutral,
      signed = false,
      explicitSign = null,
      size = MoneySize.body,
      convertedCents = null,
      convertedCurrency = null,
      pillTier = CurrencyPillTier.row,
      _pending = true;

  /// 主行金额（分）。
  final int cents;

  /// 主行币种。
  final CurrencyInfo currency;

  /// 主行语义色。
  final MoneyKind kind;

  /// 主行是否沿用旧 signed 规则。
  final bool signed;

  /// 主行显式符号覆盖（`'-'` / `'+'` / `''`）。
  final String? explicitSign;

  /// 主行字号档。
  final MoneySize size;

  /// 宽度上限（dp）；见类注释。
  final double? maxWidth;

  /// 折算行金额（分，绝对值）。
  final int? convertedCents;

  /// 折算行币种。
  final CurrencyInfo? convertedCurrency;

  /// 主行胶囊档位。
  final CurrencyPillTier pillTier;

  final bool _pending;

  @override
  Widget build(BuildContext context) {
    final label = _pending
        ? stringsOf(context).currencyLoadingSemantics
        : _semanticLabel(context);
    return Semantics(
      container: true,
      label: label,
      excludeSemantics: true,
      child: ExcludeSemantics(
        child: LayoutBuilder(
          builder: (BuildContext context, BoxConstraints constraints) {
            final fallback = kTrailingAmountMaxWidth(context);
            final requested = maxWidth;
            final double budget;
            if (requested != null && requested.isFinite && requested >= 0) {
              budget = requested;
            } else if (constraints.maxWidth.isFinite &&
                constraints.maxWidth >= 0) {
              budget = constraints.maxWidth;
            } else {
              budget = fallback;
            }
            return ConstrainedBox(
              constraints: BoxConstraints(maxWidth: budget),
              child: LayoutBuilder(
                builder: (BuildContext context, BoxConstraints inner) {
                  if (_pending) return _buildPending(context);
                  return _buildContent(context);
                },
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _buildContent(BuildContext context) {
    final converted = convertedCents;
    final convertedInfo = convertedCurrency;
    final hasConverted = converted != null && convertedInfo != null;
    final amountColumn = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.end,
      children: <Widget>[
        FittedBox(
          fit: BoxFit.scaleDown,
          alignment: Alignment.centerRight,
          child: MoneyText(
            cents,
            kind: kind,
            size: size,
            signed: signed,
            explicitSign: explicitSign,
            currency: currency,
            showUnit: false,
            textAlign: TextAlign.end,
          ),
        ),
        if (hasConverted) ...<Widget>[
          const SizedBox(height: _rowGap),
          _ConvertedLine(cents: converted.abs(), currency: convertedInfo),
        ],
      ],
    );
    final pillColumn = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: <Widget>[
        CurrencyPill(currency.code, tier: pillTier),
        if (hasConverted) ...<Widget>[
          const SizedBox(height: _rowGap),
          CurrencyPill(
            convertedInfo.code,
            tier: CurrencyPillTier.small,
            muted: true,
          ),
        ],
      ],
    );
    final row = Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Flexible(fit: FlexFit.loose, child: amountColumn),
        const SizedBox(width: Tokens.s8),
        pillColumn,
      ],
    );
    return row;
  }

  Widget _buildPending(BuildContext context) {
    final s = stringsOf(context);
    final palette = PillPalette.of(context);
    final placeholder = ConstrainedBox(
      constraints: const BoxConstraints(
        minWidth: Tokens.pillPendingMinWidth,
        minHeight: Tokens.pillPendingMinHeight,
      ),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: palette.background,
          borderRadius: Tokens.brFull,
        ),
        child: Center(
          widthFactor: 1,
          heightFactor: 1,
          child: ExcludeSemantics(
            child: Text(
              '…',
              maxLines: 1,
              softWrap: false,
              style: TextStyle(
                fontSize: Tokens.pillFontSmall,
                fontWeight: FontWeight.w700,
                height: 1,
                color: palette.foreground,
                fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
              ),
            ),
          ),
        ),
      ),
    );
    final loading = Text(
      s.currencyLoading,
      maxLines: 1,
      softWrap: false,
      style: TextStyle(
        fontSize: Tokens.fontCaption,
        color: Tokens.textTertiaryOf(context),
      ),
    );
    final row = Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: <Widget>[
        Flexible(
          fit: FlexFit.loose,
          child: FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerRight,
            child: loading,
          ),
        ),
        const SizedBox(width: Tokens.s8),
        placeholder,
      ],
    );
    return row;
  }

  String _semanticLabel(BuildContext context) {
    final mainNumber = moneyNumberTextOf(
      cents,
      currency: currency,
      kind: kind,
      signed: signed,
      explicitSign: explicitSign,
    );
    final main = '$mainNumber ${_codeLabel(currency.code)}';
    final converted = convertedCents;
    final convertedInfo = convertedCurrency;
    if (converted == null || convertedInfo == null) return main;
    final convertedNumber = formatMoneyNumber(
      converted.abs(),
      decimals: convertedInfo.decimals,
    );
    final s = stringsOf(context);
    final conversion = s.currencyConvertedSemantics(
      convertedNumber,
      _codeLabel(convertedInfo.code),
    );
    return '$main / $conversion';
  }
}

/// 折算行：`≈ 86.40`，无正负号、浅色说明字号、单行缩放不换行。
class _ConvertedLine extends StatelessWidget {
  const _ConvertedLine({required this.cents, required this.currency});

  final int cents;
  final CurrencyInfo currency;

  @override
  Widget build(BuildContext context) {
    final text = '≈ ${formatMoneyNumber(cents, decimals: currency.decimals)}';
    return FittedBox(
      fit: BoxFit.scaleDown,
      alignment: Alignment.centerRight,
      child: Text(
        text,
        maxLines: 1,
        softWrap: false,
        overflow: TextOverflow.visible,
        style: TextStyle(
          fontSize: Tokens.fontCaption,
          fontWeight: FontWeight.w600,
          height: Tokens.lineTight,
          color: Tokens.textTertiaryOf(context),
          fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
        ),
      ),
    );
  }
}

/// 独立行行内金额（数字 + small 胶囊）。
///
/// 只用于无共享卡头 pill 的独立行/片段（SnackBar、SectionHeader、设置副标题、
/// 草稿卡行等）；已有卡头 pill 的卡内行改用无 pill 的无单位数字。
class CurrencyInlineAmount extends StatelessWidget {
  /// 创建行内金额。
  const CurrencyInlineAmount(
    this.cents, {
    super.key,
    required this.currency,
    this.kind = MoneyKind.neutral,
    this.signed = false,
    this.explicitSign,
    this.size = MoneySize.label,
  });

  /// 金额（分）。
  final int cents;

  /// 币种。
  final CurrencyInfo currency;

  /// 语义色。
  final MoneyKind kind;

  /// 是否沿用旧 signed 规则。
  final bool signed;

  /// 显式符号覆盖。
  final String? explicitSign;

  /// 数字字号档。
  final MoneySize size;

  @override
  Widget build(BuildContext context) {
    final number = moneyNumberTextOf(
      cents,
      currency: currency,
      kind: kind,
      signed: signed,
      explicitSign: explicitSign,
    );
    final code = _codeLabel(currency.code);
    final money = FittedBox(
      fit: BoxFit.scaleDown,
      alignment: Alignment.centerRight,
      child: MoneyText(
        cents,
        kind: kind,
        size: size,
        signed: signed,
        explicitSign: explicitSign,
        currency: currency,
        showUnit: false,
        textAlign: TextAlign.end,
      ),
    );
    final pill = CurrencyPill(currency.code, tier: CurrencyPillTier.small);
    return Semantics(
      container: true,
      label: '$number $code',
      excludeSemantics: true,
      child: ExcludeSemantics(
        child: LayoutBuilder(
          builder: (BuildContext context, BoxConstraints constraints) {
            // 有界父级下让数字让出胶囊宽度并可缩放；无界父级（Row 非弹性子项）
            // 不能放 Flexible，否则 RenderFlex 会报无界 flex 布局错误。
            final bounded = constraints.maxWidth.isFinite;
            return Row(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.center,
              children: <Widget>[
                if (bounded) Flexible(child: money) else money,
                const SizedBox(width: Tokens.s8),
                pill,
              ],
            );
          },
        ),
      ),
    );
  }
}

/// 卡片头部：`[标签, pill, 可选动作]`，标签占剩余宽度并省略。
class CardCurrencyHeader extends StatelessWidget {
  /// 创建卡片头。
  const CardCurrencyHeader({
    super.key,
    required this.label,
    required this.code,
    this.tier = CurrencyPillTier.balance,
    this.muted = false,
    this.action,
    this.labelStyle,
  });

  /// 卡片标签文案。
  final String label;

  /// 币种代码。
  final String code;

  /// 胶囊档位。
  final CurrencyPillTier tier;

  /// 是否弱档配色。
  final bool muted;

  /// 右侧附加动作（如隐藏金额开关），位于胶囊右侧。
  final Widget? action;

  /// 覆盖标签样式。
  final TextStyle? labelStyle;

  @override
  Widget build(BuildContext context) {
    final style =
        labelStyle ??
        TextStyle(
          fontSize: Tokens.fontCaption,
          fontWeight: FontWeight.w500,
          color: Tokens.textSecondaryOf(context),
        );
    return Row(
      children: <Widget>[
        Expanded(
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: style,
          ),
        ),
        const SizedBox(width: Tokens.s8),
        CurrencyPill(code, tier: tier, muted: muted),
        if (action != null) ...<Widget>[
          const SizedBox(width: Tokens.s8),
          action!,
        ],
      ],
    );
  }
}
