// 明细行（WP-16）：日分组卡内的流水行。
//
// 形态（§A3「流水行」/ §05 §1.1）：
// - 左侧分类圆标（调用方传 CategoryAvatar），右侧金额（支出红 `-x.xx` / 收入绿 `+x.xx`）；
// - 第二行：时间 · 备注（正文 13sp 次要色）；下方可选副行动作（组合入口/周期图标）、
//   状态标记（报销 / 退款 / 不计入）与通用标签；
// - 行高 ≥ 56dp，金额入参为 int 分（ADR-0017 D3）。
library;

import 'package:material_ui/material_ui.dart';

import '../../currency.dart';
import '../../photo/photo_thumb_strip.dart';
import '../../rust/api.dart' show DetailDto;
import '../tokens.dart';
import 'money_text.dart';
import 'trailing_amount_column.dart';

/// 与 [DetailRow] 内 [MoneyText] 完全同口径的金额展示文本（供父级采样 `amountStrings`）。
///
/// 调用方传入与 [DetailRow] 相同的 `detail`/`amountCents`/`amountKind`/`signed`/`currency`；
/// 返回值直接用于 `resolveAmountColumnWidth` 的测量集合。
String detailRowAmountText(
  DetailDto detail, {
  required int amountCents,
  required MoneyKind amountKind,
  required bool signed,
  CurrencyInfo? currency,
}) => moneyNumberTextOf(
  amountCents,
  currency: currency,
  kind: _detailEffectiveKind(detail, amountKind),
  signed: signed,
  explicitSign: _detailEffectiveSign(detail),
);

MoneyKind _detailEffectiveKind(DetailDto detail, MoneyKind fallback) =>
    switch (detail.detailType.toInt()) {
      0 => MoneyKind.expense,
      1 => MoneyKind.income,
      _ => fallback,
    };

String? _detailEffectiveSign(DetailDto? detail) =>
    detail == null ? null : explicitSignForDetailType(detail.sign);

/// 明细行：`DetailRow(avatar: ..., title: '早餐', subtitle: '今天 10:31 · 备注',
/// amountCents: 667, amountKind: MoneyKind.expense)`。
///
/// - [avatar]：左侧圆标/勾选框（通常 [CategoryAvatar]）；
/// - [title]：分类名 / 标题；
/// - [subtitle]：第二行（时间 · 账户 · 备注）；
/// - [tags]：通用标签列表（渲染为 `#tag`，primary 蓝；当前列表/搜索不传）；
/// - [marks]：状态标记（报销 / 退款 / 不计入，渲染为小胶囊）；
/// - [metaActions]：副行动作（组合入口/周期图标；渲染在 subtitle/amountMeta 下方、
///   tags/marks 之前，使用 `Wrap` 兜底换行）；
/// - [amountCents]：金额（分；null 不显示金额列）；
/// - [amountKind]：金额语义色；
/// - [signed]：金额是否强制带号（支出补 `-`、收入补 `+`）；
/// - [detail]：明细 DTO；提供时按 `detailType`/`sign` 推导语义色与显式符号，
///   金额恒为账本主币 [amountCents] 单行纯数字（不读原币/汇率快照）；
/// - [amountMeta]：附加说明（如账户名）。legacy 模式（[amountColumnWidth] 为 null）保留
///   旧「金额下方右对齐」位置；对齐模式作为左列 [subtitle] 下方一行 caption（单行省略，
///   位于 [metaActions] 之前），不进入金额槽、不影响 `A`；
/// - [amountColumnWidth]：金额列槽宽。非空 = 对齐模式（固定宽 [TrailingAmountColumn]，
///   核心页面必传非空）；null = legacy 兼容模式（旧 48% 右列布局，仅供设计画廊/
///   非核心单测/直接构造测试使用，生产页面禁止省略）；
/// - [trailingSlotWidth]：对齐模式行尾统一预留槽宽（含 trailing 与金额槽之间的 `Tokens.s8`；
///   核心列表为 0）。对齐模式 `trailing != null` 时必须 `> 0`，否则 debug assert 且不渲染 trailing；
/// - [trailing]：行尾附加控件（legacy：紧跟右列；对齐：渲染在 `trailingSlotWidth` 预留槽内）；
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
    this.metaActions = const <Widget>[],
    this.amountCents,
    this.amountKind = MoneyKind.neutral,
    this.signed = true,
    this.detail,
    this.amountMeta,
    this.amountColumnWidth,
    this.trailingSlotWidth = 0,
    this.trailing,
    this.enabled = true,
    this.dense = false,
    this.photos = const <String>[],
    this.compact = false,
    this.onPhotoTap,
    this.onTap,
    this.onLongPress,
    this.currency,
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

  /// 副行动作（组合入口/周期图标等，渲染在 subtitle/amountMeta 下方、tags/marks 之前）。
  final List<Widget> metaActions;

  /// 金额（分）。
  final int? amountCents;

  /// 金额语义色。
  final MoneyKind amountKind;

  /// 金额是否带号。
  final bool signed;

  /// 明细数据（提供时推导语义色与显式符号；金额仍用 [amountCents]）。
  final DetailDto? detail;

  /// 附加说明（账户名等；legacy 在金额下方，对齐模式在左列 subtitle 下方）。
  final String? amountMeta;

  /// 金额列固定槽宽；null = legacy 48% 兼容布局，非空 = 对齐固定槽。
  final double? amountColumnWidth;

  /// 对齐模式行尾统一预留槽宽（含 trailing 与金额槽之间的 `Tokens.s8`）。
  final double trailingSlotWidth;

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

  /// 显式币种（跨账本钻取传入目标账本 `displayCurrencyForBook` 结果；仅用于 decimals）。
  final CurrencyInfo? currency;

  Widget? _buildAmountWidget() {
    final amountCents = this.amountCents;
    if (amountCents == null) return null;
    final detail = this.detail;
    // 仅支出/收入按 detailType 定色；借贷(3)/系统(4)等沿用调用方按 sign 推导的
    // amountKind，保留既有收支配色。
    final effectiveKind = detail == null
        ? amountKind
        : _detailEffectiveKind(detail, amountKind);
    return MoneyText(
      amountCents,
      kind: effectiveKind,
      size: MoneySize.body,
      signed: signed,
      explicitSign: _detailEffectiveSign(detail),
      textAlign: TextAlign.end,
      currency: currency,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final aligned = amountColumnWidth != null;
    final meta = amountMeta;
    final hasMeta = tags.isNotEmpty || marks.isNotEmpty;
    final hasMetaActions = metaActions.isNotEmpty;
    final showInlineAmountMeta = aligned && meta != null && meta.isNotEmpty;

    Widget leftColumn = Column(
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
        if (showInlineAmountMeta) ...<Widget>[
          const SizedBox(height: Tokens.s4),
          Text(
            meta,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: Tokens.fontCaption,
              color: scheme.onSurfaceVariant,
            ),
          ),
        ],
        if (hasMetaActions) ...<Widget>[
          const SizedBox(height: Tokens.s4),
          Wrap(
            spacing: Tokens.s8,
            runSpacing: Tokens.s4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: metaActions,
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
    );

    final amountWidget = _buildAmountWidget();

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
            child: aligned
                ? _alignedRow(leftColumn, amountWidget)
                : _legacyRow(leftColumn, amountWidget, scheme),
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

  /// 对齐模式：固定宽金额槽 + 统一行尾预留槽；不使用逐行 48% 右列。
  Widget _alignedRow(Widget leftColumn, Widget? amountWidget) {
    final width = amountColumnWidth!;
    final showAmount = amountWidget != null && width > 0;
    Widget? trailingSlot;
    if (trailing != null) {
      if (trailingSlotWidth <= 0) {
        assert(
          trailingSlotWidth > 0,
          'DetailRow aligned mode requires trailingSlotWidth > 0 when trailing != null',
        );
        // release：调用方违约，记录错误且不渲染 trailing（避免挤压金额列/溢出）。
        FlutterError.reportError(
          FlutterErrorDetails(
            exception: FlutterError(
              'DetailRow aligned mode requires trailingSlotWidth > 0 when trailing != null',
            ),
          ),
        );
      } else {
        trailingSlot = SizedBox(
          width: trailingSlotWidth,
          child: Align(
            alignment: AlignmentDirectional.centerEnd,
            child: trailing,
          ),
        );
      }
    } else if (trailingSlotWidth > 0) {
      // 无 trailing 行也保留等宽槽，保证同组金额槽右缘一致。
      trailingSlot = SizedBox(width: trailingSlotWidth);
    }
    return Row(
      children: <Widget>[
        if (avatar != null) ...<Widget>[
          avatar!,
          const SizedBox(width: Tokens.s12),
        ],
        Expanded(child: leftColumn),
        if (showAmount) ...<Widget>[
          const SizedBox(width: Tokens.s8),
          TrailingAmountColumn(width: width, child: amountWidget),
        ],
        ?trailingSlot,
      ],
    );
  }

  /// legacy 兼容模式（`amountColumnWidth == null`）：保留旧 48% 右列布局。
  Widget _legacyRow(
    Widget leftColumn,
    Widget? amountWidget,
    ColorScheme scheme,
  ) {
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        // 右列（金额 + 附加说明）最多占 48%，左侧主副文本长名称省略，320dp 不横向溢出。
        final rightMax = constraints.maxWidth * 0.48;
        final meta = amountMeta;
        return Row(
          children: <Widget>[
            if (avatar != null) ...<Widget>[
              avatar!,
              const SizedBox(width: Tokens.s12),
            ],
            Expanded(child: leftColumn),
            if (amountWidget != null) ...<Widget>[
              const SizedBox(width: Tokens.s8),
              ConstrainedBox(
                constraints: BoxConstraints(maxWidth: rightMax),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    amountWidget,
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
      // 固定高度在大字号下会裁字：改为最小高度，随文字自然增高。
      constraints: const BoxConstraints(minHeight: Tokens.markHeight),
      padding: const EdgeInsets.symmetric(horizontal: Tokens.s8, vertical: 1),
      // 注意：这里**不能**用 alignment —— Container 带 alignment 时会撑满父级约束，
      // 在 Wrap 里就变成整行灰条（WP-16 陈列页实测）。宽度交给 Text 自身决定。
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest,
        borderRadius: Tokens.brFull,
      ),
      child: Row(
        // min：让 Row 收缩到文字宽度；Flexible 让窄列/大字号下标记在胶囊内换行或省略，
        // 不同字号/语言下都不会把 Row 撑出可用宽度。
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Flexible(
            child: Text(
              label,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: Tokens.fontCaption,
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
