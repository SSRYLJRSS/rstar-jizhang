// 金额列固定槽（Item 72）：按父级行内容约束与整组/整列表实际文本宽度，
// 统一算出同一个金额槽宽 `A`，让同卡片/分组的金额与隐藏掩码右缘落在同一竖线。
//
// 口径：
// - 只改父级布局，不改金额格式化 / 正负号 / 颜色 / 语义（[MoneyText] 原样透传）；
// - `A` 由卡片/分组/页面级父组件在真实行内容宽 `W` 上测一次，行内只消费；
// - `cap = min(Tokens.trailingAmountMaxWidth, W - leadingFixed - trailingSlotWidth - 8 - 96)`；
// - `cap >= 88 → A = clamp(ceil(M) + 2, 88, cap)`；`0 <= cap < 88 → A = floor(cap)`；
//   `cap < 0 → A = 0`（不渲染金额槽），任何分支都不让 clamp 收到 min > max；
// - 槽内 `FittedBox(scaleDown)` 只整体缩放、绝不省略号截断。
library;

import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../currency.dart';
import '../tokens.dart';
import 'money_text.dart';

/// 名称列与金额槽之间的固定间距。
const double kAmountColumnGap = Tokens.s8;

/// 名称列最小可读宽（320dp 等窄屏保底）。
const double kAmountColumnMinTitleWidth = 96;

/// `cap >= 88` 时金额槽允许的最小宽度（低于它走 `cap.floor` 兜底）。
const double kAmountColumnMinWidth = 88;

/// 与 [MoneyText] 默认正文金额档一致的样式（不含颜色；颜色不影响测量）。
///
/// 调用方负责传入父级实际 [DefaultTextStyle] 继承的字体族，避免测量与渲染字体不一致。
TextStyle amountColumnBodyStyle(BuildContext context) {
  final base = DefaultTextStyle.of(context).style;
  return base.merge(
    const TextStyle(
      fontSize: Tokens.fontBody,
      fontWeight: FontWeight.w600,
      height: Tokens.lineTight,
      fontFeatures: <FontFeature>[FontFeature.tabularFigures()],
    ),
  );
}

/// 金额列固定槽：宽度由父级统一算出并传入，子组件原样透传（通常是 [MoneyText] 或掩码）。
///
/// `width <= 0` 时不渲染内容（对应 `resolveAmountColumnWidth` 的 `A=0` 兜底）。
class TrailingAmountColumn extends StatelessWidget {
  /// 创建固定金额槽。
  const TrailingAmountColumn({
    super.key,
    required this.width,
    required this.child,
  });

  /// 使用 [MoneyText] 作为子组件；逐个透传全部字段。
  // ignore: prefer_const_constructors_in_immutables
  TrailingAmountColumn.money({
    super.key,
    required this.width,
    required int cents,
    MoneyKind kind = MoneyKind.neutral,
    MoneySize size = MoneySize.body,
    bool signed = false,
    Color? color,
    TextAlign textAlign = TextAlign.end,
    CurrencyInfo? currency,
    String? explicitSign,
  }) : child = MoneyText(
         cents,
         kind: kind,
         size: size,
         signed: signed,
         color: color,
         textAlign: textAlign,
         currency: currency,
         explicitSign: explicitSign,
       );

  /// 槽宽（逻辑像素；由 [resolveAmountColumnWidth] 统一计算）。
  final double width;

  /// 槽内金额文本或隐藏掩码。
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (width <= 0) return const SizedBox.shrink();
    return SizedBox(
      width: width,
      child: Align(
        alignment: AlignmentDirectional.centerEnd,
        child: FittedBox(
          fit: BoxFit.scaleDown,
          alignment: AlignmentDirectional.centerEnd,
          child: child,
        ),
      ),
    );
  }
}

class _MeasureKey {
  const _MeasureKey(
    this.text,
    this.textScaler,
    this.amountStyle,
    this.decimals,
  );

  final String text;
  final TextScaler textScaler;
  final TextStyle amountStyle;
  final int decimals;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is _MeasureKey &&
          other.text == text &&
          other.textScaler == textScaler &&
          other.amountStyle == amountStyle &&
          other.decimals == decimals;

  @override
  int get hashCode => Object.hash(text, textScaler, amountStyle, decimals);
}

const int _measureCacheLimit = 1024;
final Map<_MeasureKey, double> _measureCache = <_MeasureKey, double>{};

/// 测试用：实际执行 `TextPainter.layout()` 的累计次数（验证去重/缓存）。
@visibleForTesting
int debugAmountColumnMeasureCount = 0;

/// 测试用：清空测量缓存与计数。
@visibleForTesting
void debugResetAmountColumnMeasureCache() {
  _measureCache.clear();
  debugAmountColumnMeasureCount = 0;
}

double _measureTextWidth(
  String text,
  TextScaler textScaler,
  TextStyle amountStyle,
  int decimals,
) {
  final key = _MeasureKey(text, textScaler, amountStyle, decimals);
  final cached = _measureCache[key];
  if (cached != null) return cached;
  final painter = TextPainter(
    text: TextSpan(text: text, style: amountStyle),
    textDirection: TextDirection.ltr,
    textScaler: textScaler,
    maxLines: 1,
  )..layout();
  final width = painter.width;
  painter.dispose();
  if (_measureCache.length >= _measureCacheLimit) _measureCache.clear();
  _measureCache[key] = width;
  debugAmountColumnMeasureCount++;
  return width;
}

/// 由卡片/分组/页面级父组件调用一次，得到该组/列表共用的金额槽宽 `A`。
///
/// - [containerWidth]：实际行内容宽 `W`（已扣除页面与卡片/行水平内边距；不是屏宽/卡片宽）；
/// - [leadingFixed]：该组各行最大的固定前导宽（头像/勾选框 + 间距，或组头箭头 + 间距）；
/// - [amountStrings]：该组全部可能上屏的已格式化金额文本（组头合计 + 全部行金额 + 隐藏掩码），
///   由与 [MoneyText] 相同的格式化函数生成；
/// - [currency]：当前显示币种（只用其 `decimals` 作测量缓存键）；
/// - [trailingSlotWidth]：行尾统一预留槽宽（含 trailing 与金额槽之间的 `Tokens.s8`；无尾槽 0）。
double resolveAmountColumnWidth({
  required double containerWidth,
  required double leadingFixed,
  required Iterable<String> amountStrings,
  required CurrencyInfo currency,
  required TextScaler textScaler,
  required TextStyle amountStyle,
  double trailingSlotWidth = 0,
}) {
  final cap = math.min(
    Tokens.trailingAmountMaxWidth,
    containerWidth -
        leadingFixed -
        trailingSlotWidth -
        kAmountColumnGap -
        kAmountColumnMinTitleWidth,
  );
  if (cap >= kAmountColumnMinWidth) {
    var measuredMax = 0.0;
    for (final text in amountStrings.toSet()) {
      final width = _measureTextWidth(
        text,
        textScaler,
        amountStyle,
        currency.decimals,
      );
      if (width > measuredMax) measuredMax = width;
    }
    return (measuredMax.ceilToDouble() + 2)
        .clamp(kAmountColumnMinWidth, cap)
        .toDouble();
  }
  if (cap >= 0) return cap.floorToDouble();
  return 0;
}

/// 可选包装：从父级 [LayoutBuilder] 约束自动扣减 [horizontalPadding] 得到行内容宽 `W`，
/// 测一次 `M/A` 后交给 [builder]；`A` 与 `W` 同组/同页只算一次。
class AmountColumnLayout extends StatelessWidget {
  /// 创建金额列布局包装。
  const AmountColumnLayout({
    super.key,
    required this.horizontalPadding,
    required this.leadingFixed,
    this.trailingSlotWidth = 0,
    required this.amountStrings,
    required this.currency,
    required this.amountStyle,
    required this.builder,
  });

  /// 行外到行内容的总水平 padding（页面 + 卡片内/行水平内边距之和，不得重复扣减）。
  final double horizontalPadding;

  /// 本组行里最大的固定前导宽。
  final double leadingFixed;

  /// 行尾统一预留槽宽。
  final double trailingSlotWidth;

  /// 本组/列表全部可能上屏的已格式化金额文本（含掩码）。
  final Iterable<String> amountStrings;

  /// 当前显示币种（只用其 decimals）。
  final CurrencyInfo currency;

  /// 与 [MoneyText] 渲染一致的金额文本样式。
  final TextStyle amountStyle;

  /// 以算出的固定槽宽 `amountColumnWidth` 与行内容宽 `rowContentWidth` 构建子级。
  final Widget Function(
    BuildContext context,
    double amountColumnWidth,
    double rowContentWidth,
  )
  builder;

  @override
  Widget build(BuildContext context) {
    final textScaler =
        MediaQuery.maybeTextScalerOf(context) ?? TextScaler.noScaling;
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final rowContentWidth = constraints.maxWidth - horizontalPadding;
        final amountColumnWidth = resolveAmountColumnWidth(
          containerWidth: rowContentWidth,
          leadingFixed: leadingFixed,
          amountStrings: amountStrings,
          currency: currency,
          textScaler: textScaler,
          amountStyle: amountStyle,
          trailingSlotWidth: trailingSlotWidth,
        );
        return builder(context, amountColumnWidth, rowContentWidth);
      },
    );
  }
}
