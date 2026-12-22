// 共享账户展示：账户值（图标 + 名称）、账户表单行与转账双端行。
library;

import 'package:material_ui/material_ui.dart';

import '../../design/tokens.dart';
import '../model/record_models.dart';
import 'record_field_feedback.dart';
import 'record_field_row.dart';

/// 账户值：组合文本、选中账户（图标 + 名称）或「未选择」占位。
class RecordAccountValue extends StatelessWidget {
  /// 创建账户值。
  const RecordAccountValue({
    super.key,
    this.account,
    this.comboLabel,
    required this.unselectedLabel,
    this.valueKey,
  });

  /// 选中账户（null = 未选）。
  final RecordAccount? account;

  /// 组合账户展示文案（非空时优先于 [account]）。
  final String? comboLabel;

  /// 未选择占位文案。
  final String unselectedLabel;

  /// 文本 key。
  final Key? valueKey;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final combo = comboLabel;
    if (combo != null) {
      return Row(
        key: valueKey,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Icon(
            Icons.account_balance_wallet_outlined,
            size: Tokens.iconMd,
            color: scheme.primary,
          ),
          const SizedBox(width: Tokens.s8),
          Flexible(child: RecordValueText(combo, placeholder: false)),
        ],
      );
    }
    final selected = account;
    if (selected == null) {
      return RecordValueText(
        unselectedLabel,
        textKey: valueKey,
        placeholder: true,
      );
    }
    return Row(
      key: valueKey,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Icon(
          accountKindIcon(selected.kind),
          size: Tokens.iconMd,
          color: scheme.primary,
        ),
        const SizedBox(width: Tokens.s8),
        Flexible(child: RecordValueText(selected.name, placeholder: false)),
      ],
    );
  }
}

/// 账户表单行：标签 + 账户值 + 可选提示。
class RecordAccountRow extends StatelessWidget {
  /// 创建账户行。
  const RecordAccountRow({
    super.key,
    this.rowKey,
    required this.label,
    this.labelKey,
    this.account,
    this.comboLabel,
    required this.unselectedLabel,
    this.valueKey,
    this.onTap,
    this.focusNode,
    this.hint,
    this.hintKey,
    this.showChevron = false,
    this.trailingKey,
  });

  /// 整行 key。
  final Key? rowKey;

  /// 左侧标签。
  final String label;

  /// 标签 key。
  final Key? labelKey;

  /// 选中账户。
  final RecordAccount? account;

  /// 组合展示文案。
  final String? comboLabel;

  /// 未选择占位文案。
  final String unselectedLabel;

  /// 值文本 key。
  final Key? valueKey;

  /// 点击回调。
  final VoidCallback? onTap;

  /// 触发控件焦点节点。
  final FocusNode? focusNode;

  /// 行下方提示文案（如编辑组合锁定单账户）。
  final String? hint;

  /// 提示文本 key。
  final Key? hintKey;

  /// 是否显示右箭头。
  final bool showChevron;

  /// 右箭头 key。
  final Key? trailingKey;

  @override
  Widget build(BuildContext context) {
    final row = CreateFieldRow(
      key: rowKey,
      label: label,
      labelKey: labelKey,
      value: RecordAccountValue(
        account: account,
        comboLabel: comboLabel,
        unselectedLabel: unselectedLabel,
        valueKey: valueKey,
      ),
      showChevron: showChevron,
      trailingKey: trailingKey,
      onTap: onTap,
      focusNode: focusNode,
    );
    final hintText = hint;
    if (hintText == null) return row;
    final scheme = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        row,
        Padding(
          padding: const EdgeInsets.fromLTRB(
            Tokens.s16,
            0,
            Tokens.s16,
            Tokens.s8,
          ),
          child: Text(
            hintText,
            key: hintKey,
            style: TextStyle(
              fontSize: Tokens.fontCaption,
              color: scheme.onSurfaceVariant,
            ),
          ),
        ),
      ],
    );
  }
}

/// 转账双端账户行：转出账户 ⇄ 转入账户。
class RecordTransferAccountRow extends StatelessWidget {
  /// 创建转账双端行。
  const RecordTransferAccountRow({
    super.key,
    this.rowKey,
    required this.fromAccount,
    required this.toAccount,
    required this.unselectedLabel,
    this.fromComboLabel,
    this.fromKey,
    this.toKey,
    required this.onPickFrom,
    required this.onPickTo,
    this.fromFocusNode,
    this.toFocusNode,
    this.fromSemanticLabel,
    this.toSemanticLabel,
    this.fromSelected,
    this.toSelected,
    this.hint,
    this.hintKey,
  });

  /// 整行 key。
  final Key? rowKey;

  /// 转出账户。
  final RecordAccount? fromAccount;

  /// 转入账户。
  final RecordAccount? toAccount;

  /// 转出端组合账户展示文案（非空时优先于 [fromAccount]）。
  final String? fromComboLabel;

  /// 未选择占位文案。
  final String unselectedLabel;

  /// 转出值 key。
  final Key? fromKey;

  /// 转入值 key。
  final Key? toKey;

  /// 点击转出账户回调。
  final VoidCallback onPickFrom;

  /// 点击转入账户回调。
  final VoidCallback onPickTo;

  /// 转出触发焦点节点。
  final FocusNode? fromFocusNode;

  /// 转入触发焦点节点。
  final FocusNode? toFocusNode;

  /// 转出端无障碍标签（非空时以独立 button/selected 节点暴露）。
  final String? fromSemanticLabel;

  /// 转入端无障碍标签（非空时以独立 button/selected 节点暴露）。
  final String? toSemanticLabel;

  /// 转出端是否视为已选（仅语义使用）。
  final bool? fromSelected;

  /// 转入端是否视为已选（仅语义使用）。
  final bool? toSelected;

  /// 行下方提示文案。
  final String? hint;

  /// 提示文本 key。
  final Key? hintKey;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final row = Material(
      type: MaterialType.transparency,
      child: ConstrainedBox(
        key: rowKey,
        constraints: const BoxConstraints(minHeight: Tokens.rowHeight),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: Tokens.s16),
          child: Row(
            children: <Widget>[
              Expanded(
                child: _wrapEndpointSemantics(
                  label: fromSemanticLabel,
                  selected: fromSelected ?? fromAccount != null,
                  onTap: onPickFrom,
                  child: InkWell(
                    focusNode: fromFocusNode,
                    onTap: onPickFrom,
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(
                        minHeight: Tokens.rowHeight,
                      ),
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: RecordAccountValue(
                          account: fromAccount,
                          comboLabel: fromComboLabel,
                          unselectedLabel: unselectedLabel,
                          valueKey: fromKey,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              Icon(
                Icons.swap_horiz,
                size: Tokens.iconMd,
                color: scheme.onSurfaceVariant,
              ),
              Expanded(
                child: _wrapEndpointSemantics(
                  label: toSemanticLabel,
                  selected: toSelected ?? toAccount != null,
                  onTap: onPickTo,
                  child: InkWell(
                    focusNode: toFocusNode,
                    onTap: onPickTo,
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(
                        minHeight: Tokens.rowHeight,
                      ),
                      child: Align(
                        alignment: Alignment.centerRight,
                        child: RecordAccountValue(
                          account: toAccount,
                          unselectedLabel: unselectedLabel,
                          valueKey: toKey,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    final hintText = hint;
    if (hintText == null) return row;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        row,
        Padding(
          padding: const EdgeInsets.fromLTRB(
            Tokens.s16,
            0,
            Tokens.s16,
            Tokens.s8,
          ),
          child: Text(
            hintText,
            key: hintKey,
            style: TextStyle(
              fontSize: Tokens.fontCaption,
              color: scheme.onSurfaceVariant,
            ),
          ),
        ),
      ],
    );
  }

  /// 仅当调用方给出语义标签时包一层 button/selected；缺省保持旧树不变。
  Widget _wrapEndpointSemantics({
    required String? label,
    required bool selected,
    required VoidCallback onTap,
    required Widget child,
  }) {
    final text = label;
    if (text == null) return child;
    return Semantics(
      button: true,
      selected: selected,
      label: text,
      onTap: onTap,
      excludeSemantics: true,
      child: child,
    );
  }
}
