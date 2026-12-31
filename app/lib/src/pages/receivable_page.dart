// 应收应付页（F2-02）：应收 / 应付双页签 + 日期分组 + 待确认合计 + 全额/部分确认。
//
// 数据口径（ADR-0039 D3 / F2-02）：
// - 待确认 = `details.is_pre = 1 AND paid = 0`，未确认前不进余额、不进普通收支；
// - 确认由 bridge `confirm_pre_detail` 在同一事务内改状态（部分确认另插一条已确认
//   明细并保留剩余预记），Dart 只渲染与传金额；
// - 删除走 `soft_delete_details`（单事务），未确认行对余额无影响。

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show Int64List;
import 'package:material_ui/material_ui.dart';

import '../db.dart';
import '../amount.dart' show tryParseAmountText;
import '../currency.dart';
import '../design/components/app_card.dart';
import '../design/components/category_avatar.dart';
import '../design/components/empty_state.dart';
import '../design/components/money_text.dart';
import '../design/components/pill_tabs.dart';
import '../design/components/trailing_amount_column.dart';
import '../design/tokens.dart';
import '../format.dart';
import '../l10n.dart';
import '../rust/api.dart';
import '../record/model/record_kind.dart';
import 'create/category_icon.dart';
import 'create_page.dart' show CreatePage;
import '../design/components/responsive_body.dart';

/// 应收/应付读取（null = bridge `list_pre_details`）。
typedef PreLoader = Future<List<DetailDto>> Function(
  int bookId,
  int detailType,
);

/// 确认（null = bridge `confirm_pre_detail`）。
typedef PreConfirmer = Future<int> Function(int id, int amountCents);

/// 删除（null = bridge `soft_delete_details`）。
typedef PreDeleter = Future<void> Function(int id);

/// 批量确认（null = bridge `confirm_pre_details`）。
typedef PreBatchConfirmer = Future<void> Function(List<int> ids);

/// 应收应付页。
class ReceivablePage extends StatefulWidget {
  /// 创建应收应付页。
  const ReceivablePage({
    super.key,
    this.loader,
    this.confirmer,
    this.deleter,
    this.batchConfirmer,
    this.initialBookId,
  });

  /// 待确认列表读取。
  final PreLoader? loader;

  /// 确认收付。
  final PreConfirmer? confirmer;

  /// 删除待确认项。
  final PreDeleter? deleter;

  /// 批量确认（全额）。
  final PreBatchConfirmer? batchConfirmer;

  /// 预置账本 id（测试用；null = `ensureDb()`）。
  final int? initialBookId;

  @override
  State<ReceivablePage> createState() => _ReceivablePageState();
}

class _ReceivablePageState extends State<ReceivablePage> {
  /// 0 = 应收（收入）、1 = 应付（支出）。
  int _tab = 0;
  int _bookId = 0;
  List<DetailDto> _rows = const <DetailDto>[];
  bool _loading = true;
  String? _error;
  final Set<int> _selected = <int>{};

  int get _detailType => _tab == 0 ? 1 : 0;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload() async {
    try {
      var bookId = widget.initialBookId ?? _bookId;
      if (bookId <= 0) {
        final info = await ensureDb();
        bookId = info.bookId;
      }
      final loader = widget.loader;
      final rows = loader != null
          ? await loader(bookId, _detailType)
          : await listPreDetails(bookId: bookId, detailType: _detailType);
      if (!mounted) return;
      setState(() {
        _bookId = bookId;
        _rows = rows;
        _selected.clear();
        _loading = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      final s = stringsOf(context);
      setState(() {
        _loading = false;
        _error = userError(e, s, fallback: s.loadFailed);
      });
    }
  }

  void _switchTab(int index) {
    if (index == _tab) return;
    setState(() {
      _tab = index;
      _rows = const <DetailDto>[];
      _selected.clear();
      _loading = true;
    });
    _reload();
  }

  Future<void> _create() async {
    final kind = _tab == 0 ? EntryKind.income : EntryKind.expense;
    await Navigator.of(context).push(
      MaterialPageRoute<bool>(
        builder: (_) => CreatePage(initialKind: kind, initialPaid: false),
      ),
    );
    if (mounted) await _reload();
  }

  Future<void> _confirm(DetailDto row) async {
    final s = stringsOf(context);
    final amount = await showDialog<int>(
      context: context,
      builder: (_) => _ConfirmAmountDialog(amountCents: row.amountCents),
    );
    if (amount == null || !mounted) return;
    try {
      final confirmer = widget.confirmer;
      if (confirmer != null) {
        await confirmer(row.id, amount);
      } else {
        await confirmPreDetail(
          id: row.id,
          amountCents: amount,
          nowMs: DateTime.now().millisecondsSinceEpoch,
        );
      }
      if (mounted) await _reload();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(
              content: Text(userError(e, s, fallback: s.msgPreConfirmFailed)),
            ),
          );
      }
    }
  }

  Future<void> _delete(DetailDto row) async {
    final s = stringsOf(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(s.confirmDelete),
        content: Text(s.deleteRecycleHint),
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
    if (ok != true || !mounted) return;
    try {
      final deleter = widget.deleter;
      if (deleter != null) {
        await deleter(row.id);
      } else {
        await softDeleteDetails(ids: Int64List.fromList(<int>[row.id]));
      }
      if (mounted) await _reload();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(
              content: Text(userError(e, s, fallback: s.msgDeleteFailed)),
            ),
          );
      }
    }
  }

  void _toggleSelect(DetailDto row) {
    final id = row.id.toInt();
    setState(() {
      if (!_selected.remove(id)) _selected.add(id);
    });
  }

  void _selectAll() {
    setState(() {
      final all = _rows.map((r) => r.id.toInt()).toSet();
      if (_selected.length == all.length) {
        _selected.clear();
      } else {
        _selected
          ..clear()
          ..addAll(all);
      }
    });
  }

  Future<void> _batchConfirm() async {
    if (_selected.isEmpty) return;
    final s = stringsOf(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(s.batchConfirm),
        content: Text(
          '${s.selectedCount(_selected.length)}\n${s.msgPreBatchConfirmHint}',
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(s.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(s.preConfirmOk),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    try {
      final ids = _selected.toList()..sort();
      final batch = widget.batchConfirmer;
      if (batch != null) {
        await batch(ids);
      } else {
        await confirmPreDetails(
          ids: Int64List.fromList(ids),
          nowMs: DateTime.now().millisecondsSinceEpoch,
        );
      }
      if (mounted) await _reload();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(
              content: Text(userError(e, s, fallback: s.msgPreConfirmFailed)),
            ),
          );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    var total = 0;
    for (final r in _rows) {
      total += r.amountCents;
    }
    return Scaffold(
      appBar: AppBar(title: Text(s.drawerReceivable)),
      floatingActionButton: FloatingActionButton(
        onPressed: _create,
        tooltip: s.fabAdd,
        child: const Icon(Icons.add),
      ),
      body: ResponsiveBody(
        child: RefreshIndicator(
          onRefresh: _reload,
          child: ListView(
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.fromLTRB(
              Tokens.s16,
              Tokens.s8,
              Tokens.s16,
              Tokens.s32,
            ),
            children: <Widget>[
              PillTabs(
                items: <String>[s.preReceiveTab, s.prePayTab],
                selectedIndex: _tab,
                onChanged: _switchTab,
              ),
              const SizedBox(height: Tokens.s12),
              AppCard(
                child: LayoutBuilder(
                  builder: (BuildContext context, BoxConstraints constraints) {
                    final maxAmountWidth = constraints.maxWidth * 0.45;
                    return Row(
                      children: <Widget>[
                        Expanded(
                          child: Text(
                            s.prePendingTotal,
                            style: TextStyle(
                              fontSize: Tokens.fontLabel,
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                        const SizedBox(width: Tokens.s8),
                        ConstrainedBox(
                          constraints: BoxConstraints(maxWidth: maxAmountWidth),
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            alignment: Alignment.centerRight,
                            child: MoneyText(
                              total,
                              kind: _tab == 0
                                  ? MoneyKind.income
                                  : MoneyKind.expense,
                              size: MoneySize.title,
                            ),
                          ),
                        ),
                      ],
                    );
                  },
                ),
              ),
              const SizedBox(height: Tokens.s8),
              if (!_loading && _error == null && _rows.isNotEmpty) _bulkBar(s),
              const SizedBox(height: Tokens.s12),
              if (_loading)
                const Padding(
                  padding: EdgeInsets.all(Tokens.s32),
                  child: Center(child: CircularProgressIndicator()),
                )
              else if (_error != null)
                Padding(
                  padding: const EdgeInsets.all(Tokens.s24),
                  child: Column(
                    children: <Widget>[
                      Text(
                        '${s.loadFailed}: $_error',
                        textAlign: TextAlign.center,
                      ),
                      const SizedBox(height: Tokens.s12),
                      FilledButton(onPressed: _reload, child: Text(s.retry)),
                    ],
                  ),
                )
              else if (_rows.isEmpty)
                EmptyState(
                  message: _tab == 0 ? s.preEmptyReceive : s.preEmptyPay,
                  compact: true,
                )
              else
                for (final group in _groupByDay(_rows))
                  _dayGroup(group.$1, group.$2, s),
            ],
          ),
        ),
      ),
    );
  }

  /// 批量确认操作栏：单行左全选（含已选数）、右批量确认；仅大字号或极窄时折行。
  Widget _bulkBar(RstarStrings s) {
    final scheme = Theme.of(context).colorScheme;
    final allSelected = _selected.length == _rows.length;
    final selectAll = TextButton.icon(
      style: TextButton.styleFrom(
        padding: const EdgeInsets.symmetric(horizontal: Tokens.s8),
        minimumSize: const Size(0, Tokens.touchTarget),
      ),
      onPressed: _selectAll,
      icon: Icon(
        allSelected ? Icons.check_box : Icons.check_box_outline_blank,
        size: Tokens.iconMd,
      ),
      label: Text(s.selectAll),
    );
    final status = _selected.isEmpty
        ? null
        : Text(
            s.selectedCountOf(_selected.length, _rows.length),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: Tokens.fontLabel,
              color: scheme.onSurfaceVariant,
            ),
          );
    final batch = FilledButton.tonal(
      style: FilledButton.styleFrom(
        shape: const StadiumBorder(),
        padding: const EdgeInsets.symmetric(horizontal: Tokens.s16),
      ),
      onPressed: _selected.isEmpty ? null : _batchConfirm,
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Text(s.batchConfirm, maxLines: 1),
      ),
    );
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final scaler = MediaQuery.textScalerOf(context);
        final stacked =
            scaler.scale(Tokens.fontLabel) >= Tokens.fontLabel * 1.5 ||
            constraints.maxWidth < 260;
        if (stacked) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Wrap(
                spacing: Tokens.s8,
                runSpacing: Tokens.s4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: <Widget>[selectAll, ?status],
              ),
              const SizedBox(height: Tokens.s4),
              Align(alignment: Alignment.centerRight, child: batch),
            ],
          );
        }
        return Row(
          children: <Widget>[
            Expanded(
              child: Row(
                children: <Widget>[
                  selectAll,
                  if (status != null) ...<Widget>[
                    const SizedBox(width: Tokens.s4),
                    Flexible(child: status),
                  ],
                ],
              ),
            ),
            const SizedBox(width: Tokens.s8),
            batch,
          ],
        );
      },
    );
  }

  /// 按本地日分组（输入已按时间倒序）。
  List<(String, List<DetailDto>)> _groupByDay(List<DetailDto> rows) {
    final out = <(String, List<DetailDto>)>[];
    String? current;
    for (final r in rows) {
      final t = DateTime.fromMillisecondsSinceEpoch(r.timeMs);
      final key = dayHeaderText(t.month, t.day);
      if (key != current) {
        out.add((key, <DetailDto>[]));
        current = key;
      }
      out.last.$2.add(r);
    }
    return out;
  }

  Widget _dayGroup(String day, List<DetailDto> rows, RstarStrings s) {
    final scheme = Theme.of(context).colorScheme;
    final currency = CurrencyScope.maybeCurrencyOf(context) ?? CurrencyInfo.cny;
    final kind = _tab == 0 ? MoneyKind.income : MoneyKind.expense;
    var sum = 0;
    for (final r in rows) {
      sum += r.amountCents;
    }
    return Padding(
      padding: const EdgeInsets.only(bottom: Tokens.s12),
      child: AmountColumnLayout(
        horizontalPadding: Tokens.s16 * 2,
        leadingFixed: Tokens.avatarMd + Tokens.s12,
        trailingSlotWidth: Tokens.touchTarget,
        amountStrings: <String>[
          moneyNumberTextOf(sum, currency: currency),
          for (final r in rows)
            moneyNumberTextOf(r.amountCents, currency: currency, kind: kind),
        ],
        currency: currency,
        amountStyle: amountColumnBodyStyle(context),
        builder: (BuildContext context, double amountColumnWidth, double _) {
          return AppCard(
            padding: EdgeInsets.zero,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: Tokens.s16,
                    vertical: Tokens.s8,
                  ),
                  child: Row(
                    children: <Widget>[
                      Icon(
                        Icons.calendar_today_outlined,
                        size: Tokens.iconSm,
                        color: scheme.primary,
                      ),
                      const SizedBox(width: Tokens.s8),
                      Expanded(
                        child: Text(
                          day,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: Tokens.fontLabel,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                      if (amountColumnWidth > 0) ...<Widget>[
                        const SizedBox(width: Tokens.s8),
                        TrailingAmountColumn(
                          width: amountColumnWidth,
                          child: MoneyText(
                            sum,
                            kind: MoneyKind.neutral,
                            size: MoneySize.label,
                            color: scheme.onSurfaceVariant,
                            textAlign: TextAlign.right,
                          ),
                        ),
                      ],
                      const SizedBox(width: Tokens.touchTarget),
                    ],
                  ),
                ),
                Divider(
                  height: Tokens.dividerThickness,
                  thickness: Tokens.dividerThickness,
                  color: Tokens.hairlineOf(context),
                ),
                for (var i = 0; i < rows.length; i++) ...<Widget>[
                  if (i > 0)
                    Divider(
                      height: Tokens.dividerThickness,
                      thickness: Tokens.dividerThickness,
                      indent: Tokens.s16,
                      endIndent: Tokens.s16,
                      color: Tokens.hairlineOf(context),
                    ),
                  _row(rows[i], s, amountColumnWidth: amountColumnWidth),
                ],
              ],
            ),
          );
        },
      ),
    );
  }

  Widget _row(
    DetailDto row,
    RstarStrings s, {
    required double amountColumnWidth,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final selected = _selected.contains(row.id.toInt());
    return InkWell(
      onTap: () => _selected.isEmpty ? _confirm(row) : _toggleSelect(row),
      onLongPress: () => _toggleSelect(row),
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: Tokens.s16,
          vertical: Tokens.s12,
        ),
        child: Row(
          children: <Widget>[
            if (selected)
              Padding(
                padding: const EdgeInsets.only(right: Tokens.s8),
                child: Icon(
                  Icons.check_circle,
                  color: scheme.primary,
                  size: Tokens.iconMd,
                ),
              ),
            CategoryAvatar(
              icon: categoryIconFor(row.categoryName),
              color: Tokens.categoryColor(
                row.categoryId != 0 ? row.categoryId : row.groupId,
              ),
              size: Tokens.avatarMd,
            ),
            const SizedBox(width: Tokens.s12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    row.categoryName.isEmpty
                        ? s.uncategorized
                        : row.categoryName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: Tokens.fontBody,
                      color: scheme.onSurface,
                    ),
                  ),
                  const SizedBox(height: Tokens.s4),
                  Text(
                    '${localHhmm(row.timeMs)} · ${row.accountName}'
                    '${row.remark.isEmpty ? '' : ' · ${row.remark}'}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: Tokens.fontLabel,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: kAmountColumnGap),
            if (amountColumnWidth > 0)
              TrailingAmountColumn(
                width: amountColumnWidth,
                child: MoneyText(
                  row.amountCents,
                  kind: _tab == 0 ? MoneyKind.income : MoneyKind.expense,
                  size: MoneySize.body,
                  textAlign: TextAlign.right,
                ),
              ),
            SizedBox(
              width: Tokens.touchTarget,
              height: Tokens.touchTarget,
              child: IconButton(
                tooltip: s.delete,
                padding: EdgeInsets.zero,
                onPressed: () => _delete(row),
                icon: const Icon(Icons.delete_outline),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 确认金额弹窗：自持 controller，退场动画期间不提前释放。
class _ConfirmAmountDialog extends StatefulWidget {
  const _ConfirmAmountDialog({required this.amountCents});

  final int amountCents;

  @override
  State<_ConfirmAmountDialog> createState() => _ConfirmAmountDialogState();
}

class _ConfirmAmountDialogState extends State<_ConfirmAmountDialog> {
  final TextEditingController _controller = TextEditingController();
  String? _error;
  bool _prefilled = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_prefilled) return;
    _prefilled = true;
    _controller.text = moneyInputTextOf(
      widget.amountCents,
      currency: CurrencyScope.maybeCurrencyOf(context),
    );
  }

  @override
  void dispose() {
    _controller.dispose();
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

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final currency = CurrencyScope.maybeCurrencyOf(context);
    final decimals = currency?.decimals ?? 2;
    return AlertDialog(
      title: Text(s.preConfirmTitle),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Text(
            s.preConfirmAmountWithTotal(
              s.preConfirmAmount,
              '${s.totalLabel} ${moneyTextOf(widget.amountCents, currency: currency)}',
            ),
            style: TextStyle(fontSize: Tokens.fontLabel),
          ),
          const SizedBox(height: Tokens.s8),
          TextField(
            controller: _controller,
            autofocus: true,
            keyboardType: TextInputType.numberWithOptions(
              decimal: decimals == 2,
            ),
            decoration: InputDecoration(
              hintText: decimals == 0 ? '0' : '0.00',
              errorText: _error,
            ),
          ),
        ],
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(s.cancel),
        ),
        FilledButton(
          onPressed: () {
            final cents = _parseYuan(_controller.text);
            if (cents == null || cents <= 0 || cents > widget.amountCents) {
              setState(() => _error = s.msgPreAmountInvalid);
              return;
            }
            Navigator.of(context).pop(cents);
          },
          child: Text(s.preConfirmOk),
        ),
      ],
    );
  }
}
