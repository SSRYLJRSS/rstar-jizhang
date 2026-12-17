// 关联分组管理页（F1-04）：列表 / 新建 / 改名 / 删除 / 组内明细 / 移出。
//
// 后端已提供 listDetailLinks/createDetailLink/renameDetailLink/deleteDetailLink/
// listLinkDetails/removeDetailsFromLink；本页只做展示与调用，不复制业务规则。
library;

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show Int64List;
import 'package:material_ui/material_ui.dart';

import '../db.dart';
import '../design/components/app_card.dart';
import '../design/components/empty_state.dart';
import '../design/components/money_text.dart';
import '../design/tokens.dart';
import '../format.dart';
import '../l10n.dart';
import '../rust/api.dart';

/// 关联页数据加载器（null = bridge；测试可注入）。
typedef LinksLoader = Future<List<DetailLinkDto>> Function();

/// 新建关联分组（null = bridge；测试可注入）。
typedef LinkCreateLoader = Future<void> Function(String name);

/// 关联分组管理页。
class LinksPage extends StatefulWidget {
  /// 创建关联页。
  const LinksPage({
    super.key,
    this.loadLinks,
    this.loadDetails,
    this.createLink,
  });

  /// 列表加载器。
  final LinksLoader? loadLinks;

  /// 组内明细加载器。
  final Future<List<DetailDto>> Function(int linkId)? loadDetails;

  /// 新建分组加载器。
  final LinkCreateLoader? createLink;

  @override
  State<LinksPage> createState() => _LinksPageState();
}

class _LinksPageState extends State<LinksPage> {
  List<DetailLinkDto>? _links;
  String? _error;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload() async {
    try {
      List<DetailLinkDto> links;
      if (widget.loadLinks != null) {
        links = await widget.loadLinks!();
      } else {
        final info = await ensureDb();
        links = await listDetailLinks(bookId: info.bookId);
      }
      if (!mounted) return;
      setState(() {
        _links = links;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      final s = stringsOf(context);
      setState(() => _error = userError(e, s, fallback: s.loadFailed));
    }
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  Future<String?> _askName(String title, String initial) {
    return showDialog<String>(
      context: context,
      builder: (_) => _LinkNameDialog(title: title, initial: initial),
    );
  }

  void _goToDetails() {
    Navigator.of(context).pushNamed('/list');
  }

  Future<void> _create() async {
    final s = stringsOf(context);
    final name = await _askName(s.newLink, '');
    if (name == null || name.isEmpty || !mounted) return;
    try {
      if (widget.createLink != null) {
        await widget.createLink!(name);
      } else {
        final info = await ensureDb();
        await createDetailLink(bookId: info.bookId, name: name);
      }
      await _reload();
      if (!mounted) return;
      final goDetails = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          key: const Key('linkCreatedDialog'),
          title: Text(s.linkCreatedTitle),
          content: Text(s.linkCreatedHint(name)),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: Text(s.close),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: Text(s.goToDetails),
            ),
          ],
        ),
      );
      if (goDetails == true && mounted) _goToDetails();
    } catch (e) {
      _toast(userError(e, s, fallback: s.msgSaveFailed));
    }
  }

  Future<void> _rename(DetailLinkDto link) async {
    final s = stringsOf(context);
    final name = await _askName(s.rename, link.name);
    if (name == null || name.isEmpty) return;
    try {
      await renameDetailLink(id: link.id, name: name);
      await _reload();
    } catch (e) {
      _toast(userError(e, s, fallback: s.msgSaveFailed));
    }
  }

  Future<void> _delete(DetailLinkDto link) async {
    final s = stringsOf(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(s.delete),
        content: Text(s.linkDeleteHint),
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
      await deleteDetailLink(id: link.id);
      await _reload();
    } catch (e) {
      _toast(userError(e, s, fallback: s.msgDeleteFailed));
    }
  }

  Future<void> _openDetails(DetailLinkDto link) async {
    final s = stringsOf(context);
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Tokens.transparent,
      barrierColor: Tokens.scrim,
      builder: (_) => _LinkDetailsSheet(
        link: link,
        loadDetails: widget.loadDetails,
        onChanged: _reload,
        empty: s.noDetails,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: Text(s.linkTitle)),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: widget.createLink == null && widget.loadLinks != null
            ? null
            : _create,
        icon: const Icon(Icons.add),
        label: Text(s.newLink),
      ),
      body: _error != null
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(Tokens.s24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Text('${s.loadFailed}: $_error'),
                    const SizedBox(height: Tokens.s12),
                    FilledButton(onPressed: _reload, child: Text(s.retry)),
                  ],
                ),
              ),
            )
          : _links == null
          ? const Center(child: CircularProgressIndicator())
          : _links!.isEmpty
          ? ListView(
              key: const Key('linksEmptyGuide'),
              padding: const EdgeInsets.fromLTRB(
                Tokens.s16,
                Tokens.s12,
                Tokens.s16,
                Tokens.s32,
              ),
              children: <Widget>[
                _LinksIntroBanner(text: s.linksIntro),
                EmptyState(
                  message: s.noLinks,
                  illustration: Icon(
                    Icons.link,
                    size: Tokens.iconEmpty,
                    color: theme.colorScheme.outline,
                  ),
                ),
                AppCard(
                  padding: const EdgeInsets.all(Tokens.s16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(s.linksStep1, style: theme.textTheme.bodyMedium),
                      const SizedBox(height: Tokens.s8),
                      Text(s.linksStep2, style: theme.textTheme.bodyMedium),
                      const SizedBox(height: Tokens.s8),
                      Text(s.linksStep3, style: theme.textTheme.bodyMedium),
                    ],
                  ),
                ),
                const SizedBox(height: Tokens.s16),
                Center(
                  child: FilledButton.icon(
                    key: const Key('linksGoDetails'),
                    onPressed: _goToDetails,
                    icon: const Icon(Icons.receipt_long_outlined),
                    label: Text(s.goToDetails),
                  ),
                ),
              ],
            )
          : ListView.builder(
              padding: const EdgeInsets.fromLTRB(
                Tokens.s16,
                Tokens.s12,
                Tokens.s16,
                Tokens.s32 * 2,
              ),
              itemCount: _links!.length + 1,
              itemBuilder: (_, index) {
                if (index == 0) {
                  return Padding(
                    padding: const EdgeInsets.only(bottom: Tokens.s12),
                    child: _LinksIntroBanner(text: s.linksIntro),
                  );
                }
                final link = _links![index - 1];
                return Padding(
                  padding: const EdgeInsets.only(bottom: Tokens.s12),
                  child: AppCard(
                    child: ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(Icons.link),
                      title: Text(link.name),
                      subtitle: Text('${link.detailCount}'),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          MoneyText(
                            link.expenseCents - link.incomeCents,
                            size: MoneySize.label,
                            kind: link.incomeCents > link.expenseCents
                                ? MoneyKind.income
                                : MoneyKind.expense,
                          ),
                          PopupMenuButton<String>(
                            tooltip: s.moreActions,
                            onSelected: (value) {
                              switch (value) {
                                case 'rename':
                                  _rename(link);
                                case 'delete':
                                  _delete(link);
                              }
                            },
                            itemBuilder: (_) => <PopupMenuEntry<String>>[
                              PopupMenuItem<String>(
                                value: 'rename',
                                child: Text(s.rename),
                              ),
                              PopupMenuItem<String>(
                                value: 'delete',
                                child: Text(s.delete),
                              ),
                            ],
                          ),
                        ],
                      ),
                      onTap: () => _openDetails(link),
                    ),
                  ),
                );
              },
            ),
    );
  }
}

/// 关联命名对话框（自管 controller 生命周期，避免关闭动画期间被提前释放）。
class _LinkNameDialog extends StatefulWidget {
  const _LinkNameDialog({required this.title, required this.initial});

  final String title;
  final String initial;

  @override
  State<_LinkNameDialog> createState() => _LinkNameDialogState();
}

class _LinkNameDialogState extends State<_LinkNameDialog> {
  late final TextEditingController _controller;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.initial);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    return AlertDialog(
      title: Text(widget.title),
      content: TextField(
        controller: _controller,
        autofocus: true,
        decoration: InputDecoration(hintText: s.nameHint),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(s.cancel),
        ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(_controller.text.trim()),
          child: Text(s.save),
        ),
      ],
    );
  }
}

/// 关联页顶部轻量说明条。
class _LinksIntroBanner extends StatelessWidget {
  const _LinksIntroBanner({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final color = theme.colorScheme.onSurfaceVariant;
    return AppCard(
      padding: const EdgeInsets.all(Tokens.s12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Icon(Icons.info_outline, size: Tokens.iconMd, color: color),
          const SizedBox(width: Tokens.s8),
          Expanded(
            child: Text(
              text,
              style: theme.textTheme.bodySmall?.copyWith(color: color),
            ),
          ),
        ],
      ),
    );
  }
}

class _LinkDetailsSheet extends StatefulWidget {
  const _LinkDetailsSheet({
    required this.link,
    required this.loadDetails,
    required this.onChanged,
    required this.empty,
  });

  final DetailLinkDto link;
  final Future<List<DetailDto>> Function(int linkId)? loadDetails;
  final Future<void> Function() onChanged;
  final String empty;

  @override
  State<_LinkDetailsSheet> createState() => _LinkDetailsSheetState();
}

class _LinkDetailsSheetState extends State<_LinkDetailsSheet> {
  List<DetailDto>? _rows;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload() async {
    try {
      final rows = widget.loadDetails != null
          ? await widget.loadDetails!(widget.link.id.toInt())
          : await listLinkDetails(linkId: widget.link.id);
      if (!mounted) return;
      setState(() => _rows = rows);
    } catch (_) {
      if (!mounted) return;
      setState(() => _rows = const <DetailDto>[]);
    }
  }

  Future<void> _remove(DetailDto d) async {
    try {
      await removeDetailsFromLink(detailIds: Int64List.fromList(<int>[d.id]));
      await _reload();
      await widget.onChanged();
    } catch (_) {}
  }

  void _goToDetails() {
    final navigator = Navigator.of(context);
    navigator.pop();
    navigator.pushNamed('/list');
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final rows = _rows;
    return Container(
      constraints: BoxConstraints(
        maxHeight: MediaQuery.sizeOf(context).height * 0.8,
      ),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surface,
        borderRadius: const BorderRadius.vertical(
          top: Radius.circular(Tokens.r20),
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(
          Tokens.s16,
          Tokens.s8,
          Tokens.s16,
          Tokens.s24,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Center(
              child: Container(
                width: 36,
                height: 4,
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.outlineVariant,
                  borderRadius: Tokens.brFull,
                ),
              ),
            ),
            const SizedBox(height: Tokens.s12),
            Text(
              widget.link.name,
              style: Theme.of(context).textTheme.titleLarge,
            ),
            const SizedBox(height: Tokens.s12),
            if (rows == null)
              const Center(child: CircularProgressIndicator())
            else if (rows.isEmpty)
              Column(
                key: const Key('linkDetailsEmptyGuide'),
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  EmptyState(message: widget.empty, compact: true),
                  Text(
                    s.linkDetailsEmptyHint,
                    textAlign: TextAlign.center,
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: Tokens.s12),
                  FilledButton.icon(
                    key: const Key('linkDetailsGoDetails'),
                    onPressed: _goToDetails,
                    icon: const Icon(Icons.receipt_long_outlined),
                    label: Text(s.goToDetails),
                  ),
                ],
              )
            else
              Flexible(
                child: ListView.separated(
                  shrinkWrap: true,
                  itemCount: rows.length,
                  separatorBuilder: (_, _) => const SizedBox(height: Tokens.s8),
                  itemBuilder: (_, index) {
                    final d = rows[index];
                    return AppCard(
                      child: ListTile(
                        contentPadding: EdgeInsets.zero,
                        title: Text(
                          d.remark.isEmpty ? s.emptyList : d.remark,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            MoneyText(
                              d.amountCents,
                              size: MoneySize.label,
                              kind: d.detailType == 1
                                  ? MoneyKind.income
                                  : MoneyKind.expense,
                            ),
                            IconButton(
                              tooltip: s.removeFromLink,
                              icon: const Icon(Icons.link_off),
                              onPressed: () => _remove(d),
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),
            const SizedBox(height: Tokens.s12),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(),
              child: Text(s.close),
            ),
          ],
        ),
      ),
    );
  }
}
