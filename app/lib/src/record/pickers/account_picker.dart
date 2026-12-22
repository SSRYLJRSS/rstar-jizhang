// 账户选择器 Sheet（WP-18 / F1-03；共享中立模型版）：顶部「单选 / 组合」段控 +
// 按账户类型分组（组头可折叠 + 组内合计）。
//
// 形态（docs/ui-spec/04-spec-create.md / §A3「选择器 Sheet」）：
// - 顶栏 `← 账户`（[PickerSheet]：返回 + 标题；搜索/新建/更多未提供）；
// - 段控：组合账户由调用方传入 `allowCombo` 开放；选择后返回
//   [AccountPick.combo]；默认 `allowCombo=false`，不伪造账户类型/余额；
// - 分组：组头 = 类型名 + 组内余额合计 + 折叠箭头；行 = 图标 + 名称 + 余额；
// - 账户行语义：button + selected +「账户名 类型 余额」。
library;

import 'package:material_ui/material_ui.dart';

import '../../currency.dart';
import '../../design/components/money_text.dart';
import '../../design/components/picker_sheet.dart';
import '../../design/tokens.dart';
import '../../l10n.dart';
export '../model/record_models.dart' show RecordAccount, accountKindIcon;

import '../model/record_models.dart';
import '../widgets/record_focus.dart';

/// 账户选择结果：单选账户，或用户请求切换到组合账户。
class AccountPick {
  /// 单选结果；[account] 为空表示选择「不使用账户」占位项。
  const AccountPick.single(this.account) : combo = false;

  /// 组合切换结果。
  const AccountPick.combo() : account = null, combo = true;

  /// 单选结果（combo = false 时非空）。
  final RecordAccount? account;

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
  /// [noneLabel] 非空时在列表顶部提供可选占位项，返回空账户的单选结果。
  static Future<AccountPick?> show({
    required BuildContext context,
    required List<RecordAccount> accounts,
    required int selectedId,
    required String title,
    bool allowCombo = false,
    String? comboDisabledHint,
    String? noneLabel,
    FocusNode? returnFocus,
  }) {
    final future = PickerSheet.show<AccountPick>(
      context: context,
      title: title,
      child: _AccountPickerBody(
        accounts: accounts,
        selectedId: selectedId,
        allowCombo: allowCombo,
        comboDisabledHint: comboDisabledHint,
        noneLabel: noneLabel,
      ),
    );
    return withRecordFocusReturn(future, returnFocus);
  }
}

/// 段控 + 分组账户列表。
class _AccountPickerBody extends StatefulWidget {
  const _AccountPickerBody({
    required this.accounts,
    required this.selectedId,
    required this.allowCombo,
    this.comboDisabledHint,
    this.noneLabel,
  });

  final List<RecordAccount> accounts;
  final int selectedId;
  final bool allowCombo;
  final String? comboDisabledHint;
  final String? noneLabel;

  @override
  State<_AccountPickerBody> createState() => _AccountPickerBodyState();
}

class _AccountPickerBodyState extends State<_AccountPickerBody> {
  /// 折叠的账户类型集合（默认全部展开）。
  final Set<int> _collapsed = <int>{};

  /// 按 kind 分组（保持传入的账户排序）。
  Map<int, List<RecordAccount>> get _groups {
    final map = <int, List<RecordAccount>>{};
    for (final a in widget.accounts) {
      map.putIfAbsent(a.kind, () => <RecordAccount>[]).add(a);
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
        if (widget.noneLabel != null) _noneRow(context),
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

  /// 「不使用账户」占位行：与账户行同一命中区、选中语义。
  Widget _noneRow(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final label = widget.noneLabel!;
    final selected = widget.selectedId == 0;
    void select() => Navigator.of(context).pop(const AccountPick.single(null));
    return Semantics(
      button: true,
      selected: selected,
      label: label,
      onTap: select,
      excludeSemantics: true,
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          key: const ValueKey<String>('accountPicker.none'),
          onTap: select,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: Tokens.rowHeight),
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: Tokens.s16,
                vertical: Tokens.s8,
              ),
              child: Row(
                children: <Widget>[
                  Icon(
                    Icons.block_outlined,
                    size: Tokens.iconLg,
                    color: scheme.onSurfaceVariant,
                  ),
                  const SizedBox(width: Tokens.s12),
                  Expanded(
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: Tokens.fontBody,
                        fontWeight: selected
                            ? FontWeight.w600
                            : FontWeight.w400,
                        color: scheme.onSurface,
                      ),
                    ),
                  ),
                  if (selected)
                    Icon(
                      Icons.check,
                      size: Tokens.iconMd,
                      color: scheme.primary,
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 一个账户类型分组：组头（类型名 + 合计 + 折叠箭头）+ 组内行。
  Widget _groupSection(
    BuildContext context,
    int kind,
    List<RecordAccount> accounts,
  ) {
    final s = stringsOf(context);
    final scheme = Theme.of(context).colorScheme;
    final collapsed = _collapsed.contains(kind);
    // 组内合计：账户缓存余额求和（展示口径，不做业务换算）
    var total = 0;
    for (final a in accounts) {
      total += a.balanceCents;
    }
    final currency = CurrencyScope.maybeCurrencyOf(context);
    final heading = s.accountKindName(kind);
    final totalText = moneyTextOf(total, currency: currency);
    void toggle() => setState(() {
      if (collapsed) {
        _collapsed.remove(kind);
      } else {
        _collapsed.add(kind);
      }
    });
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Semantics(
          button: true,
          label: '$heading $totalText',
          onTap: toggle,
          excludeSemantics: true,
          child: Material(
            type: MaterialType.transparency,
            child: InkWell(
              onTap: toggle,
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
                          heading,
                          style: TextStyle(
                            fontSize: Tokens.fontLabel,
                            fontWeight: FontWeight.w500,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                      Text(
                        totalText,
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
        ),
        if (!collapsed)
          for (final a in accounts) _accountRow(context, a, currency, s),
      ],
    );
  }

  Widget _accountRow(
    BuildContext context,
    RecordAccount account,
    CurrencyInfo? currency,
    RstarStrings s,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final selected = account.id == widget.selectedId;
    final balanceText = moneyTextOf(account.balanceCents, currency: currency);
    final kindText = s.accountKindName(account.kind);
    final label = '${account.name} $kindText $balanceText';
    void select() => Navigator.of(context).pop(AccountPick.single(account));
    return Semantics(
      button: true,
      selected: selected,
      label: label,
      onTap: select,
      excludeSemantics: true,
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          onTap: select,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: Tokens.rowHeight),
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: Tokens.s16,
                vertical: Tokens.s8,
              ),
              child: Row(
                children: <Widget>[
                  Icon(
                    accountKindIcon(account.kind),
                    size: Tokens.iconLg,
                    color: scheme.primary,
                  ),
                  const SizedBox(width: Tokens.s12),
                  Expanded(
                    child: Text(
                      account.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: Tokens.fontBody,
                        fontWeight: selected
                            ? FontWeight.w600
                            : FontWeight.w400,
                        color: scheme.onSurface,
                      ),
                    ),
                  ),
                  Text(
                    balanceText,
                    style: TextStyle(
                      fontSize: Tokens.fontBody,
                      fontWeight: FontWeight.w500,
                      color: scheme.onSurfaceVariant,
                      fontFeatures: const <FontFeature>[
                        FontFeature.tabularFigures(),
                      ],
                    ),
                  ),
                  if (selected) ...<Widget>[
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
    );
  }
}
