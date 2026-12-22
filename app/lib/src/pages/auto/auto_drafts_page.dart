// 自动记账草稿箱：主设置页只保留摘要入口，这里集中查看、确认、编辑和删除草稿。
library;

import 'package:material_ui/material_ui.dart';

import '../../design/components/app_card.dart';
import '../../design/components/empty_state.dart';
import '../../design/components/money_text.dart';
import '../../design/components/responsive_body.dart';
import '../../design/tokens.dart';
import '../../format.dart';
import '../../l10n.dart';
import '../../rust/api.dart';

/// 待确认自动记账草稿的独立查看与处理页。
class AutoDraftsPage extends StatefulWidget {
  /// 创建草稿箱页。
  const AutoDraftsPage({
    super.key,
    required this.drafts,
    required this.onConfirmDraft,
    required this.onDiscardDraft,
    this.onEditAndConfirmDraft,
  });

  /// 待确认草稿（新→旧）。
  final List<AutoDraftDto> drafts;

  /// 确认草稿；返回 true 表示该草稿已离开待确认列表。
  final Future<bool> Function(AutoDraftDto draft) onConfirmDraft;

  /// 删除草稿；返回 true 表示删除已落盘。
  final Future<bool> Function(AutoDraftDto draft) onDiscardDraft;

  /// 编辑并确认草稿；null = 不显示编辑入口。
  final Future<bool> Function(AutoDraftDto draft)? onEditAndConfirmDraft;

  @override
  State<AutoDraftsPage> createState() => _AutoDraftsPageState();
}

class _AutoDraftsPageState extends State<AutoDraftsPage> {
  late List<AutoDraftDto> _drafts = List<AutoDraftDto>.of(widget.drafts);
  bool _busy = false;

  Future<void> _run(
    Future<bool> Function(AutoDraftDto draft) action,
    AutoDraftDto draft,
  ) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final succeeded = await action(draft);
      if (!mounted || !succeeded) return;
      setState(() {
        _drafts = <AutoDraftDto>[
          for (final item in _drafts)
            if (item.id != draft.id) item,
        ];
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    return Scaffold(
      appBar: AppBar(title: Text(s.autoDraftBox)),
      body: ResponsiveBody(
        child: _drafts.isEmpty
            ? EmptyState(message: s.autoDraftEmpty)
            : ListView.separated(
                padding: const EdgeInsets.fromLTRB(
                  Tokens.s16,
                  Tokens.s12,
                  Tokens.s16,
                  Tokens.s32,
                ),
                itemCount: _drafts.length,
                separatorBuilder: (BuildContext context, int index) =>
                    const SizedBox(height: Tokens.s12),
                itemBuilder: (BuildContext context, int index) {
                  final draft = _drafts[index];
                  return _DraftCard(
                    draft: draft,
                    busy: _busy,
                    onConfirm: () => _run(widget.onConfirmDraft, draft),
                    onDiscard: () => _run(widget.onDiscardDraft, draft),
                    onEdit: widget.onEditAndConfirmDraft == null
                        ? null
                        : () => _run(widget.onEditAndConfirmDraft!, draft),
                  );
                },
              ),
      ),
    );
  }
}

class _DraftCard extends StatelessWidget {
  const _DraftCard({
    required this.draft,
    required this.busy,
    required this.onConfirm,
    required this.onDiscard,
    required this.onEdit,
  });

  final AutoDraftDto draft;
  final bool busy;
  final VoidCallback onConfirm;
  final VoidCallback onDiscard;
  final VoidCallback? onEdit;

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final kind = draft.kind.toInt();
    final (IconData icon, Color color, MoneyKind moneyKind) = switch (kind) {
      1 => (Icons.south_west, Tokens.incomeOf(context), MoneyKind.income),
      2 => (Icons.swap_horiz, scheme.onSurface, MoneyKind.neutral),
      _ => (Icons.north_east, Tokens.expenseOf(context), MoneyKind.expense),
    };
    final account = draft.accountName.isEmpty
        ? s.autoAccountNone
        : (draft.targetName.isEmpty
              ? draft.accountName
              : '${draft.accountName} → ${draft.targetName}');
    final title = draft.categoryName.isEmpty
        ? s.uncategorized
        : draft.categoryName;
    return AppCard(
      padding: const EdgeInsets.all(Tokens.s16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Icon(icon, size: Tokens.iconLg, color: color),
              const SizedBox(width: Tokens.s12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleMedium,
                    ),
                    const SizedBox(height: Tokens.s4),
                    Text(
                      '${localMmddHhmm(draft.timeMs.toInt())} · $account',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                    if (draft.note.isNotEmpty) ...<Widget>[
                      const SizedBox(height: Tokens.s4),
                      Text(
                        draft.note,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: Tokens.s8),
              ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: kTrailingAmountMaxWidth(context),
                ),
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerRight,
                  child: MoneyText(
                    draft.amountCents.toInt(),
                    kind: moneyKind,
                    signed: kind != 2,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: Tokens.s8),
          Divider(
            height: Tokens.borderWidth,
            thickness: Tokens.borderWidth,
            color: Tokens.hairlineOf(context),
          ),
          const SizedBox(height: Tokens.s4),
          Wrap(
            alignment: WrapAlignment.end,
            spacing: Tokens.s4,
            runSpacing: Tokens.s4,
            children: <Widget>[
              if (onEdit != null)
                TextButton(
                  key: ValueKey<String>('auto_draft_edit_${draft.id}'),
                  onPressed: busy ? null : onEdit,
                  child: Text(s.autoDraftEditAndConfirm),
                ),
              TextButton(
                key: ValueKey<String>('auto_draft_confirm_${draft.id}'),
                onPressed: busy ? null : onConfirm,
                child: Text(s.autoDraftConfirm),
              ),
              TextButton(
                key: ValueKey<String>('auto_draft_discard_${draft.id}'),
                onPressed: busy ? null : onDiscard,
                style: TextButton.styleFrom(foregroundColor: scheme.error),
                child: Text(s.autoDraftDiscard),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
