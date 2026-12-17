// 日分组卡（WP-16）：首页 / 明细列表的整宽日期卡。
//
// 形态（§A3「日卡」/ §05 §1）：
//   行 1：📅 11-29 周日 ………… 收 0.00（绿） 支 0.00（红）
//   行 2..n：明细行（由调用方传 [DetailRow] 等子组件）
// 卡片 16dp 连续圆角、左右边距由外层控制、块间距 12dp（[Tokens.s12]）。
library;

import 'package:material_ui/material_ui.dart';

import '../../currency.dart';
import '../../l10n.dart';
import '../tokens.dart';
import 'app_card.dart';
import 'currency_pill.dart';
import 'money_text.dart';

/// 日分组卡：`DayGroupCard(dateLabel: '11-29 周日', incomeCents: 0, expenseCents: 667,
/// children: [DetailRow(...)])`。
///
/// - [dateLabel]：日期文案（调用方按 02 格式 `MM-dd 周X` 生成）；
/// - [incomeCents]：当日收入合计（分，只展示不重算）；
/// - [expenseCents]：当日支出合计（分）；
/// - [children]：卡片主体行（自动插入分割线）；
/// - [compact]：紧凑样式（WP-21c「明细列表样式 = 紧凑」）：不套卡片、不显示「收/支」合计、
///   日期头内边距降一档、行间 1dp 分隔线通栏；
/// - [onHeaderTap]：点日期头的回调（进入「按日」明细）；
/// - [trailing]：日期头右侧附加控件。
///
/// 存在币种作用域时日期头右侧挂一枚 small 币种胶囊（收/支共用），内部金额不带单位；
/// 无作用域时保留纯数值渲染。
class DayGroupCard extends StatelessWidget {
  /// 创建日分组卡。
  const DayGroupCard({
    super.key,
    required this.dateLabel,
    required this.incomeCents,
    required this.expenseCents,
    required this.children,
    this.compact = false,
    this.onHeaderTap,
    this.trailing,
  });

  /// 日期文案。
  final String dateLabel;

  /// 当日收入合计（分）。
  final int incomeCents;

  /// 当日支出合计（分）。
  final int expenseCents;

  /// 卡片主体行。
  final List<Widget> children;

  /// 紧凑样式（不套卡片、不显示当日合计、行间通栏 1dp 分隔线）。
  final bool compact;

  /// 日期头点击回调。
  final VoidCallback? onHeaderTap;

  /// 日期头右侧附加控件。
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final currency = CurrencyScope.maybeCurrencyOf(context);
    final currencyCode = currency?.code;

    Widget header = Padding(
      padding: EdgeInsets.symmetric(
        horizontal: Tokens.s16,
        vertical: compact ? Tokens.s8 : Tokens.s12,
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: Tokens.touchMin),
        child: LayoutBuilder(
          builder: (BuildContext context, BoxConstraints constraints) {
            // 右侧组非弹性且封顶，日期是唯一 Expanded；短金额时右组收缩贴右，
            // 长金额时只缩放收支数字，胶囊不参与缩放。
            final maxRight = constraints.maxWidth * 0.6;
            return Row(
              children: <Widget>[
                Icon(
                  Icons.calendar_today_outlined,
                  size: Tokens.iconSm,
                  color: scheme.primary,
                ),
                const SizedBox(width: Tokens.s8),
                Expanded(
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: Tokens.s8,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: scheme.surfaceContainerHighest,
                        borderRadius: BorderRadius.circular(Tokens.r8),
                      ),
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerLeft,
                        child: Text(
                          dateLabel,
                          maxLines: 1,
                          softWrap: false,
                          style: theme.textTheme.labelLarge?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                // 紧凑样式不显示当日收/支合计（WP-21c）。
                if (!compact) ...<Widget>[
                  const SizedBox(width: Tokens.s8),
                  ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: maxRight),
                    child: Semantics(
                      container: true,
                      excludeSemantics: true,
                      label: _totalsSemantics(s, currency),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          Flexible(
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              alignment: Alignment.centerRight,
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: <Widget>[
                                  _Total(
                                    label: s.incomeShort,
                                    cents: incomeCents,
                                    kind: MoneyKind.income,
                                  ),
                                  const SizedBox(width: Tokens.s8),
                                  _Total(
                                    label: s.expenseShort,
                                    cents: expenseCents,
                                    kind: MoneyKind.expense,
                                  ),
                                ],
                              ),
                            ),
                          ),
                          if (currencyCode != null) ...<Widget>[
                            const SizedBox(width: Tokens.s8),
                            CurrencyPill(
                              currencyCode,
                              tier: CurrencyPillTier.small,
                            ),
                          ],
                        ],
                      ),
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
    );
    if (onHeaderTap != null) {
      header = Material(
        type: MaterialType.transparency,
        child: InkWell(onTap: onHeaderTap, child: header),
      );
    }

    final rows = <Widget>[
      header,
      for (var i = 0; i < children.length; i++) ...<Widget>[
        if (i > 0)
          Divider(
            height: Tokens.dividerThickness,
            thickness: Tokens.dividerThickness,
            indent: compact ? 0 : Tokens.s16,
            endIndent: compact ? 0 : Tokens.s16,
            color: scheme.outlineVariant,
          ),
        children[i],
      ],
    ];

    if (compact) {
      // 紧凑样式：不套卡片（无圆角/底色/卡片内边距），日头 + 行直接排在页面底色上。
      return Column(children: rows);
    }
    return AppCard(
      padding: EdgeInsets.zero,
      child: Column(children: rows),
    );
  }

  String _totalsSemantics(RstarStrings s, CurrencyInfo? currency) {
    final income = moneyNumberTextOf(
      incomeCents,
      currency: currency,
      kind: MoneyKind.income,
    );
    final expense = moneyNumberTextOf(
      expenseCents,
      currency: currency,
      kind: MoneyKind.expense,
    );
    final code = currency?.code ?? '';
    return '${s.incomeShort} $income ${s.expenseShort} $expense $code'.trim();
  }
}

/// 日期头「收 / 支」合计块。
class _Total extends StatelessWidget {
  const _Total({required this.label, required this.cents, required this.kind});

  final String label;
  final int cents;
  final MoneyKind kind;

  @override
  Widget build(BuildContext context) {
    final color = kind == MoneyKind.income
        ? Tokens.incomeOf(context)
        : Tokens.expenseOf(context);
    // 缩放由外层收支组统一负责（FittedBox 只包数字，胶囊不参与缩放）。
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Text(
          label,
          style: TextStyle(
            fontSize: Tokens.fontCaption,
            color: color,
            fontWeight: FontWeight.w500,
          ),
        ),
        const SizedBox(width: Tokens.s4),
        MoneyText(cents, kind: kind, size: MoneySize.label, showUnit: false),
      ],
    );
  }
}
