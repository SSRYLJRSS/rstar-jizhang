// 明细行（WP-16）：日分组卡内的流水行。
//
// 形态（§A3「流水行」/ §05 §1.1）：
// - 左侧分类圆标（调用方传 CategoryAvatar），右侧金额（支出红 `-x.xx` / 收入绿 `+x.xx`）；
// - 第二行：时间 · 备注（正文 13sp 次要色）；第三行可选状态标记（报销 / 退款 / 不计入）
//   与通用标签；
// - 行高 ≥ 56dp，金额入参为 int 分（ADR-0017 D3）。
library;

import 'package:material_ui/material_ui.dart';

import '../../currency.dart';
import '../../currency_display.dart';
import '../../photo/photo_thumb_strip.dart';
import '../../rust/api.dart' show DetailDto;
import '../tokens.dart';
import 'currency_amount_block.dart';
import 'money_text.dart';

/// 明细行：`DetailRow(avatar: ..., title: '早餐', subtitle: '今天 10:31 · 备注',
/// amountCents: 667, amountKind: MoneyKind.expense)`。
///
/// - [avatar]：左侧圆标（通常 [CategoryAvatar]）；
/// - [title]：分类名 / 标题；
/// - [subtitle]：第二行（时间 · 备注）；
/// - [tags]：通用标签列表（渲染为 `#tag`，primary 蓝；当前列表/搜索不传）；
/// - [marks]：状态标记（报销 / 退款 / 不计入，渲染为小胶囊）；
/// - [amountCents]：金额（分；null 不显示金额列）；
/// - [amountKind]：金额语义色；
/// - [signed]：金额是否强制带号（支出补 `-`、收入补 `+`）；
/// - [detail]：明细 DTO；提供且存在币种作用域时按币种目录解析原币/折算并显示
///   行尾胶囊，缺作用域时保留无单位数值的旧渲染；
/// - [amountMeta]：金额下方右对齐的附加说明（v5.2 明细行用于账户名；长文本省略）；
/// - [trailing]：行尾附加控件（周期 / 关联图标等）；
/// - [enabled]：false 时整行 38% 透明度（不可编辑的系统行）；
/// - [dense]：紧凑行（WP-21c「明细列表样式 = 紧凑」）：上下内边距 4dp、最小行高 44dp；
/// - [photos]：相对键列表；非空时在主行**下方**整行宽度外显缩略条；
/// - [compact]：缩略条用紧凑尺寸（48dp；否则 64dp）；
/// - [onPhotoTap]：点按缩略图回调，参数为该图在 [photos] 中的下标；
/// - [onTap]：点击回调；
/// - [onLongPress]：长按回调。
class DetailRow extends StatelessWidget {
  /// 创建明细行。
  const DetailRow({
    super.key,
    this.avatar,
    required this.title,
    this.subtitle,
    this.tags = const <String>[],
    this.marks = const <String>[],
    this.amountCents,
    this.amountKind = MoneyKind.neutral,
    this.signed = true,
    this.detail,
    this.amountMeta,
    this.trailing,
    this.enabled = true,
    this.dense = false,
    this.photos = const <String>[],
    this.compact = false,
    this.onPhotoTap,
    this.onTap,
    this.onLongPress,
    this.currency,
    this.showUnit = true,
  });

  /// 左侧圆标。
  final Widget? avatar;

  /// 标题。
  final String title;

  /// 第二行说明。
  final String? subtitle;

  /// 标签（`#` 前缀自动加）。
  final List<String> tags;

  /// 状态标记。
  final List<String> marks;

  /// 金额（分）。
  final int? amountCents;

  /// 金额语义色。
  final MoneyKind amountKind;

  /// 金额是否带号。
  final bool signed;

  /// 明细数据（提供时按币种目录解析原币/折算与符号）。
  final DetailDto? detail;

  /// 金额下方右对齐的附加说明（账户名等；空 = 不显示）。
  final String? amountMeta;

  /// 行尾控件。
  final Widget? trailing;

  /// 是否可用（false 时置灰）。
  final bool enabled;

  /// 紧凑行（WP-21c）：上下内边距降到 4dp、最小行高降到 44dp（触控下限不变）。
  final bool dense;

  /// 行下方外显的图片相对键；空列表不占位。
  final List<String> photos;

  /// 缩略条紧凑尺寸（与 [dense] 独立：紧凑列表同时需要更矮的行和更小的缩略图）。
  final bool compact;

  /// 点按缩略图回调（下标对应 [photos]）。
  final ValueChanged<int>? onPhotoTap;

  /// 点击回调。
  final VoidCallback? onTap;

  /// 长按回调。
  final VoidCallback? onLongPress;

  /// 显式币种（跨账本钻取传入目标账本 `displayCurrencyForBook` 结果）。
  final CurrencyInfo? currency;

  /// 旧参数兼容：有币种作用域时由金额块统一控制单位/胶囊，无作用域时只渲染数值。
  final bool showUnit;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final hasMeta = tags.isNotEmpty || marks.isNotEmpty;
    final amountCents = this.amountCents;
    final detail = this.detail;
    final scope = CurrencyScope.maybeOf(context);

    Widget content = Padding(
      padding: EdgeInsets.symmetric(
        horizontal: Tokens.s16,
        vertical: dense ? Tokens.s4 : Tokens.s8,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          ConstrainedBox(
            constraints: BoxConstraints(
              minHeight: dense ? Tokens.touchMin : Tokens.rowHeight,
            ),
            child: LayoutBuilder(
              builder: (context, constraints) {
                // 右列（金额 + 附加说明）最多占 48%，左侧主副文本长名称省略，320dp 不横向溢出。
                final rightMax = constraints.maxWidth * 0.48;
                final meta = amountMeta;
                Widget? amountWidget;
                if (amountCents != null) {
                  if (detail != null && scope != null) {
                    final resolution = resolveDetailAmount(
                      detail: detail,
                      displayCurrency: currency ?? scope.currency,
                      catalog: scope.currencies,
                      catalogReady: scope.catalogReady,
                      legacyAuditReadOnly: scope.legacyAuditReadOnly,
                    );
                    if (resolution.state == CurrencyResolutionState.pending) {
                      amountWidget = CurrencyAmountBlock.pending(
                        maxWidth: rightMax,
                      );
                    } else {
                      amountWidget = CurrencyAmountBlock(
                        cents: resolution.primaryCents,
                        currency: resolution.primaryCurrency,
                        kind: amountKind,
                        signed: signed,
                        explicitSign: resolution.explicitSign,
                        size: MoneySize.body,
                        maxWidth: rightMax,
                        convertedCents: resolution.convertedCents,
                        convertedCurrency: resolution.convertedCurrency,
                      );
                    }
                  } else if (scope != null || currency != null) {
                    amountWidget = CurrencyAmountBlock(
                      cents: amountCents,
                      currency: currency ?? scope!.currency,
                      kind: amountKind,
                      signed: signed,
                      size: MoneySize.body,
                      maxWidth: rightMax,
                    );
                  } else {
                    // 无作用域的旧调用/单测保留纯数值渲染，不伪造胶囊。
                    amountWidget = MoneyText(
                      amountCents,
                      kind: amountKind,
                      size: MoneySize.body,
                      signed: signed,
                      textAlign: TextAlign.end,
                      currency: currency,
                      showUnit: false,
                    );
                  }
                }
                return Row(
                  children: <Widget>[
                    if (avatar != null) ...<Widget>[
                      avatar!,
                      const SizedBox(width: Tokens.s12),
                    ],
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.titleMedium,
                          ),
                          if (subtitle != null) ...<Widget>[
                            const SizedBox(height: Tokens.s4),
                            Text(
                              subtitle!,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                          ],
                          if (hasMeta) ...<Widget>[
                            const SizedBox(height: Tokens.s4),
                            Wrap(
                              spacing: Tokens.s8,
                              runSpacing: Tokens.s4,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: <Widget>[
                                for (final tag in tags)
                                  Text(
                                    '#$tag',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: Tokens.fontCaption,
                                      color: scheme.primary,
                                    ),
                                  ),
                                for (final mark in marks) _Mark(label: mark),
                              ],
                            ),
                          ],
                        ],
                      ),
                    ),
                    if (amountCents != null) ...<Widget>[
                      const SizedBox(width: Tokens.s8),
                      ConstrainedBox(
                        constraints: BoxConstraints(maxWidth: rightMax),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.end,
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            amountWidget!,
                            if (meta != null && meta.isNotEmpty) ...<Widget>[
                              const SizedBox(height: Tokens.s4),
                              Text(
                                meta,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                textAlign: TextAlign.end,
                                style: TextStyle(
                                  fontSize: Tokens.fontCaption,
                                  color: scheme.onSurfaceVariant,
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ],
                    if (trailing != null) ...<Widget>[
                      const SizedBox(width: Tokens.s8),
                      trailing!,
                    ],
                  ],
                );
              },
            ),
          ),
          if (photos.isNotEmpty)
            Padding(
              // 与标题左对齐：缩进为头像宽度 + 头像后间距。
              padding: EdgeInsets.only(
                left: avatar != null ? Tokens.avatarMd + Tokens.s12 : 0,
                top: Tokens.s8,
              ),
              child: PhotoThumbStrip(
                photos: photos,
                compact: compact,
                onPhotoTap: onPhotoTap,
              ),
            ),
        ],
      ),
    );

    if (!enabled) {
      content = Opacity(opacity: Tokens.alphaDisabled, child: content);
    }
    if (onTap == null && onLongPress == null) return content;
    return Material(
      type: MaterialType.transparency,
      child: InkWell(onTap: onTap, onLongPress: onLongPress, child: content),
    );
  }
}

/// 状态标记小胶囊（报销 / 退款 / 不计入）。
class _Mark extends StatelessWidget {
  const _Mark({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      height: Tokens.markHeight,
      padding: const EdgeInsets.symmetric(horizontal: Tokens.s8),
      // 注意：这里**不能**用 alignment —— Container 带 alignment 时会撑满父级约束，
      // 在 Wrap 里就变成整行灰条（WP-16 陈列页实测）。宽度交给 Text 自身决定。
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest,
        borderRadius: Tokens.brFull,
      ),
      child: Row(
        // min：让 Row 收缩到文字宽度；同时 Row 默认垂直居中，标记不会贴顶。
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Text(
            label,
            maxLines: 1,
            style: TextStyle(
              fontSize: Tokens.fontCaption,
              color: scheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}
