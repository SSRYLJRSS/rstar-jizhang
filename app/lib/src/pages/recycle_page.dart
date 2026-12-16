// 回收站页（WP-21b 视觉重排；UI-10 统一次级页面）：账本 / 账户 / 明细 三个计数入口
// + 6 档胶囊页签 + 列表（恢复 / 彻底删除前确认）+ 页脚说明。
//
// 规格：`docs/ui-spec/07-spec-settings-admin.md` §7；对照 `build-cache/orig-ui/44-recycle.*`
// （35sp 大标题「回收站」+ 账本/账户/明细 三行计数卡 + 「已删除的数据会被存放在回收站中」）。
//
// 保留的原功能（bridge 调用与业务口径一律不变）：
// - 数据一次取全（bridge `list_recycle`），Dart 按档渲染；行内容（名称/金额/时间/类型/
//   导入标记）全部由 Rust 解析，Dart 只拼 l10n 文案；
// - 分类档拆「一级 / 二级」两段、预算档拆「预算组 / 预算」两段（同旧 UI 分段口径）；
// - 「恢复」直接执行（`restore_recycle`），「彻底删除」先弹确认，明确对象与不可恢复后果
//   再执行（`purge_recycle`）；不展示任何保留期限承诺；
// - 恢复明细后余额重算、周期 purge 置空 cycle_id 等语义全在 bridge 侧。
library;

import 'package:material_ui/material_ui.dart';

import '../currency.dart';
import '../db.dart';
import '../design/components/app_card.dart';
import '../design/components/empty_state.dart';
import '../design/components/grouped_list_tile.dart';
import '../design/components/pill_tabs.dart';
import '../design/components/section_header.dart';
import '../design/tokens.dart';
import '../format.dart';
import '../l10n.dart';
import '../rust/api.dart';

/// 回收站数据读取（null = bridge `list_recycle`；测试注入合成数据）。
typedef RecycleLoader = Future<RecycleDto> Function();

/// 页签下标 → `RecycleRowDto.tab`（bridge 常量顺序：明细/账户/一级/二级/账本/预算组/预算/周期）。
///
/// 二级分类并入「分类」页签、预算并入「预算」页签（同旧 UI 分段口径）。
const List<int> _tabKinds = <int>[0, 1, 2, 4, 5, 7];

/// 回收站页。
class RecyclePage extends StatefulWidget {
  /// 创建回收站页。
  const RecyclePage({super.key, this.loader});

  /// 数据读取（null = 走 bridge）。
  final RecycleLoader? loader;

  @override
  State<RecyclePage> createState() => _RecyclePageState();
}

class _RecyclePageState extends State<RecyclePage> {
  /// 全量回收站数据（各档一次取全）。
  RecycleDto? _data;

  /// 当前页签下标（对应 [_tabKinds]）。
  int _tab = 0;

  String? _error;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload() async {
    try {
      final loader = widget.loader;
      final RecycleDto data;
      if (loader != null) {
        data = await loader();
      } else {
        final info = await ensureDb();
        data = await listRecycle(bookId: info.bookId);
      }
      if (!mounted) return;
      setState(() {
        _data = data;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = errorText(e);
        _data = null;
      });
    }
  }

  Future<void> _run(Future<void> Function() action) async {
    final s = stringsOf(context);
    try {
      await action();
      await _reload();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(content: Text('${s.msgSaveFailed}: ${errorText(e)}')),
        );
    }
  }

  /// 彻底删除前确认：明确对象与「无法恢复」，取消是默认安全路径。
  Future<void> _confirmPurgeRow(RecycleRowDto r) async {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(s.purge),
        content: Text(s.purgeConfirmBody(_title(r, s))),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(s.cancel),
          ),
          TextButton(
            style: TextButton.styleFrom(
              foregroundColor: theme.colorScheme.error,
            ),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(s.purge),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    await _run(() => purgeRecycle(tab: r.tab, id: r.id));
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final d = _data;
    return Scaffold(
      // 原版 44 为大标题页：顶栏只留返回箭头，标题由正文 32sp 大字承担
      appBar: AppBar(toolbarHeight: Tokens.appBarHeight),
      body: _error != null
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(Tokens.s24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Text(
                      '${s.loadFailed}: $_error',
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: Tokens.s12),
                    FilledButton(onPressed: _reload, child: Text(s.retry)),
                  ],
                ),
              ),
            )
          : d == null
          ? const Center(child: CircularProgressIndicator())
          : RefreshIndicator(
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
                  Padding(
                    padding: const EdgeInsets.fromLTRB(
                      0,
                      Tokens.s8,
                      0,
                      Tokens.s12,
                    ),
                    child: Text(
                      s.recycleTitle,
                      style: TextStyle(
                        fontSize: Tokens.fontHeadline,
                        fontWeight: FontWeight.w600,
                        letterSpacing: Tokens.letterSnug,
                        color: theme.colorScheme.onSurface,
                      ),
                    ),
                  ),
                  _entriesCard(d, s),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(
                      Tokens.s8,
                      Tokens.s16,
                      Tokens.s8,
                      0,
                    ),
                    child: Text(
                      s.recycleHint,
                      textAlign: TextAlign.center,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                  const SizedBox(height: Tokens.s16),
                  PillTabs(
                    items: <String>[
                      s.recycleDetails,
                      s.recycleAccounts,
                      s.recycleCategories,
                      s.recycleBooks,
                      s.recycleBudgets,
                      s.recycleCycles,
                    ],
                    selectedIndex: _tab,
                    onChanged: (index) => setState(() => _tab = index),
                  ),
                  const SizedBox(height: Tokens.s8),
                  ..._tabChildren(d, s),
                ],
              ),
            ),
    );
  }

  /// 三个计数入口（点行切到对应页签；顺序同原版：账本 / 账户 / 明细）。
  Widget _entriesCard(RecycleDto d, RstarStrings s) {
    return AppCard(
      padding: EdgeInsets.zero,
      child: Column(
        children: <Widget>[
          _entryRow(
            icon: Icons.menu_book_outlined,
            title: s.recycleBooks,
            count: d.books.length,
            tab: 3,
          ),
          _divider(),
          _entryRow(
            icon: Icons.account_balance_wallet_outlined,
            title: s.recycleAccounts,
            count: d.accounts.length,
            tab: 1,
          ),
          _divider(),
          _entryRow(
            icon: Icons.receipt_long_outlined,
            title: s.recycleDetails,
            count: d.details.length,
            tab: 0,
          ),
        ],
      ),
    );
  }

  /// 单条计数入口（功能图标保持中性；右侧数字用主色强调有内容，空档用次要色）。
  Widget _entryRow({
    required IconData icon,
    required String title,
    required int count,
    required int tab,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return GroupedListTile(
      icon: icon,
      iconColor: scheme.onSurfaceVariant,
      title: title,
      onTap: () => setState(() => _tab = tab),
      trailing: Text(
        '$count',
        style: TextStyle(
          fontSize: Tokens.fontTitle,
          fontWeight: FontWeight.w600,
          color: count > 0 ? scheme.primary : scheme.onSurfaceVariant,
          fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
        ),
      ),
    );
  }

  /// 当前页签的行（分类/预算档拆两段，各带小标题）。
  List<Widget> _tabChildren(RecycleDto d, RstarStrings s) {
    final kind = _tabKinds[_tab];
    final rows = switch (kind) {
      0 => d.details,
      1 => d.accounts,
      2 => <RecycleRowDto>[...d.groups, ...d.categories],
      4 => d.books,
      5 => <RecycleRowDto>[...d.budgetGroups, ...d.budgets],
      _ => d.cycles,
    };
    if (rows.isEmpty) {
      return <Widget>[
        EmptyState(
          message: s.emptyRecycle,
          illustration: Icon(
            Icons.delete_outline,
            size: Tokens.iconEmpty,
            color: Theme.of(context).colorScheme.outline,
          ),
        ),
      ];
    }
    if (kind == 2) {
      return <Widget>[
        if (d.groups.isNotEmpty) SectionHeader(s.groupLabel),
        for (final r in d.groups) _rowCard(r, s),
        if (d.categories.isNotEmpty) SectionHeader(s.categoryLabel),
        for (final r in d.categories) _rowCard(r, s),
      ];
    }
    if (kind == 5) {
      return <Widget>[
        if (d.budgetGroups.isNotEmpty) SectionHeader(s.budgetGroupLabel),
        for (final r in d.budgetGroups) _rowCard(r, s),
        if (d.budgets.isNotEmpty) SectionHeader(s.recycleBudgets),
        for (final r in d.budgets) _rowCard(r, s),
      ];
    }
    return <Widget>[for (final r in rows) _rowCard(r, s)];
  }

  /// 单行卡：图标 + 标题 + 金额 + 副标题 + 恢复 / 彻底删除（带确认）。
  Widget _rowCard(RecycleRowDto r, RstarStrings s) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final currency = CurrencyScope.maybeCurrencyOf(context);
    final sub = _subtitle(r, s);
    return AppCard(
      margin: const EdgeInsets.only(bottom: Tokens.s8),
      padding: EdgeInsets.zero,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: Tokens.rowHeight),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(
            Tokens.s16,
            Tokens.s8,
            Tokens.s4,
            Tokens.s8,
          ),
          child: Row(
            children: <Widget>[
              Icon(
                _iconOfTab(r.tab),
                size: Tokens.iconLg,
                color: scheme.onSurfaceVariant,
              ),
              const SizedBox(width: Tokens.s12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    // 金额列最多占用「标题列宽 − 8 − 32」，320dp（含大字号）下标题省略而不溢出
                    LayoutBuilder(
                      builder: (context, titleConstraints) {
                        final amountMax =
                            (titleConstraints.maxWidth - Tokens.s8 - Tokens.s32)
                                .clamp(0.0, double.infinity);
                        return Row(
                          children: <Widget>[
                            Expanded(
                              child: Text(
                                _title(r, s),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.titleMedium,
                              ),
                            ),
                            if (r.amountText.isNotEmpty) ...<Widget>[
                              const SizedBox(width: Tokens.s8),
                              ConstrainedBox(
                                constraints: BoxConstraints(
                                  maxWidth: amountMax,
                                ),
                                child: FittedBox(
                                  fit: BoxFit.scaleDown,
                                  alignment: Alignment.centerRight,
                                  child: Text(
                                    currency == null
                                        ? r.amountText
                                        : '${r.amountText} ${currency.unit}',
                                    maxLines: 1,
                                    softWrap: false,
                                    textAlign: TextAlign.end,
                                    style: TextStyle(
                                      fontSize: Tokens.fontBody,
                                      fontWeight: FontWeight.w600,
                                      color: scheme.onSurface,
                                      fontFeatures: const <FontFeature>[
                                        FontFeature.tabularFigures(),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ],
                        );
                      },
                    ),
                    if (sub.isNotEmpty) ...<Widget>[
                      const SizedBox(height: Tokens.s4),
                      Text(
                        sub,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: Tokens.fontCaption,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              TextButton(
                style: TextButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: Tokens.s8),
                  minimumSize: const Size(0, Tokens.touchTarget),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                onPressed: () =>
                    _run(() => restoreRecycle(tab: r.tab, id: r.id)),
                child: Text(
                  s.restore,
                  style: const TextStyle(fontSize: Tokens.fontLabel),
                ),
              ),
              IconButton(
                icon: const Icon(Icons.delete_forever, size: Tokens.iconMd),
                tooltip: s.purge,
                onPressed: () => _confirmPurgeRow(r),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 行图标（按回收站档位）。
  IconData _iconOfTab(int tab) => switch (tab) {
    0 => Icons.receipt_long_outlined,
    1 => Icons.account_balance_wallet_outlined,
    2 || 3 => Icons.category_outlined,
    4 => Icons.menu_book_outlined,
    _ => Icons.autorenew,
  };

  /// 行主标题（明细/周期无名称时用 l10n 兜底文案）。
  String _title(RecycleRowDto r, RstarStrings s) {
    if (r.title.isNotEmpty) return r.title;
    return switch (r.tab) {
      0 => s.uncategorized, // 明细无分类
      7 => s.importedHistory, // 周期导入历史行
      _ => s.emptyList,
    };
  }

  /// 行副标题：时间 · 类型 · 备注 / 账户类型 / 月起算日 / 周期单位 + 下次执行。
  String _subtitle(RecycleRowDto r, RstarStrings s) {
    final parts = <String>[];
    switch (r.tab) {
      case 0: // 明细
        if (r.timeMs > 0) parts.add(localMmddHhmm(r.timeMs));
        parts.add(detailTypeName(r.detailType, s));
        if (r.remark.isNotEmpty) parts.add(r.remark);
      case 1: // 账户
        parts.add(s.accountKindName(r.kind));
      case 4: // 账本
        parts.add('${s.monthStartDay} ${r.monthStart}');
      case 7: // 周期
        if (r.imported) {
          parts.add(s.importedHistory);
        } else {
          parts.add(s.periodName(r.period.toInt()));
          if (r.timeMs > 0) {
            parts.add('${s.nextRun} ${localMmddHhmm(r.timeMs)}');
          }
          if (r.isPause) parts.add(s.pausedLabel);
        }
      case 6: // 预算：绑定档位
        parts.add(switch (r.kind) {
          1 => s.groupLabel,
          2 => s.categoryLabel,
          _ => s.budgetTotal,
        });
    }
    return parts.join(' · ');
  }

  Widget _divider() => Divider(
    height: Tokens.dividerThickness,
    thickness: Tokens.dividerThickness,
    indent: Tokens.s16,
    endIndent: Tokens.s16,
    color: Theme.of(context).colorScheme.outlineVariant,
  );
}
