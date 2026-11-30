// 明细列表页（WP-19 重写）：规格 `docs/ui-spec/05-spec-list-search.md` §1。
//
// 结构：
//   AppBar      ← 明细 …………… 🔍（/search）  🗓（月份选择）；批量态换成「全选 / 取消」
//   月份条      ‹ 2026-11 ›（点月份标题弹选择器）
//   Header 卡   收入 / 支出 / 结余 三列 StatTile + 「明细 … 排序：时间/金额」
//   日分组卡    DayGroupCard（日期头 + 收/支合计）+ DetailRow 行
//   空态        EmptyState「本月还没有记录」
//
// 纪律：
// - 窗口由 Dart `calendar.dart` 按本地时区算好，bridge 只按显式区间分组/合计；
// - 金额一律 int 分，支出红 / 收入绿（Tokens）；时间一律毫秒 UTC（ADR-8）；
// - 排序只在 Dart 侧做（不动 Rust，WP-19 任务书 §1）；
// - 视觉只用 design/tokens.dart 与 design/components/（页面内无颜色/圆角/字号字面量）。
library;

import 'package:material_ui/material_ui.dart';

import '../calendar.dart';
import '../db.dart';
import '../design/components/app_card.dart';
import '../design/components/category_avatar.dart';
import '../design/components/day_group_card.dart';
import '../design/components/detail_row.dart';
import '../design/components/empty_state.dart';
import '../design/components/money_text.dart';
import '../design/components/picker_sheet.dart';
import '../design/components/section_header.dart';
import '../design/components/stat_tile.dart';
import '../design/tokens.dart';
import '../format.dart';
import '../l10n.dart';
import '../rust/api.dart';
import '../theme_controller.dart';
import 'create/category_icon.dart';

/// 排序档（Dart 侧排序，默认时间倒序；金额档为大额在前）。
enum DetailSort {
  /// 时间倒序（默认，与原版一致）。
  time,

  /// 金额从大到小（仅在每个日分组内部重排，日分组本身仍按日期倒序）。
  amount,
}

/// 明细列表页。
class ListPage extends StatefulWidget {
  /// 创建明细列表页。
  const ListPage({super.key});

  @override
  State<ListPage> createState() => _ListPageState();
}

class _ListPageState extends State<ListPage> {
  /// 当前浏览账单月的锚点（null = 含今天的账单月）。
  int? _anchorMs;

  /// 月视图数据（bridge `day_groups` 一次取全）。
  MonthDetailDto? _month;

  /// 标签 id → 名称（`DetailDto` 只带 tag_ids，名称在一次 `list_tags` 里建表）。
  Map<int, String> _tagNames = const <int, String>{};

  /// 排序档。
  DetailSort _sort = DetailSort.time;

  /// 账单月起算日（1..=31，来自 `AppInfo.month_start`；只用于月份选择器算锚点）。
  int _monthStartDay = 1;

  /// 批量态（长按行进入；AppBar 显示 全选/取消）。
  bool _batch = false;

  /// 批量选中的明细 id。
  final Set<int> _selected = <int>{};

  /// 删除中（禁用批量工具栏按钮）。
  bool _busy = false;

  bool _loading = true;
  String? _error;

  /// 图表点击带入的过滤（0 = 不过滤；RP-32）。
  int _filterGroupId = 0;
  int _filterCategoryId = 0;

  /// 路由 arguments 只读一次（didChangeDependencies 可能多次触发）。
  bool _argsApplied = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_argsApplied) return;
    _argsApplied = true;
    final args = ModalRoute.of(context)?.settings.arguments;
    if (args is Map) {
      _filterGroupId = int.tryParse('${args['groupId'] ?? 0}') ?? 0;
      _filterCategoryId = int.tryParse('${args['categoryId'] ?? 0}') ?? 0;
      final startMs = int.tryParse('${args['startMs'] ?? 0}') ?? 0;
      if (startMs > 0) _anchorMs = startMs;
    }
    _reload();
  }

  /// 按图表点击的分类/组过滤月数据，并重算日/月合计（RP-32）。
  MonthDetailDto _filterMonth(MonthDetailDto month) {
    if (_filterGroupId <= 0 && _filterCategoryId <= 0) return month;
    var expense = 0;
    var income = 0;
    var transfer = 0;
    final days = <DayGroupDto>[];
    for (final group in month.days) {
      final rows = group.rows.where((row) {
        if (_filterCategoryId > 0) return row.categoryId == _filterCategoryId;
        return row.groupId == _filterGroupId;
      }).toList();
      if (rows.isEmpty) continue;
      var dayExpense = 0;
      var dayIncome = 0;
      for (final row in rows) {
        switch (row.detailType) {
          case 0:
            dayExpense += row.amountCents;
          case 1:
            dayIncome += row.amountCents;
          case 2:
            transfer += row.amountCents;
        }
      }
      expense += dayExpense;
      income += dayIncome;
      days.add(
        DayGroupDto(
          year: group.year,
          month: group.month,
          day: group.day,
          weekdayIndex: group.weekdayIndex,
          expenseCents: dayExpense,
          incomeCents: dayIncome,
          rows: rows,
        ),
      );
    }
    return MonthDetailDto(
      year: month.year,
      month: month.month,
      monthStartMs: month.monthStartMs,
      monthEndMs: month.monthEndMs,
      expenseCents: expense,
      incomeCents: income,
      transferCents: transfer,
      days: days,
    );
  }

  // ==========================================================================
  // 数据
  // ==========================================================================

  /// 加载当前锚点所在账单月（月窗口 / 日分组 / 月合计都在 Rust 侧算好）。
  Future<void> _reload() async {
    try {
      final info = await ensureDb();
      final now = DateTime.now();
      final anchor = _anchorMs ?? now.millisecondsSinceEpoch;
      final window = CalendarWindows.billingMonthAt(anchor, info.monthStart);
      final monthLocal = window.startLocal;
      final month = await dayGroupsWindow(
        bookId: info.bookId,
        startMs: window.startMs,
        endMs: window.endMs,
        year: monthLocal.year,
        month: monthLocal.month,
        utcOffsetMs: now.timeZoneOffset.inMilliseconds,
      );
      final tags = await listTags(bookId: info.bookId);
      final filtered = _filterMonth(month);
      if (!mounted) return;
      final alive = <int>{
        for (final group in filtered.days)
          for (final row in group.rows) row.id,
      };
      setState(() {
        _month = filtered;
        _monthStartDay = info.monthStart;
        _tagNames = <int, String>{for (final t in tags) t.id: t.name};
        _selected.retainWhere(alive.contains);
        _loading = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _month = null;
        _loading = false;
      });
    }
  }

  /// 上/下月导航（dir < 0 上一月，dir > 0 下一月）。
  ///
  /// 锚点口径沿用旧 UI：上一月 = 本月窗口起点 − 1ms，下一月 = 本月窗口终点
  /// （窗口左闭右开，故都落在相邻账单月内）。
  Future<void> _shiftMonth(int dir) async {
    final month = _month;
    if (month == null) return;
    _exitBatch();
    setState(() {
      _anchorMs = dir < 0 ? month.monthStartMs - 1 : month.monthEndMs;
    });
    await _reload();
  }

  /// 点月份标题：PickerSheet 选月（返回锚点毫秒）。
  Future<void> _pickMonth() async {
    final s = stringsOf(context);
    final anchor =
        _month?.monthStartMs ?? DateTime.now().millisecondsSinceEpoch;
    final initial = DateTime.fromMillisecondsSinceEpoch(anchor);
    final picked = await PickerSheet.show<int>(
      context: context,
      title: s.monthPickerTitle,
      child: _MonthPickerBody(
        initialYear: initial.year,
        initialMonth: initial.month,
        monthStartDay: _monthStartDay,
      ),
    );
    if (picked == null || !mounted) return;
    _exitBatch();
    setState(() => _anchorMs = picked);
    await _reload();
  }

  /// 点行 / 新建：进记一笔编辑页，返回 true（改过）则重载。
  Future<void> _openCreate([int? editId]) async {
    final saved = await Navigator.of(context)
        .pushNamed('/create', arguments: editId);
    if (saved == true && mounted) await _reload();
  }

  /// 顶栏 🔍：进全局搜索，返回后重载（搜索页里也能进编辑）。
  Future<void> _openSearch() async {
    await Navigator.of(context).pushNamed('/search');
    if (mounted) await _reload();
  }

  // ==========================================================================
  // 批量态
  // ==========================================================================

  /// 进入批量态并选中一笔（长按入口）。
  void _enterBatch(int id) {
    setState(() {
      _batch = true;
      _selected
        ..clear()
        ..add(id);
    });
  }

  /// 退出批量态并清空选择。
  void _exitBatch() {
    if (!_batch && _selected.isEmpty) return;
    setState(() {
      _batch = false;
      _selected.clear();
    });
  }

  /// 勾选 / 取消勾选一笔。
  void _toggleSelected(int id) {
    setState(() {
      if (!_selected.remove(id)) _selected.add(id);
    });
  }

  /// 全选 / 取消全选。
  void _toggleSelectAll() {
    final ids = <int>[
      for (final group in _month?.days ?? const <DayGroupDto>[])
        for (final row in group.rows) row.id,
    ];
    setState(() {
      if (_selected.length == ids.length) {
        _selected.clear();
      } else {
        _selected
          ..clear()
          ..addAll(ids);
      }
    });
  }

  /// 批量删除：弹窗确认（「删除后可在回收站找回」）→ 逐笔软删 → 重载。
  ///
  /// bridge 暂无 batch_delete（规格 §4），P0 逐笔调用 `soft_delete_detail`。
  Future<void> _deleteSelected() async {
    final s = stringsOf(context);
    final ids = _selected.toList();
    if (ids.isEmpty || _busy) return;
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
    if (confirmed != true || !mounted) return;
    setState(() => _busy = true);
    try {
      for (final id in ids) {
        await softDeleteDetail(id: id);
      }
      if (!mounted) return;
      setState(() {
        _busy = false;
        _batch = false;
        _selected.clear();
      });
      await _reload();
    } catch (e) {
      if (!mounted) return;
      setState(() => _busy = false);
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text('${s.msgDeleteFailed}: $e')));
      // 可能已删掉其中若干笔：重载以对齐真实数据（选择集在 _reload 里按存活行收敛）
      await _reload();
    }
  }

  // ==========================================================================
  // 构建
  // ==========================================================================

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    // 明细列表样式（WP-21c）：card / compact 由设置页写入 configs 并广播，
    // 这里监听快照实时重建（设置页改完返回即可见），不缓存样式。
    return ValueListenableBuilder<ThemeSettings>(
      valueListenable: ThemeController.instance.settings,
      builder: (BuildContext context, ThemeSettings settings, Widget? _) {
        final compact =
            settings.detailListStyle == ThemeController.detailStyleCompact;
        return Scaffold(
          appBar: AppBar(
            title: Text(s.detailsTitle),
            actions: _batch ? _batchActions(s) : _normalActions(s),
          ),
          floatingActionButton: _batch
              ? null
              : FloatingActionButton(
                  onPressed: _openCreate,
                  tooltip: s.fabAdd,
                  child: const Icon(Icons.add, size: Tokens.iconLg),
                ),
          bottomNavigationBar: _batch ? _batchBar(s) : null,
          body: _body(s, compact: compact),
        );
      },
    );
  }

  /// 常规态顶栏动作：🔍 搜索 + 🗓 月份选择。
  List<Widget> _normalActions(RstarStrings s) => <Widget>[
    IconButton(
      icon: const Icon(Icons.search),
      tooltip: s.globalSearch,
      onPressed: _openSearch,
    ),
    IconButton(
      icon: const Icon(Icons.calendar_month_outlined),
      tooltip: s.monthPickerTitle,
      onPressed: _pickMonth,
    ),
  ];

  /// 批量态顶栏动作：全选 / 取消。
  List<Widget> _batchActions(RstarStrings s) {
    final ids = <int>[
      for (final group in _month?.days ?? const <DayGroupDto>[])
        for (final row in group.rows) row.id,
    ];
    final allSelected = ids.isNotEmpty && _selected.length == ids.length;
    return <Widget>[
      TextButton(
        onPressed: ids.isEmpty ? null : _toggleSelectAll,
        child: Text(allSelected ? s.clear : s.selectAll),
      ),
      TextButton(onPressed: _exitBatch, child: Text(s.cancel)),
    ];
  }

  Widget _body(RstarStrings s, {required bool compact}) {
    if (_error != null) return _errorView(s);
    if (_loading) return const Center(child: CircularProgressIndicator());
    final month = _month;
    if (month == null) return const Center(child: CircularProgressIndicator());
    return RefreshIndicator(
      onRefresh: _reload,
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(
          Tokens.s8,
          Tokens.s8,
          Tokens.s8,
          Tokens.s32,
        ),
        children: <Widget>[
          _monthBar(s, month),
          const SizedBox(height: Tokens.s12),
          _headerCard(s, month),
          const SizedBox(height: Tokens.s12),
          if (month.days.isEmpty)
            AppCard(
              padding: const EdgeInsets.symmetric(vertical: Tokens.s32),
              child: EmptyState(message: s.emptyMonthDetails),
            )
          else
            for (final group in month.days) ...<Widget>[
              _dayCard(group, s, compact: compact),
              // 紧凑样式组间距也收一档（12 → 8）。
              SizedBox(height: compact ? Tokens.s8 : Tokens.s12),
            ],
          // 底部留白：FAB（56）+ 边距，避免压住最后一张卡
          const SizedBox(height: Tokens.fabSize + Tokens.s16),
        ],
      ),
    );
  }

  Widget _errorView(RstarStrings s) => Center(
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

  /// 月份条：‹ 2026-11 ›（点月份标题弹选择器）。
  Widget _monthBar(RstarStrings s, MonthDetailDto month) {
    final theme = Theme.of(context);
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: <Widget>[
        IconButton(
          icon: const Icon(Icons.chevron_left),
          tooltip: s.prevPeriod,
          onPressed: () => _shiftMonth(-1),
        ),
        InkWell(
          onTap: _pickMonth,
          borderRadius: Tokens.br8,
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: Tokens.s8,
              vertical: Tokens.s4,
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Text(
                  monthTitle(month.year, month.month),
                  style: theme.textTheme.titleLarge,
                ),
                const Icon(Icons.arrow_drop_down, size: Tokens.iconLg),
              ],
            ),
          ),
        ),
        IconButton(
          icon: const Icon(Icons.chevron_right),
          tooltip: s.nextPeriod,
          onPressed: () => _shiftMonth(1),
        ),
      ],
    );
  }

  /// Header 卡：三列统计（本月口径）+「明细 … 排序」。
  Widget _headerCard(RstarStrings s, MonthDetailDto month) {
    final balance = month.incomeCents - month.expenseCents;
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: StatTile(
                  label: s.monthIncome,
                  valueCents: month.incomeCents,
                  kind: MoneyKind.income,
                ),
              ),
              Expanded(
                child: StatTile(
                  label: s.monthExpense,
                  valueCents: month.expenseCents,
                  kind: MoneyKind.expense,
                ),
              ),
              Expanded(
                child: StatTile(
                  label: s.monthBalance,
                  valueCents: balance,
                  kind: balance < 0 ? MoneyKind.expense : MoneyKind.neutral,
                ),
              ),
            ],
          ),
          const SizedBox(height: Tokens.s8),
          SectionHeader(
            s.detailsTitle,
            padding: EdgeInsets.zero,
            trailing: _sortButton(s),
          ),
        ],
      ),
    );
  }

  /// 排序按钮：`排序：时间 ▾`（点击在 时间 / 金额 之间切换）。
  Widget _sortButton(RstarStrings s) {
    final label = _sort == DetailSort.time ? s.sortByTime : s.sortByAmount;
    return TextButton(
      onPressed: () => setState(() {
        _sort = _sort == DetailSort.time ? DetailSort.amount : DetailSort.time;
      }),
      style: TextButton.styleFrom(
        minimumSize: const Size(Tokens.touchMin, Tokens.touchMin),
        padding: const EdgeInsets.symmetric(horizontal: Tokens.s8),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Text(
            '${s.sortLabel}: $label',
            style: TextStyle(
              fontSize: Tokens.fontLabel,
              fontWeight: FontWeight.w500,
            ),
          ),
          const Icon(Icons.arrow_drop_down, size: Tokens.iconLg),
        ],
      ),
    );
  }

  /// 单个日分组卡（日期头 + 当日明细行；日期头点击回到本月顶部不做跳转）。
  ///
  /// [compact] 为 true 时交给 [DayGroupCard] 的紧凑样式（无卡片、无当日合计、行高降一档），
  /// 行本身仍复用 [DetailListRow]（与全局搜索页同一套渲染）。
  Widget _dayCard(DayGroupDto group, RstarStrings s, {required bool compact}) {
    return DayGroupCard(
      dateLabel:
          '${dayHeaderText(group.month, group.day)} '
          '${s.weekday(group.weekdayIndex)}',
      incomeCents: group.incomeCents,
      expenseCents: group.expenseCents,
      compact: compact,
      children: <Widget>[
        for (final detail in _sortedRows(group))
          DetailListRow(
            detail: detail,
            tagNames: _tagNamesOf(detail),
            selectable: _batch,
            selected: _selected.contains(detail.id),
            onSelectChanged: () => _toggleSelected(detail.id),
            onTap: _batch
                ? () => _toggleSelected(detail.id)
                : detailEditable(detail.detailType)
                ? () => _openCreate(detail.id)
                : null,
            onLongPress: _batch ? null : () => _enterBatch(detail.id),
            compact: compact,
          ),
      ],
    );
  }

  /// 分组内行排序（时间倒序 / 金额从大到小）。
  List<DetailDto> _sortedRows(DayGroupDto group) {
    final rows = List<DetailDto>.of(group.rows);
    switch (_sort) {
      case DetailSort.time:
        rows.sort((a, b) => b.timeMs.compareTo(a.timeMs));
      case DetailSort.amount:
        rows.sort((a, b) => b.amountCents.compareTo(a.amountCents));
    }
    return rows;
  }

  /// 取明细的标签名（未知 id 丢弃：标签可能已被删除）。
  ///
  /// `DetailDto.tagIds` 是 frb 的 `Int64List`（元素为 BigInt），转 int 后查表。
  List<String> _tagNamesOf(DetailDto detail) => <String>[
    for (final id in detail.tagIds)
      if (_tagNames[id.toInt()] != null) _tagNames[id.toInt()]!,
  ];

  /// 批量工具栏：已选 N 笔 · 合计 x.xx ｜ 删除。
  Widget _batchBar(RstarStrings s) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final total = <int>[
      for (final group in _month?.days ?? const <DayGroupDto>[])
        for (final row in group.rows)
          if (_selected.contains(row.id)) row.amountCents,
    ].fold<int>(0, (sum, cents) => sum + cents);
    return Material(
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
                child: Row(
                  children: <Widget>[
                    Text(
                      '${s.selectedSummary(_selected.length)} · '
                      '${s.totalLabel} ',
                      style: TextStyle(
                        fontSize: Tokens.fontLabel,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                    MoneyText(total, size: MoneySize.label),
                  ],
                ),
              ),
              TextButton.icon(
                onPressed: _selected.isEmpty || _busy ? null : _deleteSelected,
                style: TextButton.styleFrom(foregroundColor: scheme.error),
                icon: const Icon(Icons.delete_outline, size: Tokens.iconMd),
                label: Text(s.delete),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 明细行（明细列表 / 全局搜索共用）：分类圆标 + 三段式文字 + 状态标记。
///
/// 对齐规格 §1.1：
/// - 第一行：分类名 + 金额（支出红 `-x.xx` / 收入绿 `+x.xx`，等宽数字由 [MoneyText] 保证）；
/// - 第二行：`HH:mm · 商家（无商家退备注）· 账户名`——[DetailRow] 的副行只有单槽位，
///   账户名拼在同一行（原版是右对齐单列，组件不改的前提下取此折中）；
/// - 第三行：`#标签`（primary）+ 标记（待报销/已报销/退款/不计入收支）；
/// - 行尾：周期生成图标、图片张数角标；
/// - [selectable] 为 true 时行首出现 Checkbox（批量态）；
/// - [compact] 为 true 时行高降一档（明细页「紧凑」样式；搜索页默认卡片样式不变）。
class DetailListRow extends StatelessWidget {
  /// 创建明细行。
  const DetailListRow({
    super.key,
    required this.detail,
    this.tagNames = const <String>[],
    this.selectable = false,
    this.selected = false,
    this.onSelectChanged,
    this.onTap,
    this.onLongPress,
    this.compact = false,
  });

  /// 明细数据（bridge DTO，金额为分、时间为毫秒 UTC）。
  final DetailDto detail;

  /// 标签名（渲染成 `#标签`）。
  final List<String> tagNames;

  /// 是否显示勾选框（批量态）。
  final bool selectable;

  /// 是否已勾选。
  final bool selected;

  /// 勾选回调。
  final VoidCallback? onSelectChanged;

  /// 点击回调。
  final VoidCallback? onTap;

  /// 长按回调（进入批量态）。
  final VoidCallback? onLongPress;

  /// 紧凑行（「明细列表样式 = 紧凑」时为 true；仅影响行高，不影响内容）。
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final scheme = Theme.of(context).colorScheme;
    final kind = switch (detail.sign) {
      '-' => MoneyKind.expense,
      '+' => MoneyKind.income,
      _ => MoneyKind.neutral,
    };

    // 第二行：时间 · 商家（无商家退备注）· 账户
    final meta = <String>[localHhmm(detail.timeMs)];
    if (detail.shopName.isNotEmpty) {
      meta.add(detail.shopName);
    } else if (detail.remark.isNotEmpty) {
      meta.add(detail.remark);
    }
    if (detail.accountName.isNotEmpty) meta.add(accountText(detail));

    // 状态标记（原版 tv_bx / tv_refund / tv_include）
    final marks = <String>[
      if (detail.bxState == 1) s.bxPending,
      if (detail.bxState == 2) s.bxDone,
      if (detail.refundCents > 0) s.markRefund,
      if (!detail.includeInBudget) s.markExcludeBudget,
    ];

    final colorId = detail.categoryId != 0 ? detail.categoryId : detail.groupId;
    Widget avatar = CategoryAvatar(
      icon: categoryIconFor(detail.categoryName),
      color: Tokens.categoryColor(colorId),
      size: Tokens.avatarMd,
    );
    if (selectable) {
      avatar = Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Checkbox(
            value: selected,
            onChanged: onSelectChanged == null
                ? null
                : (_) => onSelectChanged!(),
            visualDensity: VisualDensity.compact,
            materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          const SizedBox(width: Tokens.s8),
          avatar,
        ],
      );
    }

    Widget row = DetailRow(
      avatar: avatar,
      title: detail.categoryName.isEmpty
          ? s.uncategorized
          : detail.categoryName,
      subtitle: meta.join(' · '),
      tags: tagNames,
      marks: marks,
      amountCents: detail.amountCents,
      amountKind: kind,
      signed: kind != MoneyKind.neutral,
      trailing: _trailing(s, scheme),
      // 原版 img_mask：不计入收支的明细整行置灰（借贷/系统行只靠 onTap=null 不可点）
      enabled: detail.includeInBudget,
      dense: compact,
      onTap: onTap,
    );

    if (onLongPress != null) {
      row = GestureDetector(
        behavior: HitTestBehavior.opaque,
        onLongPress: onLongPress,
        child: row,
      );
    }
    return row;
  }

  /// 行尾附加：周期生成图标 + 图片张数（原版 img_cycle / 图片缩略图）。
  Widget? _trailing(RstarStrings s, ColorScheme scheme) {
    final items = <Widget>[
      if (detail.photoCount > 0)
        Tooltip(
          message: s.photoBadge(detail.photoCount),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(
                Icons.image_outlined,
                size: Tokens.iconSm,
                color: scheme.onSurfaceVariant,
              ),
              const SizedBox(width: Tokens.s4),
              Text(
                '${detail.photoCount}',
                style: TextStyle(
                  fontSize: Tokens.fontCaption,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      if (detail.fromSrc == 3)
        Tooltip(
          message: s.markCycle,
          child: Icon(
            Icons.autorenew,
            size: Tokens.iconSm,
            color: scheme.primary,
          ),
        ),
    ];
    if (items.isEmpty) return null;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        for (var i = 0; i < items.length; i++) ...<Widget>[
          if (i > 0) const SizedBox(width: Tokens.s8),
          items[i],
        ],
      ],
    );
  }
}

/// 月份选择器主体：年份 ‹ › + 12 个月格（点即返回该月锚点毫秒）。
class _MonthPickerBody extends StatefulWidget {
  const _MonthPickerBody({
    required this.initialYear,
    required this.initialMonth,
    required this.monthStartDay,
  });

  final int initialYear;
  final int initialMonth;

  /// 账单月起算日（1..=31；锚点取该日中午，保证落在同一账单月窗口内）。
  final int monthStartDay;

  @override
  State<_MonthPickerBody> createState() => _MonthPickerBodyState();
}

class _MonthPickerBodyState extends State<_MonthPickerBody> {
  /// 月份格列数（4 列 × 3 行）。
  static const int _columns = 4;

  late int _year = widget.initialYear;

  /// 某年某账单月的锚点（毫秒 UTC）：取月起算日当天中午。
  ///
  /// 起算日 > 28 时退到 28（所有月份都有这一天），避免 `DateTime` 溢出到下个月；
  /// 窗口本身仍由 Rust 按 `month_start` 划定，这里只决定「落在哪个月」。
  int _anchorOf(int year, int month) {
    final day = widget.monthStartDay <= 0
        ? 1
        : (widget.monthStartDay > 28 ? 28 : widget.monthStartDay);
    return DateTime(year, month, day, 12).millisecondsSinceEpoch;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.all(Tokens.s16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              IconButton(
                icon: const Icon(Icons.chevron_left),
                onPressed: () => setState(() => _year -= 1),
              ),
              Expanded(
                child: Text(
                  '$_year',
                  textAlign: TextAlign.center,
                  style: theme.textTheme.titleLarge,
                ),
              ),
              IconButton(
                icon: const Icon(Icons.chevron_right),
                onPressed: () => setState(() => _year += 1),
              ),
            ],
          ),
          const SizedBox(height: Tokens.s12),
          LayoutBuilder(
            builder: (context, constraints) {
              final width =
                  (constraints.maxWidth - Tokens.s8 * (_columns - 1)) /
                  _columns;
              return Wrap(
                spacing: Tokens.s8,
                runSpacing: Tokens.s8,
                children: <Widget>[
                  for (var m = 1; m <= 12; m++)
                    SizedBox(
                      width: width,
                      height: Tokens.touchMin,
                      child: _MonthCell(
                        label: two(m),
                        selected:
                            _year == widget.initialYear &&
                            m == widget.initialMonth,
                        onTap: () =>
                            Navigator.of(context).pop(_anchorOf(_year, m)),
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
}

/// 月份格（选中为主色胶囊）。
class _MonthCell extends StatelessWidget {
  const _MonthCell({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Material(
      type: MaterialType.transparency,
      child: InkWell(
        onTap: onTap,
        borderRadius: Tokens.brFull,
        child: Container(
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: selected ? scheme.primary : Tokens.transparent,
            borderRadius: Tokens.brFull,
            border: Border.all(
              color: selected ? Tokens.transparent : scheme.outlineVariant,
              width: Tokens.borderWidth,
            ),
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: Tokens.fontLabel,
              fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
              color: selected ? scheme.onPrimary : scheme.onSurfaceVariant,
            ),
          ),
        ),
      ),
    );
  }
}
