// 组合账户分片金额编辑器（F1-03）：勾选至少两个账户，逐户输入金额，
// 合计必须等于账单金额；保存返回 [ComboPartInput] 列表。
//
// 控制器由本页 State 持有并在 dispose 释放，避免路由退场动画期间
// 使用已释放的 TextEditingController。

import 'package:material_ui/material_ui.dart';

import '../../amount.dart' show splitEvenlyCents, tryParseAmountText;
import '../../currency.dart';
import '../../design/components/money_text.dart';
import '../../design/components/picker_sheet.dart';
import '../../design/tokens.dart';
import '../../l10n.dart';
import '../../rust/api.dart';
import '../../record/model/record_models.dart' show accountKindIcon;

abstract final class ComboAccountSheet {
  /// 打开组合编辑器；取消返回 null。
  ///
  /// [onRevertToSingle] 非空时（仅新建态）在底栏提供「改回单账户」；
  /// [lockedHint] 非空时（编辑已有组合）提示不可切回单账户；
  /// [currency] 显式指定账本有效币种（跨账本编辑时覆盖全局作用域）。
  static Future<List<ComboPartInput>?> show({
    required BuildContext context,
    required List<AccountDto> accounts,
    required int totalCents,
    required List<ComboPartInput> initial,
    VoidCallback? onRevertToSingle,
    String? lockedHint,
    CurrencyInfo? currency,
  }) {
    return PickerSheet.show<List<ComboPartInput>>(
      context: context,
      title: stringsOf(context).comboAccountTitle,
      child: _ComboAccountBody(
        accounts: accounts,
        totalCents: totalCents,
        initial: initial,
        onRevertToSingle: onRevertToSingle,
        lockedHint: lockedHint,
        currency: currency,
      ),
    );
  }
}

class _ComboAccountBody extends StatefulWidget {
  const _ComboAccountBody({
    required this.accounts,
    required this.totalCents,
    required this.initial,
    this.onRevertToSingle,
    this.lockedHint,
    this.currency,
  });

  final List<AccountDto> accounts;
  final int totalCents;
  final List<ComboPartInput> initial;
  final VoidCallback? onRevertToSingle;
  final String? lockedHint;
  final CurrencyInfo? currency;

  @override
  State<_ComboAccountBody> createState() => _ComboAccountBodyState();
}

class _ComboAccountBodyState extends State<_ComboAccountBody> {
  final Map<int, TextEditingController> _controllers =
      <int, TextEditingController>{};
  final Set<int> _selected = <int>{};
  String? _error;

  bool _initialTextReady = false;

  CurrencyInfo? get _effectiveCurrency =>
      widget.currency ?? CurrencyScope.maybeCurrencyOf(context);

  @override
  void initState() {
    super.initState();
    for (final a in widget.accounts) {
      _controllers[a.id] = TextEditingController();
      if (widget.initial.any((p) => p.accountId.toInt() == a.id)) {
        _selected.add(a.id);
      }
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_initialTextReady) return;
    _initialTextReady = true;
    final currency = _effectiveCurrency;
    for (final a in widget.accounts) {
      for (final p in widget.initial) {
        if (p.accountId.toInt() == a.id && p.amountCents > 0) {
          _controllers[a.id]!.text = moneyInputTextOf(
            p.amountCents.toInt(),
            currency: currency,
          );
          break;
        }
      }
    }
  }

  @override
  void dispose() {
    for (final c in _controllers.values) {
      c.dispose();
    }
    super.dispose();
  }

  /// 金额文本 → 分；空 = 0；非法返回 null。
  int? _parseYuan(String raw) {
    final t = raw.trim();
    if (t.isEmpty) return 0;
    return tryParseAmountText(t, decimals: _effectiveCurrency?.decimals ?? 2);
  }

  void _splitEvenly() {
    if (widget.accounts.isEmpty) return;
    final currency = _effectiveCurrency;
    final shares = splitEvenlyCents(
      widget.totalCents,
      widget.accounts.length,
      decimals: currency?.decimals ?? 2,
    );
    setState(() {
      _selected
        ..clear()
        ..addAll(widget.accounts.map((a) => a.id));
      for (var i = 0; i < widget.accounts.length; i++) {
        _controllers[widget.accounts[i].id]!.text = moneyInputTextOf(
          shares[i],
          currency: currency,
        );
      }
      _error = null;
    });
  }

  void _submit() {
    final s = stringsOf(context);
    if (_selected.length < 2) {
      setState(() => _error = s.msgComboAtLeastTwo);
      return;
    }
    var sum = 0;
    final out = <ComboPartInput>[];
    for (final a in widget.accounts) {
      if (!_selected.contains(a.id)) continue;
      final cents = _parseYuan(_controllers[a.id]!.text);
      if (cents == null) {
        setState(() => _error = s.msgComboSumMismatch);
        return;
      }
      // CT-20：每个选中分片金额必须大于 0，禁止提交 0/负分片。
      if (cents <= 0) {
        setState(() => _error = s.comboPartAmountMustPositive);
        return;
      }
      sum += cents;
      out.add(
        ComboPartInput(accountId: a.id, amountCents: cents, targetAccountId: 0),
      );
    }
    if (sum != widget.totalCents) {
      setState(() => _error = s.msgComboSumMismatch);
      return;
    }
    Navigator.of(context).pop(out);
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final currency = _effectiveCurrency;
    final decimals = currency?.decimals ?? 2;
    final scheme = Theme.of(context).colorScheme;
    var sum = 0;
    for (final a in widget.accounts) {
      if (!_selected.contains(a.id)) continue;
      final cents = _parseYuan(_controllers[a.id]!.text);
      if (cents != null) sum += cents;
    }
    final lockedHint = widget.lockedHint;
    final onRevert = widget.onRevertToSingle;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: Tokens.s16,
            vertical: Tokens.s8,
          ),
          child: Text(
            '${s.totalLabel} ${moneyTextOf(widget.totalCents, currency: currency)}   '
            '${s.comboAccount} ${moneyTextOf(sum, currency: currency)}',
            style: TextStyle(
              fontSize: Tokens.fontLabel,
              color: scheme.onSurfaceVariant,
            ),
          ),
        ),
        if (lockedHint != null && lockedHint.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(
              Tokens.s16,
              0,
              Tokens.s16,
              Tokens.s8,
            ),
            child: Text(
              lockedHint,
              key: const ValueKey<String>('comboSheet.lockedHint'),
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
        for (final a in widget.accounts)
          Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: Tokens.s16,
              vertical: Tokens.s4,
            ),
            child: Row(
              children: <Widget>[
                Checkbox(
                  value: _selected.contains(a.id),
                  onChanged: (bool? on) => setState(() {
                    if (on ?? false) {
                      _selected.add(a.id);
                    } else {
                      _selected.remove(a.id);
                    }
                    _error = null;
                  }),
                ),
                Icon(
                  accountKindIcon(a.kind),
                  size: Tokens.iconMd,
                  color: scheme.primary,
                ),
                const SizedBox(width: Tokens.s8),
                Expanded(
                  child: Text(
                    a.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: Tokens.fontBody),
                  ),
                ),
                SizedBox(
                  width: 120,
                  child: TextField(
                    controller: _controllers[a.id],
                    enabled: _selected.contains(a.id),
                    textAlign: TextAlign.end,
                    keyboardType: TextInputType.numberWithOptions(
                      decimal: decimals == 2,
                    ),
                    decoration: InputDecoration(
                      isDense: true,
                      hintText: decimals == 0 ? '0' : '0.00',
                    ),
                    onChanged: (_) => setState(() => _error = null),
                  ),
                ),
              ],
            ),
          ),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: Tokens.s16,
              vertical: Tokens.s4,
            ),
            child: Text(
              _error!,
              style: TextStyle(fontSize: Tokens.fontLabel, color: scheme.error),
            ),
          ),
        Padding(
          padding: const EdgeInsets.all(Tokens.s16),
          child: Wrap(
            alignment: WrapAlignment.end,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: Tokens.s8,
            runSpacing: Tokens.s4,
            children: <Widget>[
              TextButton(onPressed: _splitEvenly, child: Text(s.splitEvenly)),
              if (onRevert != null)
                TextButton(
                  key: const ValueKey<String>('comboSheet.revertToSingle'),
                  onPressed: () {
                    onRevert();
                    Navigator.of(context).pop();
                  },
                  child: Text(s.comboRevertToSingle),
                ),
              TextButton(
                onPressed: () => Navigator.of(context).pop(),
                child: Text(s.cancel),
              ),
              FilledButton(onPressed: _submit, child: Text(s.save)),
            ],
          ),
        ),
      ],
    );
  }
}
