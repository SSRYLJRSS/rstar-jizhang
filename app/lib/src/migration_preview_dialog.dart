// v12 迁移清理公告与确认（ADR-0081）。
//
// 根闸门与三路恢复共用的阻塞对话框：按结构化 DTO 逐条渲染删除、清理与组合
// 拆单清单；文案全部来自 l10n，不展示 Rust 诊断原文。
library;

import 'dart:async' show unawaited;

import 'package:material_ui/material_ui.dart';

import 'currency.dart';
import 'design/components/money_text.dart' show moneyTextOf;
import 'format.dart';
import 'l10n.dart';
import 'platform/channel.dart';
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
    this.currency,
  });

  /// 预览数据。
  final MigrationPreviewDto preview;

  /// 显式显示币种（只取 `decimals`）；为 null 时读当前 [CurrencyScope]，再无则两位。
  final CurrencyInfo? currency;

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
      unawaited(
        PlatformChannel.writeDiagLog(
          'migration_confirm stage=dialog err=${diagErrorSummary(e)}',
        ),
      );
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

  String _cleanupLine(
    RstarStrings s,
    MigrationCleanupItemDto item,
    CurrencyInfo? currency,
  ) {
    final label = s.migrationCleanupKindText(item.kind);
    final count = item.count.toInt();
    final amount = item.amountCents;
    final names = item.names.where((n) => n.trim().isNotEmpty).toList();
    final joined = names.join('、');
    final buffer = StringBuffer(
      '$label · ${s.migrationV12CleanupCount(item.kind, count, joined)}',
    );
    if (amount != null) {
      buffer.write(' · ${moneyTextOf(amount.toInt(), currency: currency)}');
    }
    return buffer.toString();
  }

  String _deletedLine(
    RstarStrings s,
    DeletedDetailDto d,
    CurrencyInfo? currency,
  ) {
    final category = d.categoryName.isEmpty
        ? d.groupName
        : (d.groupName.isEmpty
              ? d.categoryName
              : '${d.groupName}/${d.categoryName}');
    final amountText = moneyTextOf(d.amountCents.toInt(), currency: currency);
    final amount = d.currencyName.isEmpty
        ? amountText
        : '$amountText ${d.currencyName}';
    final account = d.targetAccountName.isEmpty
        ? d.accountName
        : '${d.accountName} → ${d.targetAccountName}';
    final parts = <String>[
      localMmddHhmm(d.timeMs.toInt()),
      detailTypeName(d.detailType.toInt(), s, reasonCode: d.reasonCode),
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

  String _comboSplitLine(
    RstarStrings s,
    ComboSplitDetailDto c,
    CurrencyInfo? currency,
  ) {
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
      moneyTextOf(c.amountCents.toInt(), currency: currency),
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

  static const Set<String> _tagShopKinds = <String>{
    'tags_removed',
    'tag_groups_removed',
    'detail_tag_links_removed',
    'shops_removed',
    'shop_groups_removed',
    'detail_shop_fields_cleared',
  };

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final currency = widget.currency ?? CurrencyScope.maybeCurrencyOf(context);
    final p = widget.preview;
    final items = p.cleanupItems;
    final deleted = p.deletedDetails;
    final combos = p.comboSplitDetails;
    final comboItems = items
        .where((i) => i.kind == 'combo_groups_split_cleared')
        .toList();
    final tagShopItems = items
        .where((i) => _tagShopKinds.contains(i.kind))
        .toList();
    final budgetItems = items
        .where((i) => i.kind == 'budget_items_scope_cleaned')
        .toList();
    final otherItems = items
        .where(
          (i) =>
              i.kind != 'combo_groups_split_cleared' &&
              !_tagShopKinds.contains(i.kind) &&
              i.kind != 'budget_items_scope_cleaned' &&
              // 该项只是 deleted_details 的汇总，明细已在删除分区逐条列出。
              i.kind != 'non_borrow_split_records_deleted',
        )
        .toList();
    final hasCleanup =
        otherItems.isNotEmpty ||
        comboItems.isNotEmpty ||
        combos.isNotEmpty ||
        tagShopItems.isNotEmpty ||
        budgetItems.isNotEmpty;
    Widget sectionTitle(String text) => Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Text(text, style: theme.textTheme.titleSmall),
    );
    Widget bodyText(String text) => Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Text(
        text,
        style: theme.textTheme.bodySmall?.copyWith(
          color: theme.colorScheme.onSurfaceVariant,
        ),
      ),
    );
    Widget lineText(String text) => Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Text(text, style: theme.textTheme.bodySmall),
    );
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
                if (deleted.isEmpty) ...<Widget>[
                  Text(
                    s.migrationV12NoDeleteHeadline,
                    style: theme.textTheme.titleMedium?.copyWith(
                      color: theme.colorScheme.primary,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(s.migrationV12Intro, style: theme.textTheme.bodySmall),
                ] else
                  Text(
                    s.migrationV12IntroWithDelete(deleted.length),
                    style: theme.textTheme.bodySmall,
                  ),
                const SizedBox(height: 8),
                Flexible(
                  child: SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        if (deleted.isNotEmpty) ...<Widget>[
                          Text(
                            s.migrationV12DeletedTitle(deleted.length),
                            style: theme.textTheme.titleMedium?.copyWith(
                              color: theme.colorScheme.error,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            s.migrationV12DeletedHint,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ),
                          for (final d in deleted)
                            lineText(_deletedLine(s, d, currency)),
                          const SizedBox(height: 12),
                        ],
                        if (hasCleanup && deleted.isEmpty) ...<Widget>[
                          Text(
                            s.migrationV12CleanupNoDeleteTitle,
                            style: theme.textTheme.titleSmall,
                          ),
                          bodyText(s.migrationV12CleanupNoDeleteNote),
                          const SizedBox(height: 8),
                        ],
                        if (hasCleanup && deleted.isNotEmpty) ...<Widget>[
                          Text(
                            s.migrationV12CleanupKeepTitle,
                            style: theme.textTheme.titleSmall,
                          ),
                          bodyText(s.migrationV12CleanupKeepNote),
                          const SizedBox(height: 8),
                        ],
                        if (otherItems.isNotEmpty) ...<Widget>[
                          Text(
                            s.migrationDialogCleanupTitle,
                            style: theme.textTheme.titleSmall,
                          ),
                          for (final item in otherItems)
                            lineText(_cleanupLine(s, item, currency)),
                          const SizedBox(height: 12),
                        ],
                        if (comboItems.isNotEmpty ||
                            combos.isNotEmpty) ...<Widget>[
                          sectionTitle(s.migrationV12CleanupComboSplit),
                          for (final item in comboItems)
                            lineText(
                              s.migrationV12CleanupCount(
                                item.kind,
                                item.count.toInt(),
                                item.names
                                    .where((n) => n.trim().isNotEmpty)
                                    .join('、'),
                              ),
                            ),
                          for (final c in combos)
                            lineText(_comboSplitLine(s, c, currency)),
                          const SizedBox(height: 12),
                        ],
                        if (tagShopItems.isNotEmpty) ...<Widget>[
                          sectionTitle(s.migrationV12TagShopTitle),
                          bodyText(s.migrationV12TagShopBody),
                          for (final item in tagShopItems)
                            lineText(_cleanupLine(s, item, currency)),
                          const SizedBox(height: 12),
                        ],
                        if (budgetItems.isNotEmpty) ...<Widget>[
                          sectionTitle(s.migrationV12BudgetTitle),
                          bodyText(s.migrationV12BudgetBody),
                          for (final item in budgetItems)
                            lineText(_cleanupLine(s, item, currency)),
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
                Wrap(
                  alignment: WrapAlignment.end,
                  spacing: 8,
                  runSpacing: 8,
                  children: <Widget>[
                    if (widget.onCancel != null)
                      TextButton(
                        key: const Key('migration-preview-cancel'),
                        onPressed: _busy ? null : _cancel,
                        child: Text(widget.cancelLabel ?? s.migrationV12Exit),
                      ),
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
  CurrencyInfo? currency,
}) async {
  var confirmed = false;
  final ok = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (BuildContext ctx) => MigrationPreviewDialog(
      preview: preview,
      currency: currency,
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
