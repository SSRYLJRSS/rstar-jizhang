// 退款管理 Sheet（F1-02）：列出父账单的退款子单，支持新增/编辑/删除。
//
// 语义（原 App `DetailRefundModel` + ADR-0039 D5）：
// - 一笔账单可多次部分退款；累计不得超过原金额；
// - 支出退款把钱退回（子单正值），收入退款把钱退出（子单负值）；
// - 父账单统计按 `amount - refund` 净额，子单不重复计入收支。
library;

import 'package:material_ui/material_ui.dart';

import '../../amount.dart' show tryParseAmountText;
import '../../currency.dart';
import '../../design/components/money_text.dart';
import '../../design/components/picker_sheet.dart';
import '../../design/tokens.dart';
import '../../format.dart';
import '../../l10n.dart';
import '../../rust/api.dart';

/// 退款管理面板。
abstract final class RefundManageSheet {
  /// 打开退款管理。写操作由页面注入（仍经 CreateDataSource）；关闭后由页面重载。
  static Future<void> show({
    required BuildContext context,
    required int parentId,
    required int parentAmountCents,
    required int parentAccountId,
    required int defaultTimeMs,
    required List<AccountDto> accounts,
    required List<RefundDto> initial,
    required Future<List<RefundDto>> Function() reload,
    required Future<void> Function(RefundSaveInput input) onSave,
    required Future<void> Function(int id) onDelete,
  }) {
    final s = stringsOf(context);
    final currency = CurrencyScope.maybeCurrencyOf(context);
    final scheme = Theme.of(context).colorScheme;
    var list = <RefundDto>[...initial];

    Future<void> refresh(StateSetter setSheetState) async {
      final next = await reload();
      setSheetState(() => list = <RefundDto>[...next]);
    }

    Future<void> edit(
      BuildContext context,
      StateSetter setSheetState, {
      RefundDto? existing,
    }) async {
      final otherTotal = list
          .where((r) => existing == null || r.id != existing.id)
          .fold<int>(0, (sum, r) => sum + r.amountCents);
      final remaining = parentAmountCents - otherTotal;
      final input = await _RefundEditor.show(
        context: context,
        existing: existing,
        remainingCents: remaining,
        accounts: accounts,
        parentId: parentId,
        defaultAccountId: existing?.accountId ?? parentAccountId,
        defaultTimeMs: existing?.timeMs ?? defaultTimeMs,
      );
      if (input == null) return;
      try {
        await onSave(input);
        await refresh(setSheetState);
      } catch (e) {
        if (context.mounted) _snack(context, userError(e, s));
      }
    }

    Future<void> remove(
      BuildContext context,
      StateSetter setSheetState,
      RefundDto r,
    ) async {
      final ok = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(s.delete),
          content: Text(
            '${s.refundTitle} ${moneyTextOf(r.amountCents, currency: currency)}',
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: Text(s.cancel),
            ),
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: Text(s.delete),
            ),
          ],
        ),
      );
      if (ok != true) return;
      try {
        await onDelete(r.id);
        await refresh(setSheetState);
      } catch (e) {
        if (context.mounted) _snack(context, userError(e, s));
      }
    }

    return PickerSheet.show<void>(
      context: context,
      title: s.refundTitle,
      child: StatefulBuilder(
        builder: (BuildContext context, StateSetter setSheetState) {
          final total = list.fold<int>(0, (sum, r) => sum + r.amountCents);
          final remaining = parentAmountCents - total;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: Tokens.s16,
                  vertical: Tokens.s8,
                ),
                child: Text(
                  '${s.refundedTotal} ${moneyTextOf(total, currency: currency)} · '
                  '${s.refundable} ${moneyTextOf(remaining, currency: currency)}',
                  style: TextStyle(
                    fontSize: Tokens.fontLabel,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
              if (list.isEmpty)
                Padding(
                  padding: const EdgeInsets.all(Tokens.s24),
                  child: Text(
                    s.noRefund,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: Tokens.fontBody,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                )
              else
                for (final r in list)
                  ListTile(
                    title: Text(moneyTextOf(r.amountCents, currency: currency)),
                    subtitle: Text(
                      '${_dateText(r.timeMs)} · ${r.accountName}'
                      '${r.differenceCents > 0 ? ' · ${s.refundDifference} ${moneyTextOf(r.differenceCents, currency: currency)}' : ''}'
                      '${r.remark.isEmpty ? '' : ' · ${r.remark}'}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        IconButton(
                          icon: const Icon(Icons.edit_outlined),
                          tooltip: s.edit,
                          onPressed: () =>
                              edit(context, setSheetState, existing: r),
                        ),
                        IconButton(
                          icon: const Icon(Icons.delete_outline),
                          tooltip: s.delete,
                          onPressed: () => remove(context, setSheetState, r),
                        ),
                      ],
                    ),
                    onTap: () => edit(context, setSheetState, existing: r),
                  ),
              Padding(
                padding: const EdgeInsets.all(Tokens.s16),
                child: OutlinedButton.icon(
                  onPressed: remaining <= 0
                      ? null
                      : () => edit(context, setSheetState),
                  icon: const Icon(Icons.add, size: Tokens.iconMd),
                  label: Text(s.addRefund),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  static String _dateText(int ms) {
    final t = DateTime.fromMillisecondsSinceEpoch(ms);
    String two(int v) => v.toString().padLeft(2, '0');
    return '${t.year}-${two(t.month)}-${two(t.day)}';
  }

  static void _snack(BuildContext context, String message) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }
}

/// 退款金额/日期/账户/备注编辑器。
class _RefundEditor extends StatefulWidget {
  const _RefundEditor({
    required this.existing,
    required this.remainingCents,
    required this.accounts,
    required this.parentId,
    required this.defaultAccountId,
    required this.defaultTimeMs,
  });

  final RefundDto? existing;
  final int remainingCents;
  final List<AccountDto> accounts;
  final int parentId;
  final int defaultAccountId;
  final int defaultTimeMs;

  static Future<RefundSaveInput?> show({
    required BuildContext context,
    required RefundDto? existing,
    required int remainingCents,
    required List<AccountDto> accounts,
    required int parentId,
    required int defaultAccountId,
    required int defaultTimeMs,
  }) => showDialog<RefundSaveInput>(
    context: context,
    builder: (_) => _RefundEditor(
      existing: existing,
      remainingCents: remainingCents,
      accounts: accounts,
      parentId: parentId,
      defaultAccountId: defaultAccountId,
      defaultTimeMs: defaultTimeMs,
    ),
  );

  @override
  State<_RefundEditor> createState() => _RefundEditorState();
}

class _RefundEditorState extends State<_RefundEditor> {
  final TextEditingController _amount = TextEditingController();
  final TextEditingController _remark = TextEditingController();
  final TextEditingController _difference = TextEditingController();
  bool _prefilled = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_prefilled) return;
    _prefilled = true;
    final currency = CurrencyScope.maybeCurrencyOf(context);
    _remark.text = widget.existing?.remark ?? '';
    final existing = widget.existing;
    if (existing != null) {
      _amount.text = moneyTextOf(
        existing.amountCents,
        currency: currency,
        showUnit: false,
      );
      if (existing.differenceCents > 0) {
        _difference.text = moneyTextOf(
          existing.differenceCents,
          currency: currency,
          showUnit: false,
        );
      }
    }
  }

  late int _timeMs = widget.existing?.timeMs ?? widget.defaultTimeMs;
  late int _accountId =
      widget.accounts.any((a) => a.id == widget.defaultAccountId)
      ? widget.defaultAccountId
      : (widget.accounts.isEmpty ? 0 : widget.accounts.first.id);
  String? _error;

  @override
  void dispose() {
    _amount.dispose();
    _remark.dispose();
    _difference.dispose();
    super.dispose();
  }

  int? _parseYuan(String raw) {
    final t = raw.trim();
    if (t.isEmpty) return null;
    return tryParseAmountText(
      t,
      decimals: CurrencyScope.maybeCurrencyOf(context)?.decimals ?? 2,
    );
  }

  Future<void> _pickDate() async {
    final old = DateTime.fromMillisecondsSinceEpoch(_timeMs);
    final picked = await showDatePicker(
      context: context,
      initialDate: old,
      firstDate: DateTime(2000),
      lastDate: DateTime(2100),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _timeMs = DateTime(
        picked.year,
        picked.month,
        picked.day,
        old.hour,
        old.minute,
      ).millisecondsSinceEpoch;
    });
  }

  void _submit() {
    final s = stringsOf(context);
    final cents = _parseYuan(_amount.text);
    if (cents == null || cents <= 0 || cents > widget.remainingCents) {
      setState(() => _error = s.refundExceeds);
      return;
    }
    if (_accountId <= 0) {
      setState(() => _error = s.msgSelectAccount);
      return;
    }
    final diffText = _difference.text.trim();
    final difference = diffText.isEmpty ? 0 : _parseYuan(diffText);
    if (difference == null) {
      setState(() => _error = s.refundDifferenceInvalid);
      return;
    }
    Navigator.of(context).pop(
      RefundSaveInput(
        editId: widget.existing?.id ?? 0,
        parentId: widget.parentId,
        accountId: _accountId,
        amountCents: cents,
        differenceCents: difference,
        timeMs: _timeMs,
        remark: _remark.text.trim(),
        nowMs: DateTime.now().millisecondsSinceEpoch,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final currency = CurrencyScope.maybeCurrencyOf(context);
    final decimals = currency?.decimals ?? 2;
    final scheme = Theme.of(context).colorScheme;
    return AlertDialog(
      title: Text(widget.existing == null ? s.addRefund : s.refundTitle),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            TextField(
              controller: _amount,
              autofocus: true,
              keyboardType: TextInputType.numberWithOptions(
                decimal: decimals == 2,
              ),
              decoration: InputDecoration(
                labelText: s.refundAmount,
                suffixText: currency?.unit ?? '',
                helperText:
                    '${s.refundable} ${moneyTextOf(widget.remainingCents, currency: currency)}',
              ),
            ),
            const SizedBox(height: Tokens.s8),
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(
                '${DateTime.fromMillisecondsSinceEpoch(_timeMs).year}-'
                '${DateTime.fromMillisecondsSinceEpoch(_timeMs).month.toString().padLeft(2, '0')}-'
                '${DateTime.fromMillisecondsSinceEpoch(_timeMs).day.toString().padLeft(2, '0')}',
              ),
              trailing: const Icon(Icons.event_outlined),
              onTap: _pickDate,
            ),
            DropdownButtonFormField<int>(
              initialValue: widget.accounts.any((a) => a.id == _accountId)
                  ? _accountId
                  : null,
              decoration: InputDecoration(labelText: s.refundAccount),
              items: <DropdownMenuItem<int>>[
                for (final a in widget.accounts)
                  DropdownMenuItem<int>(value: a.id, child: Text(a.name)),
              ],
              onChanged: (int? v) => setState(() => _accountId = v ?? 0),
            ),
            TextField(
              controller: _remark,
              decoration: InputDecoration(labelText: s.remarkEllipsis),
            ),
            const SizedBox(height: Tokens.s8),
            TextField(
              controller: _difference,
              keyboardType: TextInputType.numberWithOptions(
                decimal: decimals == 2,
              ),
              decoration: InputDecoration(
                labelText: s.refundDifference,
                suffixText: currency?.unit ?? '',
                helperText: s.refundDifferenceHint,
              ),
            ),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(top: Tokens.s8),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    _error!,
                    style: TextStyle(
                      fontSize: Tokens.fontCaption,
                      color: scheme.error,
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(s.cancel),
        ),
        TextButton(onPressed: _submit, child: Text(s.save)),
      ],
    );
  }
}
