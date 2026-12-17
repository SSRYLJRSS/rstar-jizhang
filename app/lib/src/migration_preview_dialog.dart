// v12 迁移清理公告与确认（ADR-0081）。
//
// 根闸门与三路恢复共用的阻塞对话框：按结构化 DTO 逐条渲染删除、清理与组合
// 拆单清单；文案全部来自 l10n，不展示 Rust 诊断原文。
library;

import 'package:material_ui/material_ui.dart';

import 'design/components/money_text.dart' show moneyTextOf;
import 'format.dart';
import 'l10n.dart';
import 'rust/api.dart';

/// v12 迁移预览阻塞对话框。
class MigrationPreviewDialog extends StatefulWidget {
  /// 创建。
  const MigrationPreviewDialog({
    super.key,
    required this.preview,
    required this.onConfirm,
    this.onCancel,
    this.confirmLabel,
    this.cancelLabel,
  });

  /// 预览数据。
  final MigrationPreviewDto preview;

  /// 确认回调（失败抛出异常，由对话框展示本地化错误并允许重试）。
  final Future<void> Function() onConfirm;

  /// 取消/暂不升级回调；为空时不显示取消按钮。
  final Future<void> Function()? onCancel;

  /// 确认按钮文案覆盖。
  final String? confirmLabel;

  /// 取消按钮文案覆盖。
  final String? cancelLabel;

  @override
  State<MigrationPreviewDialog> createState() => _MigrationPreviewDialogState();
}

class _MigrationPreviewDialogState extends State<MigrationPreviewDialog> {
  bool _busy = false;
  String? _error;

  Future<void> _confirm() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.onConfirm();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = migrationErrorText(e, stringsOf(context));
      });
    }
  }

  Future<void> _cancel() async {
    if (_busy) return;
    final cancel = widget.onCancel;
    if (cancel != null) await cancel();
  }

  String _cleanupLine(RstarStrings s, MigrationCleanupItemDto item) {
    final label = s.migrationCleanupKindText(item.kind);
    final count = item.count.toInt();
    final amount = item.amountCents;
    final names = item.names.where((n) => n.trim().isNotEmpty).toList();
    final joined = names.join('、');
    final buffer = StringBuffer(
      '$label · ${s.migrationV12CleanupCount(count, joined)}',
    );
    if (amount != null) buffer.write(' · ${moneyTextOf(amount.toInt())}');
    return buffer.toString();
  }

  String _deletedLine(RstarStrings s, DeletedDetailDto d) {
    final category = d.categoryName.isEmpty
        ? d.groupName
        : (d.groupName.isEmpty
              ? d.categoryName
              : '${d.groupName}/${d.categoryName}');
    final amount = d.currencyName.isEmpty
        ? moneyTextOf(d.amountCents.toInt())
        : '${moneyTextOf(d.amountCents.toInt())} ${d.currencyName}';
    final account = d.targetAccountName.isEmpty
        ? d.accountName
        : '${d.accountName} → ${d.targetAccountName}';
    final parts = <String>[
      localMmddHhmm(d.timeMs.toInt()),
      detailTypeName(d.detailType.toInt(), s),
      amount,
      if (account.trim().isNotEmpty) account,
      if (category.trim().isNotEmpty) category,
      if (d.bookName.trim().isNotEmpty) d.bookName,
    ];
    final buffer = StringBuffer(parts.join(' · '));
    if (d.shareSummary.trim().isNotEmpty) {
      buffer.write(' · ${s.migrationV12ShareSummaryMembers}：${d.shareSummary}');
    }
    if (d.remark.trim().isNotEmpty) {
      final remark = d.remark.trim();
      buffer.write(
        ' · ${remark.length > 40 ? '${remark.substring(0, 40)}…' : remark}',
      );
    }
    buffer.write(' · ${s.migrationDeletedReasonText(d.reasonCode)}');
    return buffer.toString();
  }

  String _comboSplitLine(RstarStrings s, ComboSplitDetailDto c) {
    final category = c.categoryName.isEmpty
        ? c.groupName
        : (c.groupName.isEmpty
              ? c.categoryName
              : '${c.groupName}/${c.categoryName}');
    final account = c.targetAccountName.isEmpty
        ? c.accountName
        : '${c.accountName} → ${c.targetAccountName}';
    final parts = <String>[
      localMmddHhmm(c.timeMs.toInt()),
      detailTypeName(c.detailType.toInt(), s),
      moneyTextOf(c.amountCents.toInt()),
      if (account.trim().isNotEmpty) account,
      if (category.trim().isNotEmpty) category,
      if (c.bookName.trim().isNotEmpty) c.bookName,
      if (c.comboName.trim().isNotEmpty) c.comboName,
      if (c.counterpartyMemberName.trim().isNotEmpty)
        c.counterpartyMemberDeleted
            ? s.memberDeletedLabel(c.counterpartyMemberName)
            : c.counterpartyMemberName,
      if (c.remark.trim().isNotEmpty) c.remark.trim(),
    ];
    return parts.join(' · ');
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final p = widget.preview;
    final items = p.cleanupItems;
    final deleted = p.deletedDetails;
    final combos = p.comboSplitDetails;
    return PopScope(
      canPop: false,
      child: Dialog(
        key: const Key('migration-preview-dialog'),
        insetPadding: const EdgeInsets.all(16),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 520, maxHeight: 640),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Text(s.migrationV12Title, style: theme.textTheme.titleLarge),
                const SizedBox(height: 8),
                Text(s.migrationV12Intro, style: theme.textTheme.bodySmall),
                const SizedBox(height: 8),
                Flexible(
                  child: SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        if (deleted.isNotEmpty) ...<Widget>[
                          Text(
                            s.migrationV12DeletedTitle,
                            style: theme.textTheme.titleSmall,
                          ),
                          const SizedBox(height: 4),
                          Text(
                            s.migrationV12DeletedHint,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ),
                          for (final d in deleted)
                            Padding(
                              padding: const EdgeInsets.only(top: 4),
                              child: Text(
                                _deletedLine(s, d),
                                style: theme.textTheme.bodySmall,
                              ),
                            ),
                          const SizedBox(height: 12),
                        ],
                        if (items
                            .where(
                              (i) => i.kind != 'combo_groups_split_cleared',
                            )
                            .isNotEmpty) ...<Widget>[
                          Text(
                            s.migrationDialogCleanupTitle,
                            style: theme.textTheme.titleSmall,
                          ),
                          for (final item in items.where(
                            (i) => i.kind != 'combo_groups_split_cleared',
                          ))
                            Padding(
                              padding: const EdgeInsets.only(top: 4),
                              child: Text(
                                _cleanupLine(s, item),
                                style: theme.textTheme.bodySmall,
                              ),
                            ),
                          const SizedBox(height: 12),
                        ],
                        if (combos.isNotEmpty) ...<Widget>[
                          Text(
                            s.migrationV12CleanupComboSplit,
                            style: theme.textTheme.titleSmall,
                          ),
                          for (final c in combos)
                            Padding(
                              padding: const EdgeInsets.only(top: 4),
                              child: Text(
                                _comboSplitLine(s, c),
                                style: theme.textTheme.bodySmall,
                              ),
                            ),
                          const SizedBox(height: 12),
                        ],
                      ],
                    ),
                  ),
                ),
                if (_error != null) ...<Widget>[
                  const SizedBox(height: 8),
                  Text(
                    _error!,
                    key: const Key('migration-preview-error'),
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.error,
                    ),
                  ),
                ],
                const SizedBox(height: 12),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: <Widget>[
                    if (widget.onCancel != null)
                      TextButton(
                        key: const Key('migration-preview-cancel'),
                        onPressed: _busy ? null : _cancel,
                        child: Text(widget.cancelLabel ?? s.migrationV12Exit),
                      ),
                    const SizedBox(width: 8),
                    FilledButton(
                      key: const Key('migration-preview-confirm'),
                      onPressed: _busy ? null : _confirm,
                      child: Text(widget.confirmLabel ?? s.migrationV12Confirm),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 在恢复流程中展示同一迁移预览对话框；确认成功返回 true。
Future<bool> showMigrationPreviewDialog(
  BuildContext context, {
  required MigrationPreviewDto preview,
  Future<void> Function()? onConfirm,
  Future<void> Function()? onCancel,
}) async {
  var confirmed = false;
  final ok = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (BuildContext ctx) => MigrationPreviewDialog(
      preview: preview,
      onConfirm: () async {
        if (onConfirm != null) await onConfirm();
        confirmed = true;
        if (ctx.mounted) Navigator.of(ctx).pop(true);
      },
      onCancel: () async {
        if (onCancel != null) await onCancel();
        if (ctx.mounted) Navigator.of(ctx).pop(false);
      },
    ),
  );
  return ok == true && confirmed;
}
