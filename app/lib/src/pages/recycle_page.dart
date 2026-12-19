// 回收站页（WP-21b 视觉重排；UI-10 统一次级页面；WP-11a 扩展 6 档计数与多 scope 原子批量）：
// 账本 / 账户 / 明细 / 分类(2+3) / 预算(5+6) / 周期(7) 六档计数入口 + 6 档胶囊页签
// + 单项/多选(scope=0)/清空当前页签(scope=1)/清空全回收站(scope=2) + 页脚说明。
//
// 规格：`docs/ui-spec/07-spec-settings-admin.md` §7；对照 `build-cache/orig-ui/44-recycle.*`。
//
// 保留的原功能（bridge 业务口径不变）：
// - 数据一次取全（bridge `list_recycle`），Dart 按 6 档渲染（合并 8 个内部 tab）；
// - 分类档拆「一级 / 二级」两段、预算档拆「预算组 / 预算」两段（同旧 UI 分段口径）；
// - 「恢复」走 `restore_recycle_batch`（严格 All-or-Nothing，返回受影响笔数与连带组合分片数）；
// - 「彻底删除」先弹确认，明确对象与不可恢复后果再执行；
// - 金额 `amountText` 由 Rust 按账本有效显示币种小数位预格式化纯数字（含 0 位
//   half-up），页面只原样展示，不拼单位/胶囊（ADR-0083）。
library;

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show Int64List;
import 'package:material_ui/material_ui.dart';

import '../db.dart';
import '../design/components/app_card.dart';
import '../design/components/empty_state.dart';
import '../design/components/pill_tabs.dart';
import '../design/components/section_header.dart';
import '../design/tokens.dart';
import '../format.dart';
import '../l10n.dart';
import '../rust/api.dart';

/// 回收站数据读取（null = bridge `list_recycle`；测试注入合成数据）。
typedef RecycleLoader = Future<RecycleDto> Function();

/// 回收站多 scope 原子批量执行器（生产走 bridge；测试注入记录参数或模拟回滚）。
typedef RecycleBatchExecutor = Future<BatchRecycleReportDto> Function(
  BatchRecycleInput input,
);

/// 页签下标 → 内部 tab 列表（bridge 常量：0明细/1账户/2一级/3二级/4账本/5预算组/6预算/7周期）。
///
/// 分类页签合并 `2+3`、预算页签合并 `5+6`，与后端 `validate_scope1_internal_tabs` 白名单一致。
const List<List<int>> _tabInternalTabs = <List<int>>[
  <int>[0], // 明细
  <int>[1], // 账户
  <int>[2, 3], // 分类（一级 + 二级）
  <int>[4], // 账本（全局）
  <int>[5, 6], // 预算（预算组 + 预算）
  <int>[7], // 周期
];

/// 回收站页。
class RecyclePage extends StatefulWidget {
  /// 创建回收站页。
  const RecyclePage({
    super.key,
    this.loader,
    this.bookId,
    this.batchRestore,
    this.batchPurge,
    this.purgeOne,
  });

  /// 数据读取（null = 走 bridge）。
  final RecycleLoader? loader;

  /// 当前账本 id（测试注入 [loader] 时使用；null = 从 `ensureDb()` 取，带 loader 回退 1）。
  final int? bookId;

  /// 批量恢复执行器（null = 走 bridge `restoreRecycleBatch`）。
  final RecycleBatchExecutor? batchRestore;

  /// 批量彻底删除执行器（null = 走 bridge `purgeRecycleBatch`）。
  final RecycleBatchExecutor? batchPurge;

  /// 单项彻底删除执行器（null = 走 bridge `purgeRecycle`）。
  final Future<void> Function(int tab, int id)? purgeOne;

  @override
  State<RecyclePage> createState() => _RecyclePageState();
}

class _RecyclePageState extends State<RecyclePage> {
  static const String _menuClearTab = 'clearTab';
  static const String _menuClearAll = 'clearAll';

  /// 全量回收站数据（各档一次取全）。
  RecycleDto? _data;

  /// 当前账本 id（批量 scope 调用需要）。
  int _bookId = 1;

  /// 当前页签下标（对应 [_tabInternalTabs]）。
  int _tab = 0;

  /// 多选态（scope = 0）。
  bool _selecting = false;

  /// 多选目标集合（按 `(tab, id)` 唯一标识）。
  final Set<RecycleTargetRef> _selected = <RecycleTargetRef>{};

  /// 批量操作进行中（防重复点击）。
  bool _busy = false;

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
      var bookId = widget.bookId ?? _bookId;
      if (loader != null) {
        data = await loader();
      } else {
        final info = await ensureDb();
        bookId = info.bookId;
        data = await listRecycle(bookId: info.bookId);
      }
      if (!mounted) return;
      final alive = _aliveRefs(data);
      setState(() {
        _data = data;
        _bookId = bookId;
        _selected.retainWhere(alive.contains);
        if (_selected.isEmpty) _selecting = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      final s = stringsOf(context);
      setState(() {
        _error = userError(e, s, fallback: s.loadFailed);
        _data = null;
      });
    }
  }

  Set<RecycleTargetRef> _aliveRefs(RecycleDto d) => <RecycleTargetRef>{
    for (final r in d.details) RecycleTargetRef(tab: r.tab, id: r.id),
    for (final r in d.accounts) RecycleTargetRef(tab: r.tab, id: r.id),
    for (final r in d.groups) RecycleTargetRef(tab: r.tab, id: r.id),
    for (final r in d.categories) RecycleTargetRef(tab: r.tab, id: r.id),
    for (final r in d.books) RecycleTargetRef(tab: r.tab, id: r.id),
    for (final r in d.budgetGroups) RecycleTargetRef(tab: r.tab, id: r.id),
    for (final r in d.budgets) RecycleTargetRef(tab: r.tab, id: r.id),
    for (final r in d.cycles) RecycleTargetRef(tab: r.tab, id: r.id),
  };

  List<RecycleRowDto> _rowsForTab(RecycleDto d, int uiTab) => switch (uiTab) {
    0 => d.details,
    1 => d.accounts,
    2 => <RecycleRowDto>[...d.groups, ...d.categories],
    3 => d.books,
    4 => <RecycleRowDto>[...d.budgetGroups, ...d.budgets],
    _ => d.cycles,
  };

  int _bookItemsCount(RecycleDto d) =>
      d.details.length +
      d.accounts.length +
      d.groups.length +
      d.categories.length +
      d.budgetGroups.length +
      d.budgets.length +
      d.cycles.length;

  int _totalCount(RecycleDto d) => _bookItemsCount(d) + d.books.length;

  String _tabLabel(int uiTab, RstarStrings s) => switch (uiTab) {
    0 => s.recycleDetails,
    1 => s.recycleAccounts,
    2 => s.recycleCategories,
    3 => s.recycleBooks,
    4 => s.recycleBudgets,
    _ => s.recycleCycles,
  };

  void _snack(String message) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  /// 将后端拒绝原因映射为用户可读文案（退款父单仍在回收站给出明确提示，A11）。
  String _recycleErrorReason(Object e, RstarStrings s) {
    final raw = errorText(e);
    if (raw.contains('退款父单仍在回收站')) {
      return s.recycleRefundParentDeletedHint;
    }
    if (raw.contains('FX_ERR:')) {
      return fxErrorText(e, s);
    }
    return userError(e, s, fallback: raw);
  }

  Future<void> _showBatchFailureDialog(Object e) async {
    final s = stringsOf(context);
    final reason = _recycleErrorReason(e, s);
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(s.msgSaveFailed),
        content: Text(s.recycleBatchFailedAllRolledBack(reason)),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text(s.close),
          ),
        ],
      ),
    );
  }

  Future<void> _execRestoreBatch(BatchRecycleInput input) async {
    if (_busy) return;
    final s = stringsOf(context);
    setState(() => _busy = true);
    try {
      final exec = widget.batchRestore;
      final report = exec != null
          ? await exec(input)
          : await restoreRecycleBatch(input: input);
      if (!mounted) return;
      final affected = report.affected.toInt();
      final extra = report.extraComboMembers.toInt();
      _snack(
        extra > 0
            ? s.recycleBatchRestored(affected, extra)
            : s.recycleBatchRestoredSimple(affected),
      );
      setState(() {
        _selecting = false;
        _selected.clear();
        _busy = false;
      });
      await _reload();
    } catch (e) {
      if (!mounted) return;
      setState(() => _busy = false);
      await _showBatchFailureDialog(e);
      if (mounted) await _reload();
    }
  }

  Future<void> _execPurgeBatch(BatchRecycleInput input) async {
    if (_busy) return;
    final s = stringsOf(context);
    setState(() => _busy = true);
    try {
      final exec = widget.batchPurge;
      final report = exec != null
          ? await exec(input)
          : await purgeRecycleBatch(input: input);
      if (!mounted) return;
      _snack(s.recycleBatchPurged(report.affected.toInt()));
      setState(() {
        _selecting = false;
        _selected.clear();
        _busy = false;
      });
      await _reload();
    } catch (e) {
      if (!mounted) return;
      setState(() => _busy = false);
      await _showBatchFailureDialog(e);
      if (mounted) await _reload();
    }
  }

  void _exitSelection() {
    if (!_selecting && _selected.isEmpty) return;
    setState(() {
      _selecting = false;
      _selected.clear();
    });
  }

  void _switchTab(int index) {
    if (_tab == index) return;
    setState(() {
      _tab = index;
      _selecting = false;
      _selected.clear();
    });
  }

  void _toggleSelected(RecycleRowDto r) {
    final ref = RecycleTargetRef(tab: r.tab, id: r.id);
    setState(() {
      if (!_selected.remove(ref)) _selected.add(ref);
    });
  }

  void _toggleSelectAllCurrentTab() {
    final d = _data;
    if (d == null) return;
    final refs = <RecycleTargetRef>[
      for (final r in _rowsForTab(d, _tab))
        RecycleTargetRef(tab: r.tab, id: r.id),
    ];
    if (refs.isEmpty) return;
    setState(() {
      if (refs.every(_selected.contains)) {
        _selected.clear();
      } else {
        _selected
          ..clear()
          ..addAll(refs);
      }
    });
  }

  /// 单行恢复：统一走 `restoreRecycleBatch(scope=0)` 以拿到连带组合分片数与明确回滚原因。
  Future<void> _restoreRow(RecycleRowDto r) async {
    await _execRestoreBatch(
      BatchRecycleInput(
        bookId: _bookId,
        scope: 0,
        targets: <RecycleTargetRef>[RecycleTargetRef(tab: r.tab, id: r.id)],
        internalTabs: Int64List(0),
      ),
    );
  }

  /// 多选批量恢复（scope = 0）；含明细时提示组合账单将整组恢复。
  Future<void> _confirmBatchRestore() async {
    if (_selected.isEmpty || _busy) return;
    final s = stringsOf(context);
    final hasDetail = _selected.any((t) => t.tab == 0);
    if (hasDetail) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(s.recycleBatchRestore),
          content: Text(
            '${s.selectedCount(_selected.length)}\n\n${s.recycleComboRestoreHint}',
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: Text(s.cancel),
            ),
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: Text(s.restore),
            ),
          ],
        ),
      );
      if (ok != true || !mounted) return;
    }
    await _execRestoreBatch(
      BatchRecycleInput(
        bookId: _bookId,
        scope: 0,
        targets: _selected.toList(),
        internalTabs: Int64List(0),
      ),
    );
  }

  /// 多选批量彻底删除（scope = 0）。
  Future<void> _confirmBatchPurge() async {
    if (_selected.isEmpty || _busy) return;
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(s.recycleActionPurgeConfirmTitle),
        content: Text(s.purgeConfirmBody(s.selectedCount(_selected.length))),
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
    await _execPurgeBatch(
      BatchRecycleInput(
        bookId: _bookId,
        scope: 0,
        targets: _selected.toList(),
        internalTabs: Int64List(0),
      ),
    );
  }

  /// 清空当前页签（scope = 1；分类传 `[2,3]`、预算传 `[5,6]`）。
  Future<void> _confirmClearCurrentTab() async {
    final d = _data;
    if (d == null || _busy) return;
    final count = _rowsForTab(d, _tab).length;
    if (count == 0) return;
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final label = _tabLabel(_tab, s);
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(s.recycleClearTabConfirmTitle(label)),
        content: Text(s.recycleClearTabConfirmBody(label, count)),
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
    await _execPurgeBatch(
      BatchRecycleInput(
        bookId: _bookId,
        scope: 1,
        targets: const <RecycleTargetRef>[],
        internalTabs: Int64List.fromList(_tabInternalTabs[_tab]),
      ),
    );
  }

  /// 清空全回收站（scope = 2；二次确认显式告知含当前账本全部回收项与全局已删账本）。
  Future<void> _confirmClearAll() async {
    final d = _data;
    if (d == null || _busy) return;
    final bookItems = _bookItemsCount(d);
    final deletedBooks = d.books.length;
    if (bookItems + deletedBooks == 0) return;
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(s.recycleClearAllConfirmTitle),
        content: Text(s.recycleClearAllConfirmBody(bookItems, deletedBooks)),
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
            child: Text(s.recycleClearAll),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    await _execPurgeBatch(
      BatchRecycleInput(
        bookId: _bookId,
        scope: 2,
        targets: const <RecycleTargetRef>[],
        internalTabs: Int64List(0),
      ),
    );
  }

  Future<void> _runSinglePurge(RecycleRowDto r) async {
    try {
      final purge = widget.purgeOne;
      if (purge != null) {
        await purge(r.tab.toInt(), r.id.toInt());
      } else {
        await purgeRecycle(tab: r.tab, id: r.id);
      }
      if (!mounted) return;
      await _reload();
    } catch (e) {
      if (!mounted) return;
      await _showBatchFailureDialog(e);
      if (mounted) await _reload();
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
    await _runSinglePurge(r);
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final d = _data;
    final currentCount = d == null ? 0 : _rowsForTab(d, _tab).length;
    final totalCount = d == null ? 0 : _totalCount(d);
    return PopScope(
      canPop: !_selecting,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _selecting) _exitSelection();
      },
      child: Scaffold(
        // 原版 44 为大标题页：顶栏只留返回箭头，标题由正文 32sp 大字承担
        appBar: AppBar(
          toolbarHeight: Tokens.appBarHeight,
          actions: _selecting
              ? <Widget>[
                  TextButton(
                    onPressed: currentCount == 0
                        ? null
                        : _toggleSelectAllCurrentTab,
                    child: Text(
                      d != null &&
                              _rowsForTab(d, _tab).every(
                                (r) => _selected.contains(
                                  RecycleTargetRef(tab: r.tab, id: r.id),
                                ),
                              )
                          ? s.clear
                          : s.selectAll,
                    ),
                  ),
                  TextButton(onPressed: _exitSelection, child: Text(s.cancel)),
                ]
              : <Widget>[
                  if (currentCount > 0)
                    IconButton(
                      key: const Key('recycleBatchToggle'),
                      icon: const Icon(Icons.checklist),
                      tooltip: s.batchManage,
                      onPressed: () => setState(() {
                        _selecting = true;
                        _selected.clear();
                      }),
                    ),
                  if (d != null)
                    PopupMenuButton<String>(
                      key: const Key('recycleMoreMenu'),
                      tooltip: s.moreActions,
                      onSelected: (value) {
                        if (value == _menuClearTab) {
                          _confirmClearCurrentTab();
                        } else if (value == _menuClearAll) {
                          _confirmClearAll();
                        }
                      },
                      itemBuilder: (context) => <PopupMenuEntry<String>>[
                        PopupMenuItem<String>(
                          value: _menuClearTab,
                          enabled: currentCount > 0 && !_busy,
                          child: Text(s.recycleClearCurrentTab),
                        ),
                        PopupMenuItem<String>(
                          value: _menuClearAll,
                          enabled: totalCount > 0 && !_busy,
                          child: Text(s.recycleClearAll),
                        ),
                      ],
                    ),
                ],
        ),
        bottomNavigationBar: _selecting ? _batchBar(s) : null,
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
                      onChanged: _switchTab,
                    ),
                    const SizedBox(height: Tokens.s8),
                    ..._tabChildren(d, s),
                  ],
                ),
              ),
      ),
    );
  }

  /// 底部批量操作栏（scope = 0）：已选计数 + 批量恢复 + 批量彻底删除。
  Widget _batchBar(RstarStrings s) {
    final scheme = Theme.of(context).colorScheme;
    return Material(
      key: const Key('recycleBatchBar'),
      color: scheme.surfaceContainerHigh,
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: Tokens.s16,
            vertical: Tokens.s8,
          ),
          child: Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  s.selectedCount(_selected.length),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: Tokens.fontLabel,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
              TextButton(
                key: const Key('recycleBatchRestoreBtn'),
                onPressed: _selected.isEmpty || _busy
                    ? null
                    : _confirmBatchRestore,
                child: Text(s.recycleBatchRestore),
              ),
              TextButton(
                key: const Key('recycleBatchPurgeBtn'),
                style: TextButton.styleFrom(foregroundColor: scheme.error),
                onPressed: _selected.isEmpty || _busy
                    ? null
                    : _confirmBatchPurge,
                child: Text(s.recycleBatchPurge),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 6 档计数入口（正确映射后端 8 个内部 tab：账本 4、账户 1、明细 0、分类 2+3、预算 5+6、周期 7）。
  ///
  /// 窄屏（<340dp）2 列 × 3 行，常规屏 3 列 × 2 行，避免 6 行竖排挤走首屏列表内容。
  Widget _entriesCard(RecycleDto d, RstarStrings s) {
    final categoryCount = d.groups.length + d.categories.length;
    final budgetCount = d.budgetGroups.length + d.budgets.length;
    final cells = <Widget>[
      _entryCell(
        key: const ValueKey<String>('recycle-count-book'),
        icon: Icons.menu_book_outlined,
        title: s.recycleBooks,
        count: d.books.length,
        tab: 3,
      ),
      _entryCell(
        key: const ValueKey<String>('recycle-count-account'),
        icon: Icons.account_balance_wallet_outlined,
        title: s.recycleAccounts,
        count: d.accounts.length,
        tab: 1,
      ),
      _entryCell(
        key: const ValueKey<String>('recycle-count-detail'),
        icon: Icons.receipt_long_outlined,
        title: s.recycleDetails,
        count: d.details.length,
        tab: 0,
      ),
      _entryCell(
        key: const ValueKey<String>('recycle-count-category'),
        icon: Icons.category_outlined,
        title: s.recycleCategories,
        tooltip: s.recycleTabCategoriesDesc,
        count: categoryCount,
        tab: 2,
      ),
      _entryCell(
        key: const ValueKey<String>('recycle-count-budget'),
        icon: Icons.pie_chart_outline,
        title: s.recycleBudgets,
        tooltip: s.recycleTabBudgetsDesc,
        count: budgetCount,
        tab: 4,
      ),
      _entryCell(
        key: const ValueKey<String>('recycle-count-cycle'),
        icon: Icons.autorenew,
        title: s.recycleCycles,
        count: d.cycles.length,
        tab: 5,
      ),
    ];
    return AppCard(
      padding: EdgeInsets.zero,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final columns = constraints.maxWidth < 340 ? 2 : 3;
          final rows = <Widget>[];
          for (var i = 0; i < cells.length; i += columns) {
            if (i > 0) {
              rows.add(
                Divider(
                  height: Tokens.dividerThickness,
                  thickness: Tokens.dividerThickness,
                  color: Theme.of(context).colorScheme.outlineVariant,
                ),
              );
            }
            rows.add(
              IntrinsicHeight(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    for (var c = 0; c < columns; c++) ...<Widget>[
                      if (c > 0)
                        VerticalDivider(
                          width: Tokens.dividerThickness,
                          thickness: Tokens.dividerThickness,
                          color: Theme.of(context).colorScheme.outlineVariant,
                        ),
                      Expanded(
                        child: i + c < cells.length
                            ? cells[i + c]
                            : const SizedBox.shrink(),
                      ),
                    ],
                  ],
                ),
              ),
            );
          }
          return Column(children: rows);
        },
      ),
    );
  }

  /// 单个计数格（图标 + 标题 + 等宽数字；点击切换至对应页签）。
  Widget _entryCell({
    Key? key,
    required IconData icon,
    required String title,
    String? tooltip,
    required int count,
    required int tab,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final active = _tab == tab;
    Widget cell = Material(
      type: MaterialType.transparency,
      child: InkWell(
        key: key,
        onTap: () => _switchTab(tab),
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: Tokens.s8,
            vertical: Tokens.s8,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            children: <Widget>[
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: <Widget>[
                  Icon(
                    icon,
                    size: Tokens.iconSm,
                    color: active ? scheme.primary : scheme.onSurfaceVariant,
                  ),
                  const SizedBox(width: Tokens.s4),
                  Flexible(
                    child: Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: Tokens.fontCaption,
                        fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                        color: active ? scheme.primary : scheme.onSurface,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: Tokens.s4),
              Text(
                '$count',
                style: TextStyle(
                  fontSize: Tokens.fontTitle,
                  fontWeight: FontWeight.w600,
                  color: count > 0 ? scheme.primary : scheme.onSurfaceVariant,
                  fontFeatures: const <FontFeature>[
                    FontFeature.tabularFigures(),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
    if (tooltip != null && tooltip.isNotEmpty) {
      cell = Tooltip(message: tooltip, child: cell);
    }
    return cell;
  }

  /// 当前页签的行（分类/预算档拆两段，各带小标题）。
  List<Widget> _tabChildren(RecycleDto d, RstarStrings s) {
    final rows = _rowsForTab(d, _tab);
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
    if (_tab == 2) {
      return <Widget>[
        if (d.groups.isNotEmpty) SectionHeader(s.groupLabel),
        for (final r in d.groups) _rowCard(r, s),
        if (d.categories.isNotEmpty) SectionHeader(s.categoryLabel),
        for (final r in d.categories) _rowCard(r, s),
      ];
    }
    if (_tab == 4) {
      return <Widget>[
        if (d.budgetGroups.isNotEmpty) SectionHeader(s.budgetGroupLabel),
        for (final r in d.budgetGroups) _rowCard(r, s),
        if (d.budgets.isNotEmpty) SectionHeader(s.recycleBudgets),
        for (final r in d.budgets) _rowCard(r, s),
      ];
    }
    return <Widget>[for (final r in rows) _rowCard(r, s)];
  }

  /// 单行卡：图标/复选框 + 标题 + 金额 + 副标题 + 恢复 / 彻底删除（带确认）。
  Widget _rowCard(RecycleRowDto r, RstarStrings s) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final sub = _subtitle(r, s);
    final ref = RecycleTargetRef(tab: r.tab, id: r.id);
    final selected = _selected.contains(ref);
    Widget card = AppCard(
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
              if (_selecting)
                Checkbox(
                  value: selected,
                  visualDensity: VisualDensity.compact,
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  onChanged: _busy ? null : (_) => _toggleSelected(r),
                )
              else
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
                                    r.amountText,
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
              if (!_selecting) ...<Widget>[
                TextButton(
                  style: TextButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: Tokens.s8),
                    minimumSize: const Size(0, Tokens.touchTarget),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: _busy ? null : () => _restoreRow(r),
                  child: Text(
                    s.restore,
                    style: const TextStyle(fontSize: Tokens.fontLabel),
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.delete_forever, size: Tokens.iconMd),
                  tooltip: s.purge,
                  onPressed: _busy ? null : () => _confirmPurgeRow(r),
                ),
              ],
            ],
          ),
        ),
      ),
    );
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: _selecting ? () => _toggleSelected(r) : null,
      onLongPress: _selecting
          ? null
          : () => setState(() {
              _selecting = true;
              _selected
                ..clear()
                ..add(ref);
            }),
      child: card,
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
}
