// 币种胶囊（3A-1，ADR-0083 收敛）：只显示 ISO 代码的中性小胶囊，按旁边数字大小分三档。
//
// 仅首页「本月结余」Hero 的卡头使用（`CardCurrencyHeader`）；其余页面禁止显示
// 币种胶囊或币种文字（只读金额纯数字）。debug 设计陈列页仅作示例，release 不注册。
// 胶囊只承载币种代码，尺寸与颜色取 Tokens/PillPalette，未知代码原样大写显示。
library;

import 'package:material_ui/material_ui.dart';

import '../pill_palette.dart';
import '../tokens.dart';

/// 胶囊档位：余额卡头 / 明细行 / 小字汇总（收敛后仅 Hero 使用 balance 档）。
enum CurrencyPillTier {
  /// 余额卡头等大数字旁。
  balance,

  /// 保留档位（旧明细行样式元数据）。
  row,

  /// 保留档位（旧小字样式元数据）。
  small,
}

/// 币种代码胶囊。
///
/// - [code]：ISO 代码（规范化大写；空串显示 `?`，绝不回退 CNY）；
/// - [tier]：尺寸档位；
/// - [muted]：弱档配色。
///
/// 只约束最小宽高，不写死高度：字号放大时胶囊随文本撑高变宽，不裁剪文字。
class CurrencyPill extends StatelessWidget {
  /// 创建币种胶囊。
  const CurrencyPill(
    this.code, {
    super.key,
    this.tier = CurrencyPillTier.row,
    this.muted = false,
  });

  /// 币种代码。
  final String code;

  /// 尺寸档位。
  final CurrencyPillTier tier;

  /// 是否使用弱档配色。
  final bool muted;

  @override
  Widget build(BuildContext context) {
    final palette = PillPalette.of(context);
    final style = _styleOf(tier);
    final normalized = code.trim();
    final label = normalized.isEmpty ? '?' : normalized.toUpperCase();
    final foreground = muted ? palette.mutedForeground : palette.foreground;
    final background = muted ? palette.mutedBackground : palette.background;
    return Semantics(
      container: true,
      label: label,
      excludeSemantics: true,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          minWidth: style.minWidth,
          minHeight: style.minHeight,
        ),
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: background,
            borderRadius: Tokens.brFull,
          ),
          child: Padding(
            padding: EdgeInsets.symmetric(
              horizontal: style.paddingH,
              vertical: style.paddingV,
            ),
            child: Center(
              widthFactor: 1,
              heightFactor: 1,
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: ExcludeSemantics(
                  child: Text(
                    label,
                    maxLines: 1,
                    softWrap: false,
                    style: TextStyle(
                      fontSize: style.fontSize,
                      fontWeight: FontWeight.w700,
                      height: 1,
                      letterSpacing:
                          style.fontSize * Tokens.pillLetterSpacingEm,
                      color: foreground,
                      fontFeatures: const <FontFeature>[
                        FontFeature.tabularFigures(),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  static _PillTierStyle _styleOf(CurrencyPillTier tier) => switch (tier) {
    CurrencyPillTier.balance => const _PillTierStyle(
      minHeight: Tokens.pillMinHeightBalance,
      minWidth: Tokens.pillMinWidthBalance,
      fontSize: Tokens.pillFontBalance,
      paddingH: Tokens.pillPaddingHBalance,
      paddingV: Tokens.pillPaddingVBalance,
    ),
    CurrencyPillTier.row => const _PillTierStyle(
      minHeight: Tokens.pillMinHeightRow,
      minWidth: Tokens.pillMinWidthRow,
      fontSize: Tokens.pillFontRow,
      paddingH: Tokens.pillPaddingHRow,
      paddingV: Tokens.pillPaddingVRow,
    ),
    CurrencyPillTier.small => const _PillTierStyle(
      minHeight: Tokens.pillMinHeightSmall,
      minWidth: Tokens.pillMinWidthSmall,
      fontSize: Tokens.pillFontSmall,
      paddingH: Tokens.pillPaddingHSmall,
      paddingV: Tokens.pillPaddingVSmall,
    ),
  };
}

/// 卡片头部：`[标签, pill, 可选动作]`，标签占剩余宽度并省略。
///
/// 仅首页「本月结余」Hero 使用（显示当前有效账本币种代码）。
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

class _PillTierStyle {
  const _PillTierStyle({
    required this.minHeight,
    required this.minWidth,
    required this.fontSize,
    required this.paddingH,
    required this.paddingV,
  });

  final double minHeight;
  final double minWidth;
  final double fontSize;
  final double paddingH;
  final double paddingV;
}
