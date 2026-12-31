// 预算页（UI-09 / v5.2）：剩余 Hero + 总预算·已支出·日均可用三列 +
// 带「今天」刻度的 6dp 进度条 + 分类预算行 + 预算详情页。
//
// 规格：v5 迁移期页面规格（内部文档已清理）；数据口径见
// v5 迁移期数据契约（内部文档已清理）与 ADR-0034。
//
// 数据口径（金额一律 i64 分，无浮点）：
// - 账单月窗口一律由 `CalendarWindows.billingMonthAt` 显式计算，起点非 1 日时同样成立；
// - 本月已支出只取 Rust 的 `monthSpentCents`（对明细聚合一次），**不把各行 spent 相加**；
// - 总预算金额取 `totalLimitCents`；分类预算行只展示一/二级预算，总预算行不重复出现在列表；
// - 超支判定沿用 Rust `overspent`（spent > limit），UI 只用风险色 + 文字提示，不拦截。
//
// 能力现状：预算转移（`transferBudget`）与结转（`isCarryOver`/`carryOverCents`）都有真实接口，
// release 与 debug 都不展示假入口（不写「待接入」toast）；编辑 / 删除 / 报表 / 本月设置均调用真实能力。
//
// 展示层与加载层分离（[BudgetsView] / [BudgetsSnapshot]）：测试注入合成 DTO，
// 不触达 bridge 与真实账单。
library;

import 'package:material_ui/material_ui.dart';

import '../amount.dart';
import '../budget_period.dart';
import '../currency.dart';
import '../calendar.dart';
import '../db.dart';
import '../design/components/app_card.dart';
import '../design/components/budget_progress.dart';
import '../design/components/category_avatar.dart';
import '../design/components/empty_state.dart';
import '../design/components/key_pad.dart';
import '../design/components/money_text.dart';
import '../design/components/picker_sheet.dart';
import '../design/components/pill_tabs.dart';
import '../design/components/section_header.dart';
import '../design/tokens.dart';
import '../format.dart';
import '../l10n.dart';
import '../rust/api.dart';
import 'budget_items_view.dart';
import '../design/components/responsive_body.dart';

/// 预算页一次加载的真实快照（展示层与加载层解耦，测试可注入合成数据）。
class BudgetsSnapshot {
  /// 创建快照。
  const BudgetsSnapshot({
    required this.page,
    required this.info,
    required this.monthStartMs,
    required this.monthEndMs,
  });

  /// Rust 预算页数据（金额与已花口径原样使用）。
  final BudgetsPageDto page;

  /// 当前账本信息（新建预算需要 bookId / monthStart）。
  final AppInfo info;

  /// 当前账单月窗口起点（[start, end)）。
  final int monthStartMs;

  /// 当前账单月窗口终点（不含）。
  final int monthEndMs;
}

/// 预算页快照加载器（null = 走 bridge）。
typedef BudgetsLoader = Future<BudgetsSnapshot> Function();

/// 剩余 Hero 卡 Key（测试几何 / 文案断言用）。
const Key budgetsHeroCardKey = ValueKey<String>('budgets-hero-card');

/// 无总预算事实卡 Key。
const Key budgetsEmptyCardKey = ValueKey<String>('budgets-empty-card');

/// 无总预算卡内「设置预算」按钮 Key。
const Key budgetsSetBudgetKey = ValueKey<String>('budgets-set-budget');

/// 分类预算空态卡 Key。
const Key budgetsNoCategoryCardKey = ValueKey<String>(
  'budgets-no-category-card',
);

/// 分类预算行 Key（[id] 为预算 id）。
Key budgetRowKey(int id) => ValueKey<String>('budget-row-$id');

/// 分类预算行（kind != 0）。
///
/// 总预算行由 Hero 展示；这里只返回一级 / 二级分类预算，
/// 避免同一个总额在 Hero 与列表各出现一次（也不把行金额再做合计）。
List<BudgetRowDto> budgetCategoryRows(BudgetsPageDto page) =>
    page.rows.where((row) => row.kind != 0).toList(growable: false);

/// 总预算行（kind == 0；没有则 null）。
BudgetRowDto? budgetTotalRow(BudgetsPageDto page) {
  for (final row in page.rows) {
    if (row.kind == 0) return row;
  }
  return null;
}

/// 账单月窗口的展示派生量（全部由显式窗口 + 本地日历推导，金额仍是 int 分）。
///
/// [totalDays]：账期总天数；
/// [daysLeft]：从今天到窗口终点（含今天，至少 1）；
/// [elapsedDays]：从窗口起点到今天（含今天，至少 1）；
/// [todayRatio]：「今天」在窗口中的位置（0~1，仅用于刻度）。
typedef BudgetWindowProgress = ({
  int totalDays,
  int daysLeft,
  int elapsedDays,
  double todayRatio,
});

/// 计算账单月窗口的剩余 / 已过天数与今天刻度。
BudgetWindowProgress budgetWindowProgress({
  required int startMs,
  required int endMs,
  required DateTime now,
}) {
  final startLocal = DateTime.fromMillisecondsSinceEpoch(startMs);
  final endLocal = DateTime.fromMillisecondsSinceEpoch(endMs);
  final startDay = DateTime(startLocal.year, startLocal.month, startLocal.day);
  final endDay = DateTime(endLocal.year, endLocal.month, endLocal.day);
  final today = DateTime(now.year, now.month, now.day);
  var total = endDay.difference(startDay).inDays;
  if (total <= 0) total = 1;
  var left = endDay.difference(today).inDays;
  if (left <= 0) left = 1;
  var elapsed = today.difference(startDay).inDays + 1;
  if (elapsed <= 0) elapsed = 1;
  final span = endMs - startMs;
  final ratio = span <= 0
      ? 0.0
      : ((now.millisecondsSinceEpoch - startMs) / span).clamp(0.0, 1.0);
  return (
    totalDays: total,
    daysLeft: left,
    elapsedDays: elapsed,
    todayRatio: ratio.toDouble(),
  );
}

/// 窗口 → `MM.dd - MM.dd`（终点为左闭右开，展示末日最后一天）。
String budgetPeriodText(int startMs, int endMs) {
  final start = DateTime.fromMillisecondsSinceEpoch(startMs);
  final end = DateTime.fromMillisecondsSinceEpoch(endMs - 1);
  String two(int n) => n.toString().padLeft(2, '0');
  return '${two(start.month)}.${two(start.day)} - '
      '${two(end.month)}.${two(end.day)}';
}

/// 预算页。
class BudgetsPage extends StatefulWidget {
  /// 创建预算页。
  const BudgetsPage({
    super.key,
    this.loadSnapshot,
    this.loadSnapshotAt,
    this.loadItems,
  });

  /// 月度快照加载器（null = 走 bridge；测试注入合成数据）。
  final BudgetsLoader? loadSnapshot;

  /// 按指定账单月起点加载月度快照（翻月测试注入；null 时回退 [loadSnapshot]）。
  final Future<BudgetsSnapshot> Function(int monthStartMs)? loadSnapshotAt;

  /// 周期预算加载器（null = 走 bridge；测试注入合成数据）。
  final BudgetItemsLoader? loadItems;

  @override
  State<BudgetsPage> createState() => _BudgetsPageState();
}

class _BudgetsPageState extends State<BudgetsPage> {
  /// 当前账单月窗口起点（null = 含今天的账单月）。
  int? _monthStartMs;

  /// 加载快照（展示层与 bridge 分离）。
  BudgetsSnapshot? _snapshot;

  String? _error;

  /// 0 = 月度预算，1 = 周期预算。
  int _tab = 0;
  BudgetItemsSnapshot? _items;
  String? _itemsError;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload() async {
    try {
      final at = widget.loadSnapshotAt;
      final loader = widget.loadSnapshot;
      final BudgetsSnapshot snapshot;
      if (at != null && _monthStartMs != null) {
        snapshot = await at(_monthStartMs!);
      } else if (loader != null) {
        snapshot = await loader();
      } else if (at != null) {
        snapshot = await at(DateTime.now().millisecondsSinceEpoch);
      } else {
        snapshot = await _loadFromBridge();
      }
      if (!mounted) return;
      setState(() {
        _monthStartMs = snapshot.monthStartMs;
        _snapshot = snapshot;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      final s = stringsOf(context);
      setState(() {
        _error = userError(e, s, fallback: s.loadFailed);
        _snapshot = null;
      });
    }
  }

  void _shiftMonth(int dir) {
    final snapshot = _snapshot;
    if (snapshot == null) return;
    final next = CalendarWindows.shiftBillingMonth(
      TimeWindow(snapshot.monthStartMs, snapshot.monthEndMs),
      dir,
      snapshot.info.monthStart,
    );
    setState(() => _monthStartMs = next.startMs);
    _reload();
  }

  /// 生产环境加载器：窗口由本地日历显式计算后交给 Rust（同一天/月/年口径）。
  Future<BudgetsSnapshot> _loadFromBridge() async {
    final info = await ensureDb();
    final now = DateTime.now();
    final window = CalendarWindows.billingMonthAt(
      _monthStartMs ?? now.millisecondsSinceEpoch,
      info.monthStart,
    );
    final page = await listBudgetsWindow(
      bookId: info.bookId,
      monthStartMs: window.startMs,
      monthEndMs: window.endMs,
      monthText: CalendarWindows.monthLabel(window),
    );
    return BudgetsSnapshot(
      page: page,
      info: info,
      monthStartMs: window.startMs,
      monthEndMs: window.endMs,
    );
  }

  Future<void> _reloadItems() async {
    try {
      final loader = widget.loadItems;
      final snapshot = loader != null
          ? await loader()
          : await _loadItemsFromBridge();
      if (!mounted) return;
      setState(() {
        _items = snapshot;
        _itemsError = null;
      });
    } catch (e) {
      if (!mounted) return;
      final s = stringsOf(context);
      setState(() {
        _itemsError = userError(e, s, fallback: s.loadFailed);
        _items = null;
      });
    }
  }

  Future<BudgetItemsSnapshot> _loadItemsFromBridge() async {
    final info = await ensureDb();
    final now = DateTime.now();
    var items = await listBudgetItems(bookId: info.bookId);
    final groups = await listBudgetGroups(bookId: info.bookId);
    // 自动结转：只处理支出预算；以持久化 next_carry_over_ms 做幂等键，
    // 失败不阻塞页面（下一轮会重试）。
    var carried = false;
    for (final item in items) {
      final next = item.nextCarryOverMs.toInt();
      if (!item.isCarryOver ||
          item.detailType.toInt() != 0 ||
          next <= 0 ||
          now.millisecondsSinceEpoch < next) {
        continue;
      }
      try {
        final prevWindow = budgetItemWindow(
          item: item,
          now: DateTime.fromMillisecondsSinceEpoch(next - 1),
        );
        final prevStats = await budgetItemStats(
          itemId: item.id,
          startMs: prevWindow.startMs,
          endMs: prevWindow.endMs,
        );
        final currentWindow = budgetItemWindow(item: item, now: now);
        final carry =
            item.amountCents.toInt() +
            item.carryOverCents.toInt() -
            item.transferAmountCents.toInt() -
            prevStats.expenseCents.toInt();
        await applyBudgetCarry(
          itemId: item.id,
          expectedNextMs: next,
          carryOverCents: carry,
          nextMs: currentWindow.endMs,
        );
        carried = true;
      } catch (_) {
        // 已被其他操作更新/窗口异常：保留旧值，展示层继续可用。
      }
    }
    if (carried) {
      items = await listBudgetItems(bookId: info.bookId);
    }
    final rows = <BudgetItemRow>[];
    for (final item in items) {
      final window = budgetItemWindow(item: item, now: now);
      final stats = await budgetItemStats(
        itemId: item.id,
        startMs: window.startMs,
        endMs: window.endMs,
      );
      rows.add(
        BudgetItemRow(
          item: item,
          stats: stats,
          startMs: window.startMs,
          endMs: window.endMs,
        ),
      );
    }
    return BudgetItemsSnapshot(groups: groups, rows: rows);
  }

  Future<void> _switchTab(int index) async {
    if (_tab == index) return;
    setState(() => _tab = index);
    if (index == 1 && _items == null) await _reloadItems();
  }

  Future<void> _openItemForm({BudgetItemDto? edit}) async {
    final snapshot = _snapshot;
    if (snapshot == null) return;
    final groups = _items?.groups ?? const <BudgetGroupDto>[];
    final saved = await showBudgetItemForm(
      context,
      bookId: snapshot.info.bookId,
      groups: groups,
      edit: edit,
    );
    if (saved == true && mounted) await _reloadItems();
  }

  Future<void> _openTransfer() async {
    final snapshot = _snapshot;
    final items = _items;
    if (snapshot == null || items == null) return;
    if (items.rows.length < 2) {
      _toast(stringsOf(context).budgetTransferPick);
      return;
    }
    final saved = await showBudgetTransferSheet(
      context,
      items: items.rows.map((r) => r.item).toList(),
      bookId: snapshot.info.bookId,
    );
    if (saved == true && mounted) await _reloadItems();
  }

  Future<void> _addGroup() async {
    final snapshot = _snapshot;
    if (snapshot == null) return;
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) =>
          _BudgetGroupNameDialog(title: stringsOf(ctx).newBudgetGroup),
    );
    if (name == null || !mounted) return;
    try {
      await saveBudgetGroup(
        input: BudgetGroupSaveInput(
          id: 0,
          bookId: snapshot.info.bookId,
          name: name,
          sort: (_items?.groups.length ?? 0),
        ),
      );
      if (mounted) await _reloadItems();
    } catch (e) {
      if (mounted) _toast(userError(e, stringsOf(context)));
    }
  }

  Future<void> _editGroup(BudgetGroupDto group) async {
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => _BudgetGroupNameDialog(
        title: stringsOf(ctx).budgetGroupEdit,
        initialName: group.name,
      ),
    );
    if (name == null || !mounted) return;
    try {
      await saveBudgetGroup(
        input: BudgetGroupSaveInput(
          id: group.id,
          bookId: group.bookId,
          name: name,
          sort: group.sort,
        ),
      );
      if (mounted) await _reloadItems();
    } catch (e) {
      if (mounted) _toast(userError(e, stringsOf(context)));
    }
  }

  Future<void> _deleteGroup(BudgetGroupDto group) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(stringsOf(ctx).budgetGroupDelete),
        content: Text(stringsOf(ctx).budgetGroupDeleteConfirm(group.name)),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(stringsOf(ctx).cancel),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(stringsOf(ctx).delete),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    try {
      await deleteBudgetGroup(id: group.id);
      if (mounted) await _reloadItems();
    } catch (e) {
      if (mounted) _toast(userError(e, stringsOf(context)));
    }
  }

  Future<void> _deleteItem(BudgetItemRow row) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(stringsOf(ctx).confirmDelete),
        content: Text(row.item.name),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(stringsOf(ctx).cancel),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(stringsOf(ctx).delete),
          ),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await deleteBudgetItem(id: row.item.id);
      if (mounted) await _reloadItems();
    } catch (e) {
      if (mounted) _toast(userError(e, stringsOf(context)));
    }
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  /// 新建 / 编辑预算 Sheet；保存成功返回 true。
  Future<void> _openForm([BudgetRowDto? edit, int initialKind = 0]) async {
    final snapshot = _snapshot;
    if (snapshot == null) return;
    final saved = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Tokens.transparent,
      barrierColor: Tokens.scrim,
      showDragHandle: false,
      sheetAnimationStyle: const AnimationStyle(
        duration: Tokens.sheetDuration,
        curve: Tokens.pageCurve,
      ),
      builder: (_) => _BudgetFormSheet(
        edit: edit,
        initialKind: initialKind,
        monthStartMs: snapshot.monthStartMs,
        monthText: snapshot.page.month,
        groups: snapshot.page.groups,
        categories: snapshot.page.categories,
      ),
    );
    if (saved == true && mounted) await _reload();
  }

  /// 进入预算详情页（编辑/删除后回来重载列表）。
  Future<void> _openDetail(BudgetRowDto row) async {
    final snapshot = _snapshot;
    if (snapshot == null) return;
    await Navigator.of(context).push<bool>(
      MaterialPageRoute<bool>(
        builder: (_) => _BudgetDetailPage(
          budgetId: row.id.toInt(),
          monthStartMs: snapshot.monthStartMs,
        ),
      ),
    );
    if (mounted) await _reload();
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final snapshot = _snapshot;
    return Scaffold(
      appBar: AppBar(
        title: Text(s.budgetsTitle),
        actions: <Widget>[
          if (snapshot != null && _tab == 0)
            Padding(
              padding: const EdgeInsets.only(right: Tokens.s8),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  IconButton(
                    key: const ValueKey<String>('budgets-prev-month'),
                    tooltip: s.budgetPrevMonth,
                    icon: const Icon(Icons.chevron_left),
                    onPressed: () => _shiftMonth(-1),
                  ),
                  Text(
                    snapshot.page.month,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
                  IconButton(
                    key: const ValueKey<String>('budgets-next-month'),
                    tooltip: s.budgetNextMonth,
                    icon: const Icon(Icons.chevron_right),
                    onPressed: () => _shiftMonth(1),
                  ),
                ],
              ),
            ),
        ],
      ),
      floatingActionButton: snapshot == null
          ? null
          : FloatingActionButton.extended(
              onPressed: _tab == 0 ? () => _openForm() : () => _openItemForm(),
              icon: const Icon(Icons.add),
              label: Text(_tab == 0 ? s.newBudget : s.newBudgetItem),
            ),
      body: Column(
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(
              Tokens.s16,
              Tokens.s12,
              Tokens.s16,
              Tokens.s4,
            ),
            child: PillTabs(
              items: <String>[s.budgetPeriodMonth, s.budgetItemPeriodic],
              selectedIndex: _tab,
              onChanged: (i) => _switchTab(i),
            ),
          ),
          Expanded(
            child: ResponsiveBody(
              child: _tab == 0
                  ? (_error != null
                        ? _errorBody(s)
                        : snapshot == null
                        ? const Center(child: CircularProgressIndicator())
                        : RefreshIndicator(
                            onRefresh: _reload,
                            child: BudgetsView(
                              page: snapshot.page,
                              monthStartMs: snapshot.monthStartMs,
                              monthEndMs: snapshot.monthEndMs,
                              onSetBudget: () => _openForm(),
                              onEditTotal: (row) => _openForm(row),
                              onAddCategory: () => _openForm(null, 1),
                              onOpenRow: _openDetail,
                            ),
                          ))
                  : (_itemsError != null
                        ? _errorBodyItems(s)
                        : _items == null
                        ? const Center(child: CircularProgressIndicator())
                        : RefreshIndicator(
                            onRefresh: _reloadItems,
                            child: BudgetItemsView(
                              snapshot: _items!,
                              onAdd: () => _openItemForm(),
                              onEdit: (row) => _openItemForm(edit: row.item),
                              onDelete: _deleteItem,
                              onTransfer: _openTransfer,
                              onAddGroup: _addGroup,
                              onEditGroup: _editGroup,
                              onDeleteGroup: _deleteGroup,
                            ),
                          )),
            ),
          ),
        ],
      ),
    );
  }

  Widget _errorBodyItems(RstarStrings s) => Center(
    child: Padding(
      padding: const EdgeInsets.all(Tokens.s24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Text('${s.loadFailed}: $_itemsError', textAlign: TextAlign.center),
          const SizedBox(height: Tokens.s12),
          FilledButton(onPressed: _reloadItems, child: Text(s.retry)),
        ],
      ),
    ),
  );

  /// 加载失败态（错误 + 重试）。
  Widget _errorBody(RstarStrings s) => Center(
    child: Padding(
      padding: const EdgeInsets.all(Tokens.s24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Text('${s.loadFailed}: $_error', textAlign: TextAlign.center),
          const SizedBox(height: Tokens.s12),
          FilledButton(onPressed: _reload, child: Text(s.retry)),
        ],
      ),
    ),
  );
}

/// 预算页展示层：剩余 Hero、三列统计、进度条与分类预算行。
///
/// 只渲染传入的 [page]，不读 bridge、不重算金额口径。
class BudgetsView extends StatelessWidget {
  /// 创建预算展示层。
  const BudgetsView({
    super.key,
    required this.page,
    required this.monthStartMs,
    required this.monthEndMs,
    required this.onSetBudget,
    required this.onEditTotal,
    required this.onAddCategory,
    required this.onOpenRow,
    this.now,
  });

  /// Rust 预算页数据。
  final BudgetsPageDto page;

  /// 账单月窗口起点。
  final int monthStartMs;

  /// 账单月窗口终点（不含）。
  final int monthEndMs;

  /// 「设置预算」真实动作（打开新建表单）。
  final VoidCallback onSetBudget;

  /// 编辑总预算（打开总预算行的编辑表单）。
  final ValueChanged<BudgetRowDto> onEditTotal;

  /// 添加分类预算（打开一级分类预算表单）。
  final VoidCallback onAddCategory;

  /// 打开预算详情。
  final ValueChanged<BudgetRowDto> onOpenRow;

  /// 当前时间（测试注入固定值；null = 系统时间）。
  final DateTime? now;

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final totalRow = budgetTotalRow(page);
    final categories = budgetCategoryRows(page);
    final progress = budgetWindowProgress(
      startMs: monthStartMs,
      endMs: monthEndMs,
      now: now ?? DateTime.now(),
    );
    final rowsSection = <Widget>[
      SectionHeader(
        s.budgetCategorySection,
        padding: const EdgeInsets.fromLTRB(
          Tokens.s4,
          Tokens.s12,
          Tokens.s4,
          Tokens.s8,
        ),
      ),
      if (categories.isEmpty)
        _noCategoryCard(context, s)
      else
        for (final row in categories)
          Padding(
            padding: const EdgeInsets.only(bottom: Tokens.s12),
            child: _categoryRow(context, s, row, progress),
          ),
    ];

    return ListView(
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(
        Tokens.s16,
        Tokens.s12,
        Tokens.s16,
        Tokens.s32 * 2,
      ),
      children: <Widget>[
        if (page.hasTotalBudget)
          _heroCard(context, s, progress, totalRow)
        else
          _noTotalCard(context, s),
        ...rowsSection,
      ],
    );
  }

  /// 剩余 Hero：剩余大数 + 超支文字 + 三列（总预算 / 已支出 / 日均可用）+
  /// 6dp 进度条（带「今天」刻度）+ 账期与剩余日均。
  Widget _heroCard(
    BuildContext context,
    RstarStrings s,
    BudgetWindowProgress progress,
    BudgetRowDto? totalRow,
  ) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final total = page.totalLimitCents.toInt();
    final spent = page.monthSpentCents.toInt();
    final remaining = total - spent;
    final overspent = total > 0 && spent > total;
    // 超支时没有「可用」额度：三列显示 0，超支事实由上方文字承担（不隐藏）。
    final perDay = remaining > 0 ? remaining ~/ progress.daysLeft : 0;
    final riskColor = overspent ? scheme.error : scheme.onSurface;

    return AppCard(
      key: budgetsHeroCardKey,
      // 整卡进入总预算详情（编辑 / 删除 / 报表），右上按钮直达编辑。
      onTap: totalRow == null ? null : () => onOpenRow(totalRow),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  s.budgetBalanceTitle,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
              if (totalRow != null)
                TextButton(
                  style: TextButton.styleFrom(
                    minimumSize: const Size(0, Tokens.touchTarget),
                    padding: const EdgeInsets.symmetric(horizontal: Tokens.s8),
                  ),
                  onPressed: () => onEditTotal(totalRow),
                  child: Text(s.edit),
                ),
            ],
          ),
          const SizedBox(height: Tokens.s4),
          Align(
            alignment: Alignment.centerLeft,
            child: FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: MoneyText(
                remaining,
                size: MoneySize.display,
                kind: overspent ? MoneyKind.expense : MoneyKind.neutral,
                color: riskColor,
              ),
            ),
          ),
          if (overspent) ...<Widget>[
            const SizedBox(height: Tokens.s4),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Icon(
                  Icons.error_outline,
                  size: Tokens.iconSm,
                  color: scheme.error,
                ),
                const SizedBox(width: Tokens.s4),
                Expanded(
                  child: Text(
                    '${s.budgetOverspentBy} ${moneyTextOf((-remaining).toInt(), currency: CurrencyScope.maybeCurrencyOf(context))}',
                    style: TextStyle(
                      fontSize: Tokens.fontLabel,
                      color: scheme.error,
                    ),
                  ),
                ),
              ],
            ),
          ],
          const SizedBox(height: Tokens.s16),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Expanded(child: _stat(context, s.budgetTotal, total)),
              const SizedBox(width: Tokens.s8),
              Expanded(child: _stat(context, s.budgetSpentColumn, spent)),
              const SizedBox(width: Tokens.s8),
              Expanded(child: _stat(context, s.budgetDailyAvailable, perDay)),
            ],
          ),
          const SizedBox(height: Tokens.s16),
          BudgetProgressBar(
            usedCents: spent,
            totalCents: total,
            markerLabel: s.todayMarker,
            markerRatio: progress.todayRatio,
          ),
          const SizedBox(height: Tokens.s8),
          LayoutBuilder(
            builder: (BuildContext context, BoxConstraints constraints) {
              final captionStyle = TextStyle(
                fontSize: Tokens.fontCaption,
                color: scheme.onSurfaceVariant,
              );
              return Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      '${s.budgetPeriodLabel} '
                      '${budgetPeriodText(monthStartMs, monthEndMs)}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: captionStyle,
                    ),
                  ),
                  const SizedBox(width: Tokens.s8),
                  ConstrainedBox(
                    constraints: BoxConstraints(
                      maxWidth: constraints.maxWidth * 0.55,
                    ),
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerRight,
                      child: Text(
                        s.budgetDaysLeft(progress.daysLeft),
                        maxLines: 1,
                        style: captionStyle,
                      ),
                    ),
                  ),
                ],
              );
            },
          ),
        ],
      ),
    );
  }

  /// 三列中的一格：标签 + 金额（窄屏 / 大字号按宽度缩放，不横向溢出）。
  Widget _stat(BuildContext context, String label, int cents) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: <Widget>[
        Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          textAlign: TextAlign.center,
          style: TextStyle(
            fontSize: Tokens.fontCaption,
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: Tokens.s4),
        FittedBox(
          fit: BoxFit.scaleDown,
          child: MoneyText(
            cents,
            size: MoneySize.title,
            textAlign: TextAlign.center,
          ),
        ),
      ],
    );
  }

  /// 无总预算：显示事实（本月已支出）+ 真实「设置预算」动作。
  Widget _noTotalCard(BuildContext context, RstarStrings s) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return AppCard(
      key: budgetsEmptyCardKey,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Icon(
            Icons.savings_outlined,
            size: Tokens.avatarLg,
            color: scheme.outline,
          ),
          const SizedBox(height: Tokens.s12),
          Text(
            s.budgetNoTotalYet,
            textAlign: TextAlign.center,
            style: theme.textTheme.titleMedium,
          ),
          const SizedBox(height: Tokens.s4),
          Text(
            s.noBudget,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: Tokens.fontLabel,
              color: scheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: Tokens.s12),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: <Widget>[
              Text(
                '${s.budgetSpentColumn} ',
                style: TextStyle(
                  fontSize: Tokens.fontLabel,
                  color: scheme.onSurfaceVariant,
                ),
              ),
              MoneyText(
                page.monthSpentCents,
                size: MoneySize.title,
                kind: MoneyKind.neutral,
              ),
            ],
          ),
          const SizedBox(height: Tokens.s16),
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              key: budgetsSetBudgetKey,
              onPressed: onSetBudget,
              icon: const Icon(Icons.add, size: Tokens.iconMd),
              label: Text(s.budgetSetAction),
            ),
          ),
        ],
      ),
    );
  }

  /// 分类预算行：名称 + 账期 + 剩余；进度条含「今天」刻度；已花 / 总额 + 剩余日均。
  Widget _categoryRow(
    BuildContext context,
    RstarStrings s,
    BudgetRowDto row,
    BudgetWindowProgress progress,
  ) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final perDay = row.remainingCents > 0
        ? row.remainingCents ~/ progress.daysLeft
        : 0;
    final name = _rowName(row, s);
    return AppCard(
      key: budgetRowKey(row.id.toInt()),
      onTap: () => onOpenRow(row),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          LayoutBuilder(
            builder: (BuildContext context, BoxConstraints constraints) {
              return Row(
                children: <Widget>[
                  CategoryAvatar(
                    icon: Icons.pie_chart_outline,
                    color: scheme.onSurfaceVariant,
                  ),
                  const SizedBox(width: Tokens.s12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(
                          name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.titleMedium,
                        ),
                        const SizedBox(height: Tokens.s4),
                        Text(
                          budgetPeriodText(monthStartMs, monthEndMs),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: Tokens.fontCaption,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: Tokens.s8),
                  ConstrainedBox(
                    constraints: BoxConstraints(
                      maxWidth: constraints.maxWidth * 0.45,
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: <Widget>[
                        Text(
                          row.overspent ? s.budgetOverspent : s.budgetRemaining,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: Tokens.fontCaption,
                            color: row.overspent
                                ? scheme.error
                                : scheme.onSurfaceVariant,
                          ),
                        ),
                        const SizedBox(height: Tokens.s4),
                        FittedBox(
                          fit: BoxFit.scaleDown,
                          alignment: Alignment.centerRight,
                          child: MoneyText(
                            row.remainingCents,
                            size: MoneySize.title,
                            kind: row.overspent
                                ? MoneyKind.expense
                                : MoneyKind.neutral,
                            color: row.overspent ? scheme.error : null,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              );
            },
          ),
          const SizedBox(height: Tokens.s12),
          BudgetProgressBar(
            usedCents: row.spentCents,
            totalCents: row.limitCents,
            markerLabel: s.todayMarker,
            markerRatio: progress.todayRatio,
          ),
          const SizedBox(height: Tokens.s8),
          // 两级信息行：金额在窄屏按宽度缩放（FittedBox），不截断也不横向溢出。
          Row(
            children: <Widget>[
              Flexible(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: MoneyText(row.spentCents, size: MoneySize.label),
                ),
              ),
              Text(
                ' / ',
                style: TextStyle(
                  fontSize: Tokens.fontCaption,
                  color: scheme.onSurfaceVariant,
                ),
              ),
              Flexible(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: MoneyText(row.limitCents, size: MoneySize.label),
                ),
              ),
              const SizedBox(width: Tokens.s8),
              Flexible(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: Text(
                    '${s.budgetRemainingPerDay} ',
                    style: TextStyle(
                      fontSize: Tokens.fontCaption,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ),
              Flexible(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: MoneyText(perDay, size: MoneySize.label),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// 没有分类预算时的真实入口行。
  Widget _noCategoryCard(BuildContext context, RstarStrings s) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return AppCard(
      key: budgetsNoCategoryCardKey,
      onTap: onAddCategory,
      child: LayoutBuilder(
        builder: (BuildContext context, BoxConstraints constraints) {
          return Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  s.budgetNoCategory,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: Tokens.fontBody,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
              const SizedBox(width: Tokens.s8),
              ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: constraints.maxWidth * 0.55,
                ),
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerRight,
                  child: Text(
                    s.budgetAddCategory,
                    maxLines: 1,
                    style: TextStyle(
                      fontSize: Tokens.fontLabel,
                      color: scheme.primary,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: Tokens.s4),
              Icon(
                Icons.chevron_right,
                size: Tokens.iconSm,
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ],
          );
        },
      ),
    );
  }

  /// 预算行名（引用失效时按档位兜底，同旧 UI）。
  String _rowName(BudgetRowDto row, RstarStrings s) {
    if (row.name.isNotEmpty) return row.name;
    return switch (row.kind) {
      1 => s.groupLabel,
      2 => s.categoryLabel,
      _ => s.budgetTotal,
    };
  }
}

/// 预算组新建/编辑弹窗（controller 生命周期随 State，退场后安全释放）。
class _BudgetGroupNameDialog extends StatefulWidget {
  const _BudgetGroupNameDialog({required this.title, this.initialName = ''});

  final String title;
  final String initialName;

  @override
  State<_BudgetGroupNameDialog> createState() => _BudgetGroupNameDialogState();
}

class _BudgetGroupNameDialogState extends State<_BudgetGroupNameDialog> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.initialName,
  );
  String? _error;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final name = _controller.text.trim();
    if (name.isEmpty) {
      setState(() => _error = stringsOf(context).budgetGroupNameRequired);
      return;
    }
    Navigator.of(context).pop(name);
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    return AlertDialog(
      title: Text(widget.title),
      content: TextField(
        controller: _controller,
        autofocus: true,
        textInputAction: TextInputAction.done,
        onSubmitted: (_) => _submit(),
        onChanged: (_) {
          if (_error != null) setState(() => _error = null);
        },
        decoration: InputDecoration(labelText: s.budgetName, errorText: _error),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(s.cancel),
        ),
        FilledButton(onPressed: _submit, child: Text(s.save)),
      ],
    );
  }
}

/// 供测试验证月度预算详情缺失态与表单行为（避免复制生产组件）。
@visibleForTesting
Widget buildBudgetDetailPageForTest({
  required int budgetId,
  required int monthStartMs,
  required Future<BudgetsSnapshot> Function() loadSnapshot,
}) => _BudgetDetailPage(
  budgetId: budgetId,
  monthStartMs: monthStartMs,
  loadSnapshot: loadSnapshot,
);

/// 供测试验证月度预算表单（紧凑键盘 / 内联报错 / 非法输入保留）。
@visibleForTesting
Widget buildBudgetFormSheetForTest({
  BudgetRowDto? edit,
  int initialKind = 0,
  required int monthStartMs,
  required String monthText,
  required List<CategoryGroupDto> groups,
  required List<CategoryDto> categories,
}) => _BudgetFormSheet(
  edit: edit,
  initialKind: initialKind,
  monthStartMs: monthStartMs,
  monthText: monthText,
  groups: groups,
  categories: categories,
);

/// 预算详情页：剩余大数 / 今日额度 / 进度条含今天刻度 / 编辑·报表 / 总预算·已支出。
class _BudgetDetailPage extends StatefulWidget {
  const _BudgetDetailPage({
    required this.budgetId,
    required this.monthStartMs,
    this.loadSnapshot,
  });

  /// 预算 id（软删后行消失）。
  final int budgetId;

  /// 所属账单月窗口起点。
  final int monthStartMs;

  /// 测试注入加载器（null = 走 bridge）。
  final BudgetsLoader? loadSnapshot;

  @override
  State<_BudgetDetailPage> createState() => _BudgetDetailPageState();
}

class _BudgetDetailPageState extends State<_BudgetDetailPage> {
  BudgetRowDto? _row;
  BudgetsPageDto? _page;
  int? _startMs;
  int? _endMs;
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  /// 重新取当月预算并按 id 定位本行（编辑后立即刷新大数/进度）。
  Future<void> _reload() async {
    if (mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final loader = widget.loadSnapshot;
      final BudgetsPageDto page;
      final int startMs;
      final int endMs;
      if (loader != null) {
        final snap = await loader();
        page = snap.page;
        startMs = snap.monthStartMs;
        endMs = snap.monthEndMs;
      } else {
        final info = await ensureDb();
        final window = CalendarWindows.billingMonthAt(
          widget.monthStartMs,
          info.monthStart,
        );
        page = await listBudgetsWindow(
          bookId: info.bookId,
          monthStartMs: window.startMs,
          monthEndMs: window.endMs,
          monthText: CalendarWindows.monthLabel(window),
        );
        startMs = window.startMs;
        endMs = window.endMs;
      }
      final row = page.rows.where((r) => r.id.toInt() == widget.budgetId);
      if (!mounted) return;
      setState(() {
        _page = page;
        _startMs = startMs;
        _endMs = endMs;
        _row = row.isEmpty ? null : row.first;
        _error = null;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      final s = stringsOf(context);
      setState(() {
        _error = userError(e, s, fallback: s.budgetLoadFailed);
        _row = null;
        _loading = false;
      });
    }
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  /// 编辑本预算（保存后重载详情）。
  Future<void> _edit() async {
    final row = _row;
    final page = _page;
    final start = _startMs;
    if (row == null || page == null || start == null) return;
    final saved = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Tokens.transparent,
      barrierColor: Tokens.scrim,
      showDragHandle: false,
      sheetAnimationStyle: const AnimationStyle(
        duration: Tokens.sheetDuration,
        curve: Tokens.pageCurve,
      ),
      builder: (_) => _BudgetFormSheet(
        edit: row,
        monthStartMs: start,
        monthText: page.month,
        groups: page.groups,
        categories: page.categories,
      ),
    );
    if (saved == true && mounted) await _reload();
  }

  /// 删除本预算（确认后软删 → 返回列表页）。
  Future<void> _delete() async {
    final s = stringsOf(context);
    final row = _row;
    if (row == null) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(s.delete),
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
    if (confirmed != true) return;
    try {
      await softDeleteBudget(id: row.id);
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (e) {
      _toast(userError(e, s, fallback: s.msgDeleteFailed));
    }
  }

  /// 转到报表 Tab（报表维度页签默认月视图）。
  void _openReport() => Navigator.of(context).pushNamed('/charts');

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final row = _row;
    return Scaffold(
      appBar: AppBar(
        title: Text(row == null ? s.budgetsTitle : s.monthBudget),
        actions: <Widget>[
          if (row != null)
            IconButton(
              icon: const Icon(Icons.delete_outline),
              tooltip: s.delete,
              onPressed: _delete,
            ),
        ],
      ),
      body: ResponsiveBody(
        child: _loading
            ? const Center(child: CircularProgressIndicator())
            : _error != null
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
            : row == null
            ? EmptyState(
                message: s.budgetLoadFailed,
                action: FilledButton(
                  onPressed: () => Navigator.of(context).maybePop(),
                  child: Text(s.backToPrev),
                ),
              )
            : RefreshIndicator(
                onRefresh: _reload,
                child: ListView(
                  physics: const AlwaysScrollableScrollPhysics(),
                  padding: const EdgeInsets.fromLTRB(
                    Tokens.s16,
                    Tokens.s12,
                    Tokens.s16,
                    Tokens.s32,
                  ),
                  children: <Widget>[
                    _summaryCard(row, s),
                    const SizedBox(height: Tokens.s12),
                    _doubleCards(row, s),
                    const SizedBox(height: Tokens.s32),
                  ],
                ),
              ),
      ),
    );
  }

  /// 主卡：周期区间 + 预算剩余大数 + 今日额度 + 剩余% + 进度条（含今天刻度）+ 两按钮。
  Widget _summaryCard(BudgetRowDto row, RstarStrings s) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final progress = budgetWindowProgress(
      startMs: _startMs ?? 0,
      endMs: _endMs ?? 0,
      now: DateTime.now(),
    );
    final perDay = row.remainingCents > 0
        ? row.remainingCents ~/ progress.daysLeft
        : 0;
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Text(
            budgetPeriodText(_startMs ?? 0, _endMs ?? 0),
            style: theme.textTheme.bodyMedium?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: Tokens.s16),
          Center(
            child: Text(
              s.budgetBalanceTitle,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
          const SizedBox(height: Tokens.s4),
          Center(
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: MoneyText(
                row.remainingCents,
                size: MoneySize.display,
                kind: row.overspent ? MoneyKind.expense : MoneyKind.neutral,
                color: row.overspent ? scheme.error : null,
              ),
            ),
          ),
          if (row.overspent) ...<Widget>[
            const SizedBox(height: Tokens.s4),
            Center(
              child: Text(
                '${s.budgetOverspentBy} '
                '${moneyTextOf(-row.remainingCents.toInt(), currency: CurrencyScope.maybeCurrencyOf(context))}',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: Tokens.fontLabel,
                  color: scheme.error,
                ),
              ),
            ),
          ],
          const SizedBox(height: Tokens.s8),
          // 今日额度（Rust 未提供官方口径 → 展示层按剩余/剩余天数推导，见文件头）。
          Center(
            child: Text(
              '${s.budgetTodayQuota} ${moneyTextOf(perDay, currency: CurrencyScope.maybeCurrencyOf(context))}',
              style: theme.textTheme.bodyMedium?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
          const SizedBox(height: Tokens.s12),
          Align(
            alignment: Alignment.centerRight,
            child: Text(
              s.budgetRemainPercent(
                _remainPercent(
                  row.remainingCents.toInt(),
                  row.limitCents.toInt(),
                ),
              ),
              style: TextStyle(
                fontSize: Tokens.fontCaption,
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
          const SizedBox(height: Tokens.s4),
          BudgetProgressBar(
            usedCents: row.spentCents,
            totalCents: row.limitCents,
            markerLabel: s.todayMarker,
            markerRatio: progress.todayRatio,
          ),
          const SizedBox(height: Tokens.s24),
          Row(
            children: <Widget>[
              Expanded(
                child: _actionButton(
                  icon: Icons.edit_outlined,
                  label: s.edit,
                  onPressed: _edit,
                ),
              ),
              const SizedBox(width: Tokens.s8),
              Expanded(
                child: _actionButton(
                  icon: Icons.donut_small_outlined,
                  label: s.budgetReport,
                  onPressed: _openReport,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// 两个等宽描边按钮（编辑 / 报表，高 48dp 关键操作档）。
  Widget _actionButton({
    required IconData icon,
    required String label,
    required VoidCallback onPressed,
  }) => OutlinedButton.icon(
    style: OutlinedButton.styleFrom(
      minimumSize: const Size(0, Tokens.actionMin),
      padding: const EdgeInsets.symmetric(horizontal: Tokens.s8),
    ),
    onPressed: onPressed,
    icon: Icon(icon, size: Tokens.iconSm),
    label: Text(
      label,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: const TextStyle(fontSize: Tokens.fontLabel),
    ),
  );

  /// 总预算 / 已支出双卡（各含日均）。
  Widget _doubleCards(BudgetRowDto row, RstarStrings s) {
    final progress = budgetWindowProgress(
      startMs: _startMs ?? 0,
      endMs: _endMs ?? 0,
      now: DateTime.now(),
    );
    final limitPerDay = row.limitCents ~/ progress.totalDays;
    final spentPerDay = row.spentCents ~/ progress.elapsedDays;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Expanded(
          child: _statCard(
            s.budgetTotal,
            row.limitCents.toInt(),
            limitPerDay,
            s,
          ),
        ),
        const SizedBox(width: Tokens.s12),
        Expanded(
          child: _statCard(
            s.budgetSpent,
            row.spentCents.toInt(),
            spentPerDay,
            s,
          ),
        ),
      ],
    );
  }

  /// 单张统计卡：标签 + 金额 + 日均。
  Widget _statCard(String label, int cents, int perDayCents, RstarStrings s) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: <Widget>[
          Text(
            label,
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: Tokens.s8),
          FittedBox(
            fit: BoxFit.scaleDown,
            child: MoneyText(
              cents,
              size: MoneySize.title,
              textAlign: TextAlign.center,
            ),
          ),
          const SizedBox(height: Tokens.s4),
          Text(
            '${s.budgetDailyAvg} ${moneyTextOf(perDayCents, currency: CurrencyScope.maybeCurrencyOf(context))}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: Tokens.fontCaption,
              color: scheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}

/// 剩余百分比（两位小数；`formatCents` 复用为「两位小数格式化」）。
String _remainPercent(int remainingCents, int limitCents) {
  if (limitCents <= 0) return formatCents(0); // currency-ui-allow: 百分比数值格式化
  final value = (remainingCents * 10000) ~/ limitCents;
  return formatCents(value); // currency-ui-allow: 百分比数值格式化
}

/// 新建/编辑预算表单（PickerSheet 内容；IME 避让由 PickerSheet 提供）。
class _BudgetFormSheet extends StatefulWidget {
  const _BudgetFormSheet({
    this.edit,
    this.initialKind = 0,
    required this.monthStartMs,
    required this.monthText,
    required this.groups,
    required this.categories,
  });

  /// 编辑目标（null = 新建）。
  final BudgetRowDto? edit;

  /// 新建时的初始档位（0 总 / 1 一级 / 2 二级）。
  final int initialKind;

  /// 预算挂靠的账单月窗口起点。
  final int monthStartMs;

  /// 预算月份标签 `YYYY-MM`（本地账单月）。
  final String monthText;

  /// 支出一级分类。
  final List<CategoryGroupDto> groups;

  /// 支出二级分类（含 groupId 供联动过滤）。
  final List<CategoryDto> categories;

  @override
  State<_BudgetFormSheet> createState() => _BudgetFormSheetState();
}

class _BudgetFormSheetState extends State<_BudgetFormSheet> {
  /// 绑定档位（0 总 / 1 一级 / 2 二级）。
  int _kind = 0;

  /// 限额（分；AmountInput 状态机，无浮点；按当前币种小数位初始化）。
  late final AmountInput _amount;
  bool _amountReady = false;

  int get _decimals => CurrencyScope.maybeCurrencyOf(context)?.decimals ?? 2;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_amountReady) return;
    _amountReady = true;
    final d = _decimals;
    _amount = AmountInput(decimals: d);
    final e = widget.edit;
    if (e != null) {
      prefillCents(_amount, e.limitCents.toInt(), decimals: d);
    }
  }

  /// 绑定的一级 / 二级分类 id（0 = 未选）。
  int _groupId = 0;
  int _categoryId = 0;

  bool _saving = false;
  bool _showPad = false;
  String? _error;

  bool get _isEdit => widget.edit != null;

  @override
  void initState() {
    super.initState();
    final e = widget.edit;
    if (e != null) {
      _kind = e.kind.toInt().clamp(0, 2);
      _groupId = e.classGroupId.toInt();
      _categoryId = e.classCategoryId.toInt();
    } else {
      _kind = widget.initialKind.clamp(0, 2);
    }
  }

  /// 二级分类候选（选了一级组时按组过滤，未选组时列全部）。
  List<CategoryDto> get _cats => _groupId == 0
      ? widget.categories
      : widget.categories.where((c) => c.groupId == _groupId).toList();

  Future<void> _save() async {
    final s = stringsOf(context);
    final limit = _amount.cents;
    if (limit <= 0) {
      setState(() => _error = s.budgetAmountMustPositive);
      return;
    }
    if (_kind == 1 && _groupId <= 0) {
      setState(() => _error = s.msgSelectCategory);
      return;
    }
    if (_kind == 2 && _categoryId <= 0) {
      setState(() => _error = s.msgSelectCategory);
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final e = widget.edit;
      if (e != null) {
        await updateBudget(
          id: e.id,
          kind: _kind,
          limitCents: limit,
          classGroupId: _kind == 1 ? _groupId : 0,
          classCategoryId: _kind == 2 ? _categoryId : 0,
        );
      } else {
        await insertBudgetAt(
          bookId: (await ensureDb()).bookId,
          monthText: widget.monthText,
          kind: _kind,
          limitCents: limit,
          classGroupId: _kind == 1 ? _groupId : 0,
          classCategoryId: _kind == 2 ? _categoryId : 0,
        );
      }
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (err) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = userError(err, s, fallback: s.msgSaveFailed);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return PickerSheet(
      scrollable: false,
      title: _isEdit ? s.editBudget : s.newBudget,
      child: Column(
        children: <Widget>[
          Expanded(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(
                Tokens.s16,
                0,
                Tokens.s16,
                Tokens.s16,
              ),
              children: <Widget>[
                SectionHeader(
                  s.budgetBind,
                  padding: const EdgeInsets.fromLTRB(
                    Tokens.s4,
                    Tokens.s12,
                    Tokens.s4,
                    Tokens.s8,
                  ),
                ),
                AppCard(
                  padding: const EdgeInsets.symmetric(vertical: Tokens.s12),
                  child: PillTabs(
                    items: <String>[
                      s.budgetTotal,
                      s.groupLabel,
                      s.categoryLabel,
                    ],
                    selectedIndex: _kind,
                    onChanged: (index) => setState(() {
                      _kind = index;
                      _categoryId = 0;
                      _error = null;
                    }),
                  ),
                ),
                SectionHeader(s.budgetLimit),
                // 限额行（点击展开紧凑键盘，收起后仍可再次点开）
                AppCard(
                  padding: EdgeInsets.zero,
                  onTap: () => setState(() => _showPad = true),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(
                      minHeight: Tokens.rowHeight,
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: Tokens.s16,
                        vertical: Tokens.s8,
                      ),
                      child: Row(
                        children: <Widget>[
                          Expanded(
                            child: Text(
                              s.budgetLimit,
                              style: theme.textTheme.bodyMedium,
                            ),
                          ),
                          Text(
                            _amount.isEmpty
                                ? _amount.emptyDisplay
                                : _amount.display,
                            maxLines: 1,
                            style: TextStyle(
                              fontSize: Tokens.fontTitle,
                              fontWeight: FontWeight.w600,
                              color: scheme.primary,
                              fontFeatures: const <FontFeature>[
                                FontFeature.tabularFigures(),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                if (_kind == 1 || _kind == 2) ...<Widget>[
                  SectionHeader(s.groupLabel),
                  AppCard(
                    padding: const EdgeInsets.symmetric(vertical: Tokens.s12),
                    child: PillTabs(
                      items: <String>[for (final g in widget.groups) g.name],
                      selectedIndex: _groupPillIndex,
                      onChanged: (index) => setState(() {
                        _groupId = widget.groups[index].id.toInt();
                        _categoryId = 0;
                        _error = null;
                      }),
                    ),
                  ),
                ],
                if (_kind == 2) ...<Widget>[
                  SectionHeader(s.categoryLabel),
                  AppCard(
                    padding: const EdgeInsets.symmetric(vertical: Tokens.s12),
                    child: PillTabs(
                      items: <String>[for (final c in _cats) c.name],
                      selectedIndex: _categoryPillIndex,
                      onChanged: (index) => setState(() {
                        _categoryId = _cats[index].id.toInt();
                        _error = null;
                      }),
                    ),
                  ),
                ],
                if (_error != null) ...<Widget>[
                  const SizedBox(height: Tokens.s12),
                  Text(
                    _error!,
                    key: const ValueKey<String>('budget-form-error'),
                    style: TextStyle(
                      fontSize: Tokens.fontCaption,
                      color: scheme.error,
                    ),
                  ),
                ],
              ],
            ),
          ),
          if (_showPad)
            KeyPad(
              mode: KeyPadMode.compact,
              allowDecimal: _decimals == 2,
              onDigit: (d) {
                if (_amount.pushDigit(d)) {
                  setState(() => _error = null);
                }
              },
              onDot: () {
                if (_amount.pushDot()) {
                  setState(() => _error = null);
                }
              },
              onBackspace: () {
                if (_amount.pushBackspace()) {
                  setState(() => _error = null);
                }
              },
              onCollapse: () => setState(() => _showPad = false),
              againLabel: s.keyAgain,
              saveLabel: s.save,
              enabled: !_saving,
              onSave: _saving ? null : _save,
            ),
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(
                Tokens.s16,
                Tokens.s8,
                Tokens.s16,
                Tokens.s12,
              ),
              child: SizedBox(
                width: double.infinity,
                child: FilledButton(
                  key: const ValueKey<String>('budget-form-save'),
                  onPressed: _saving ? null : _save,
                  child: Text(s.save),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 一级组在 PillTabs 里的下标（-1 时组件内不会命中任何项，表现为未选）。
  int get _groupPillIndex =>
      widget.groups.indexWhere((g) => g.id.toInt() == _groupId);

  /// 二级分类在 PillTabs 里的下标。
  int get _categoryPillIndex =>
      _cats.indexWhere((c) => c.id.toInt() == _categoryId);
}
