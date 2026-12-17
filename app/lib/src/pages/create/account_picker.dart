// 账户选择器 Sheet（WP-18 / F1-03）：顶部「单选 / 组合」段控 + 按账户类型分组
// （组头可折叠 + 组内合计）。
//
// 形态（docs/ui-spec/04-spec-create.md / §A3「选择器 Sheet」）：
// - 顶栏 `← 账户`（[PickerSheet]：返回 + 标题；搜索/新建/更多未提供）；
// - 段控：组合账户由调用方传入 `allowCombo` 开放；选择后返回
//   [AccountPick.combo]，总额与分片金额在 [ComboAccountSheet] 里录入；
// - 分组：组头 = 类型名 + 组内余额合计 + 折叠箭头；行 = 图标 + 名称 + 余额。
library;

import 'package:material_ui/material_ui.dart';

import '../../currency.dart';
import '../../design/components/money_text.dart';
import '../../design/components/picker_sheet.dart';
import '../../design/tokens.dart';
import '../../l10n.dart';
import '../../rust/api.dart';

/// 账户类型 → 线性图标（口径与旧 UI 账户页同类分组一致）。
IconData accountKindIcon(int kind) => switch (kind) {
  0 => Icons.payments_outlined, // 现金
  1 => Icons.account_balance_outlined, // 储蓄卡
  2 => Icons.credit_card_outlined, // 信用卡
  3 => Icons.pie_chart_outline, // 净资产账户
  4 => Icons.trending_up, // 投资
  5 => Icons.card_giftcard_outlined, // 储值卡
  6 => Icons.smartphone_outlined, // 虚拟账户
  _ => Icons.request_quote_outlined, // 借款负债
};

/// 账户选择结果：单选账户，或用户请求切换到组合账户（F1-03）。
class AccountPick {
  const AccountPick.single(AccountDto this.account) : combo = false;

  const AccountPick.combo() : account = null, combo = true;

  /// 单选结果（combo = false 时非空）。
  final AccountDto? account;

  /// 用户点了「组合」。
  final bool combo;
}

/// 账户选择器：`AccountPickerSheet.show(context: ..., accounts: ..., ...)`。
abstract final class AccountPickerSheet {
  /// 打开账户选择器（取消返回 null）。
  ///
  /// [allowCombo] = true 时「组合」段控可用：点选后立即返回
  /// [AccountPick.combo]，由调用方打开分账户金额编辑器（本 Sheet 不持有总额）。
  /// [comboDisabledHint] 非空且组合不可用时在段控下方说明原因（如借贷禁止组合）。
  static Future<AccountPick?> show({
    required BuildContext context,
    required List<AccountDto> accounts,
    required int selectedId,
    required String title,
    bool allowCombo = false,
    String? comboDisabledHint,
  }) {
    return PickerSheet.show<AccountPick>(
      context: context,
      title: title,
      child: _AccountPickerBody(
        accounts: accounts,
        selectedId: selectedId,
        allowCombo: allowCombo,
        comboDisabledHint: comboDisabledHint,
      ),
    );
  }
}

/// 段控 + 分组账户列表。
class _AccountPickerBody extends StatefulWidget {
  const _AccountPickerBody({
    required this.accounts,
    required this.selectedId,
    required this.allowCombo,
    this.comboDisabledHint,
  });

  final List<AccountDto> accounts;
  final int selectedId;
  final bool allowCombo;
  final String? comboDisabledHint;

  @override
  State<_AccountPickerBody> createState() => _AccountPickerBodyState();
}

class _AccountPickerBodyState extends State<_AccountPickerBody> {
  /// 折叠的账户类型集合（默认全部展开）。
  final Set<int> _collapsed = <int>{};

  /// 按 kind 分组（保持 bridge 给出的账户排序）。
  Map<int, List<AccountDto>> get _groups {
    final map = <int, List<AccountDto>>{};
    for (final a in widget.accounts) {
      map.putIfAbsent(a.kind, () => <AccountDto>[]).add(a);
    }
    return map;
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final groups = _groups;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        // 单选 / 组合段控（组合是否可用由调用方决定）
        Padding(
          padding: const EdgeInsets.symmetric(vertical: Tokens.s12),
          child: Center(
            child: SegmentedButton<bool>(
              showSelectedIcon: false,
              segments: <ButtonSegment<bool>>[
                ButtonSegment<bool>(value: false, label: Text(s.singleAccount)),
                ButtonSegment<bool>(
                  value: true,
                  label: Text(s.comboAccount),
                  enabled: widget.allowCombo,
                ),
              ],
              selected: const <bool>{false},
              onSelectionChanged: (Set<bool> selection) {
                if (selection.contains(true)) {
                  Navigator.of(context).pop(const AccountPick.combo());
                }
              },
            ),
          ),
        ),
        if (!widget.allowCombo &&
            widget.comboDisabledHint != null &&
            widget.comboDisabledHint!.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(
              Tokens.s16,
              0,
              Tokens.s16,
              Tokens.s8,
            ),
            child: Text(
              widget.comboDisabledHint!,
              key: const Key('accountPicker.comboDisabledHint'),
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: Tokens.fontCaption,
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
        if (widget.accounts.isEmpty)
          Padding(
            padding: const EdgeInsets.all(Tokens.s24),
            child: Text(
              s.msgNoAccount,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: Tokens.fontBody,
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
        for (final entry in groups.entries)
          _groupSection(context, entry.key, entry.value),
      ],
    );
  }

  /// 一个账户类型分组：组头（类型名 + 合计 + 折叠箭头）+ 组内行。
  Widget _groupSection(
    BuildContext context,
    int kind,
    List<AccountDto> accounts,
  ) {
    final s = stringsOf(context);
    final scheme = Theme.of(context).colorScheme;
    final collapsed = _collapsed.contains(kind);
    // 组内合计：账户缓存余额求和（展示口径，不做业务换算）
    var total = 0;
    for (final a in accounts) {
      total += a.balanceCents;
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Material(
          type: MaterialType.transparency,
          child: InkWell(
            onTap: () => setState(() {
              if (collapsed) {
                _collapsed.remove(kind);
              } else {
                _collapsed.add(kind);
              }
            }),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: Tokens.touchMin),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: Tokens.s16,
                  vertical: Tokens.s8,
                ),
                child: Row(
                  children: <Widget>[
                    Expanded(
                      child: Text(
                        s.accountKindName(kind),
                        style: TextStyle(
                          fontSize: Tokens.fontLabel,
                          fontWeight: FontWeight.w500,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                    Text(
                      moneyTextOf(
                        total,
                        currency: CurrencyScope.maybeCurrencyOf(context),
                      ),
                      style: TextStyle(
                        fontSize: Tokens.fontLabel,
                        color: scheme.onSurfaceVariant,
                        fontFeatures: const <FontFeature>[
                          FontFeature.tabularFigures(),
                        ],
                      ),
                    ),
                    const SizedBox(width: Tokens.s4),
                    Icon(
                      collapsed ? Icons.expand_more : Icons.expand_less,
                      size: Tokens.iconMd,
                      color: scheme.onSurfaceVariant,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        if (!collapsed)
          for (final a in accounts)
            Material(
              type: MaterialType.transparency,
              child: InkWell(
                onTap: () => Navigator.of(context).pop(AccountPick.single(a)),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(
                    minHeight: Tokens.rowHeight,
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: Tokens.s16,
                      vertical: Tokens.s8,
                    ),
                    child: Row(
                      children: <Widget>[
                        Icon(
                          accountKindIcon(a.kind),
                          size: Tokens.iconLg,
                          color: scheme.primary,
                        ),
                        const SizedBox(width: Tokens.s12),
                        Expanded(
                          child: Text(
                            a.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: Tokens.fontBody,
                              fontWeight: a.id == widget.selectedId
                                  ? FontWeight.w600
                                  : FontWeight.w400,
                              color: scheme.onSurface,
                            ),
                          ),
                        ),
                        Text(
                          moneyTextOf(
                            a.balanceCents,
                            currency: CurrencyScope.maybeCurrencyOf(context),
                          ),
                          style: TextStyle(
                            fontSize: Tokens.fontBody,
                            fontWeight: FontWeight.w500,
                            color: scheme.onSurfaceVariant,
                            fontFeatures: const <FontFeature>[
                              FontFeature.tabularFigures(),
                            ],
                          ),
                        ),
                        if (a.id == widget.selectedId) ...<Widget>[
                          const SizedBox(width: Tokens.s8),
                          Icon(
                            Icons.check,
                            size: Tokens.iconMd,
                            color: scheme.primary,
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
            ),
      ],
    );
  }
}
