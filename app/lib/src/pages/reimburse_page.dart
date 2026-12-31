// 报销页（UI-09 / v5.2）：待报销 / 已报销 双页签 + 流程合计卡 + 流程状态行。
//
// 规格：v5 迁移期页面规格（内部文档已清理）；业务口径见 ADR-0034/0035。
//
// 保留的原功能（bridge 调用与业务口径一律不变）：
// - 待报销口径在 Rust 侧（仅支出 + bx_state=1 + 未删），分页走 `listWaitReimbursePage`；
//   合计由 Rust 对全部命中行求和（不是当前页求和）；
// - 已报销页签用 `searchDetailsPage`（`bx_state = 2`）分页取数，合计同样取全量；
// - 行内状态切换：下一状态由 bridge `next_bx_state` 计算，写入走 `set_bx_state`
//   （待报销挂账不扣余额，确认报销或取消报销时同事务重算付款账户余额，ADR-0109）。
//
// v5.2 呈现口径：流程状态（待报销 / 已报销）用独立文字徽标 + 流程状态色表达，
// 金额不再沿用普通支出的红色，避免把「支出」误读成「待报销」；
// 空态给出真实动作（去记一笔 / 查看待报销），不放假按钮。
library;

import 'package:material_ui/material_ui.dart';

import '../currency.dart';
import '../db.dart';
import '../design/components/app_card.dart';
import '../design/components/category_avatar.dart';
import '../design/components/empty_state.dart';
import '../design/components/money_text.dart';
import '../design/components/trailing_amount_column.dart';
import '../design/tokens.dart';
import '../format.dart';
import '../l10n.dart';
import '../rust/api.dart';
import 'create/category_icon.dart';
import 'create_page.dart' show CreatePage;
import '../record/model/record_kind.dart';
import '../design/components/responsive_body.dart';

/// 单页条数（待报销 / 已报销两个页签共用；滚动到底继续取下一页）。
const int _reimbursePageSize = 200;

/// 报销行 Key（[id] 为明细 id）。
Key bxRowKey(int id) => ValueKey<String>('bx-row-$id');

/// 报销行流程状态徽标 Key。
Key bxBadgeKey(int id) => ValueKey<String>('bx-badge-$id');

/// 待报销合计卡 Key。
const Key bxPendingTotalKey = ValueKey<String>('bx-pending-total');

/// 已报销合计卡 Key。
const Key bxDoneTotalKey = ValueKey<String>('bx-done-total');

/// 已报销页签的固定过滤条件（仅状态字段不同，其余同 Rust `default`）。
SearchFilterDto _doneFilter() => SearchFilterDto(
  minCents: 0,
  maxCents: 0,
  startMs: 0,
  endMs: 0,
  groupId: 0,
  categoryId: 0,
  accountId: 0,
  currencyId: -1,
  bxState: 2,
  hasPhoto: false,
  hasRefund: false,
  hasPreferential: false,
  notIncludeOnly: false,
  sortByAmount: 0,
);

/// 待报销分页取数（测试可注入）。
typedef ReimbursePendingLoader = Future<ReimbursePageDto> Function(
  int bookId,
  int limit,
  int offset,
);

/// 已报销分页取数（测试可注入；生产走 `searchDetailsPage` + `bxState=2`）。
typedef ReimburseDoneLoader = Future<SearchPageDto> Function(
  int bookId,
  SearchFilterDto filter,
  int limit,
  int offset,
);

/// 报销下一状态计算（测试可注入；生产走 bridge `nextBxState`）。
typedef ReimburseNextStateFn = Future<int> Function(int currentState);

/// 报销状态写入（测试可注入；生产走 bridge `setBxState`）。
typedef ReimburseSetStateFn = Future<void> Function(int id, int state);

/// 打开记一笔页（测试可注入；生产直推 `CreatePage` 待报销入口）。
typedef ReimburseOpenCreateFn = Future<void> Function(BuildContext context);

/// 报销页。
class ReimbursePage extends StatefulWidget {
  /// 创建报销页。
  const ReimbursePage({
    super.key,
    this.loadPending,
    this.loadDone,
    this.initialBookId,
    this.pageSize = _reimbursePageSize,
    this.nextState,
    this.setStateFn,
    this.openCreate,
  });

  /// 待报销分页取数（null = bridge `listWaitReimbursePage`）。
  final ReimbursePendingLoader? loadPending;

  /// 已报销分页取数（null = bridge `searchDetailsPage`）。
  final ReimburseDoneLoader? loadDone;

  /// 预置账本 id（测试用；null = 启动时 `ensureDb()`）。
  final int? initialBookId;

  /// 单页条数（测试可缩小）。
  final int pageSize;

  /// 下一状态计算（null = bridge `nextBxState`）。
  final ReimburseNextStateFn? nextState;

  /// 状态写入（null = bridge `setBxState`）。
  final ReimburseSetStateFn? setStateFn;

  /// 打开记一笔页（null = 直推待报销入口的 `CreatePage`）。
  final ReimburseOpenCreateFn? openCreate;

  @override
  State<ReimbursePage> createState() => _ReimbursePageState();
}

class _ReimbursePageState extends State<ReimbursePage>
    with SingleTickerProviderStateMixin {
  late final TabController _tabs = TabController(length: 2, vsync: this);
  final ScrollController _pendingScroll = ScrollController();
  final ScrollController _doneScroll = ScrollController();

  /// 待报销：已加载行 + Rust 全量合计/命中数。
  List<DetailDto> _pendingRows = const <DetailDto>[];
  int _pendingTotal = 0;
  int _pendingCount = 0;
  bool _pendingHasMore = false;
  bool _loadingMorePending = false;

  /// 已报销：已加载行 + 全量合计（不用「本页求和」冒充合计）。
  List<DetailDto> _doneRows = const <DetailDto>[];
  int _doneTotal = 0;
  int _doneCount = 0;
  bool _doneHasMore = false;
  bool _loadingMoreDone = false;

  bool _loading = true;
  String? _error;
  String? _loadMoreError;

  @override
  void initState() {
    super.initState();
    _pendingScroll.addListener(
      () => _onScroll(_pendingScroll, _loadMorePending),
    );
    _doneScroll.addListener(() => _onScroll(_doneScroll, _loadMoreDone));
    _reload();
  }

  @override
  void dispose() {
    _tabs.dispose();
    _pendingScroll.dispose();
    _doneScroll.dispose();
    super.dispose();
  }

  void _onScroll(
    ScrollController controller,
    Future<void> Function() loadMore,
  ) {
    if (!controller.hasClients) return;
    if (controller.position.extentAfter > 400) return;
    loadMore();
  }

  Future<int> _bookId() async =>
      widget.initialBookId ?? (await ensureDb()).bookId;

  Future<ReimbursePageDto> _fetchPending(int bookId, int offset) {
    final loader = widget.loadPending;
    if (loader != null) return loader(bookId, widget.pageSize, offset);
    return listWaitReimbursePage(
      bookId: bookId,
      limit: widget.pageSize,
      offset: offset,
    );
  }

  Future<SearchPageDto> _fetchDone(int bookId, int offset) {
    final loader = widget.loadDone;
    if (loader != null) {
      return loader(bookId, _doneFilter(), widget.pageSize, offset);
    }
    return searchDetailsPage(
      bookId: bookId,
      keyword: '',
      filter: _doneFilter(),
      limit: widget.pageSize,
      offset: offset,
    );
  }

  Future<void> _reload() async {
    try {
      final bookId = await _bookId();
      final pending = await _fetchPending(bookId, 0);
      final done = await _fetchDone(bookId, 0);
      if (!mounted) return;
      setState(() {
        _pendingRows = pending.rows;
        _pendingTotal = pending.totalCents;
        _pendingCount = pending.totalCount;
        _pendingHasMore = pending.hasMore && pending.rows.isNotEmpty;
        _doneRows = done.rows;
        _doneTotal = done.matchedNetCents;
        _doneCount = done.totalCount;
        _doneHasMore = done.hasMore && done.rows.isNotEmpty;
        _loading = false;
        _loadingMorePending = false;
        _loadingMoreDone = false;
        _loadMoreError = null;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      final s = stringsOf(context);
      setState(() {
        _error = userError(e, s, fallback: s.bxLoadFailed);
        _loading = false;
        _pendingRows = const <DetailDto>[];
        _doneRows = const <DetailDto>[];
      });
    }
  }

  Future<void> _loadMorePending() async {
    if (_loading || _loadingMorePending || !_pendingHasMore) return;
    setState(() {
      _loadingMorePending = true;
      _loadMoreError = null;
    });
    try {
      final bookId = await _bookId();
      final page = await _fetchPending(bookId, _pendingRows.length);
      if (!mounted) return;
      setState(() {
        _pendingRows = _mergeRows(_pendingRows, page.rows);
        _pendingTotal = page.totalCents;
        _pendingCount = page.totalCount;
        _pendingHasMore = page.hasMore && page.rows.isNotEmpty;
        _loadingMorePending = false;
      });
    } catch (e) {
      if (!mounted) return;
      final s = stringsOf(context);
      setState(() {
        _loadMoreError = userError(e, s, fallback: s.bxLoadFailed);
        _loadingMorePending = false;
      });
    }
  }

  Future<void> _loadMoreDone() async {
    if (_loading || _loadingMoreDone || !_doneHasMore) return;
    setState(() {
      _loadingMoreDone = true;
      _loadMoreError = null;
    });
    try {
      final bookId = await _bookId();
      final page = await _fetchDone(bookId, _doneRows.length);
      if (!mounted) return;
      setState(() {
        _doneRows = _mergeRows(_doneRows, page.rows);
        _doneTotal = page.matchedNetCents;
        _doneCount = page.totalCount;
        _doneHasMore = page.hasMore && page.rows.isNotEmpty;
        _loadingMoreDone = false;
      });
    } catch (e) {
      if (!mounted) return;
      final s = stringsOf(context);
      setState(() {
        _loadMoreError = userError(e, s, fallback: s.bxLoadFailed);
        _loadingMoreDone = false;
      });
    }
  }

  /// 追加去重（偏移分页期间数据变动时可能返回重复行）。
  static List<DetailDto> _mergeRows(
    List<DetailDto> current,
    List<DetailDto> next,
  ) {
    final seen = <int>{for (final d in current) d.id};
    return <DetailDto>[
      ...current,
      for (final d in next)
        if (seen.add(d.id)) d,
    ];
  }

  /// 状态推进与写入（nextBxState 与 setBxState 同在 try/catch 内，失败提示不崩）。
  Future<void> _advanceState(DetailDto d) async {
    final s = stringsOf(context);
    try {
      final nextFn = widget.nextState;
      final next = nextFn != null
          ? await nextFn(d.bxState.toInt())
          : (await nextBxState(state: d.bxState)).toInt();
      final setter = widget.setStateFn;
      if (setter != null) {
        await setter(d.id.toInt(), next);
      } else {
        await setBxState(id: d.id.toInt(), state: next);
      }
      if (!mounted) return;
      await _reload();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(content: Text(userError(e, s, fallback: s.bxUpdateFailed))),
        );
    }
  }

  /// 待报销 → 已报销：下一状态交给 bridge `next_bx_state`（1 → 2）。
  Future<void> _markDone(DetailDto d) => _advanceState(d);

  /// 已报销 → 未标记：状态机 2 → 0（同 `next_bx_state`）。
  Future<void> _cancelDone(DetailDto d) => _advanceState(d);

  /// 空态真实动作：进入待报销入口（预置支出档 + 待报销），返回后刷新列表。
  Future<void> _goCreate() async {
    final opener = widget.openCreate;
    if (opener != null) {
      await opener(context);
    } else {
      await Navigator.of(context).push<bool>(
        MaterialPageRoute<bool>(
          builder: (_) => const CreatePage(
            initialKind: EntryKind.expense,
            initialBxState: 1,
          ),
        ),
      );
    }
    if (!mounted) return;
    await _reload();
  }

  /// 点报销行进编辑，返回后刷新列表。
  Future<void> _openDetail(DetailDto d) async {
    await Navigator.of(context).pushNamed('/create', arguments: d.id.toInt());
    if (!mounted) return;
    await _reload();
  }

  /// 空态真实动作：切到待报销页签。
  void _viewPending() => _tabs.animateTo(0);

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    return Scaffold(
      appBar: AppBar(
        title: Text(s.reimburseTitle),
        bottom: TabBar(
          controller: _tabs,
          tabs: <Widget>[
            Tab(text: s.bxPending),
            Tab(text: s.bxDone),
          ],
        ),
      ),
      body: ResponsiveBody(
        child: _error != null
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
            : _loading
            ? const Center(child: CircularProgressIndicator())
            : TabBarView(
                controller: _tabs,
                children: <Widget>[_pendingTab(s), _doneTab(s)],
              ),
      ),
    );
  }

  /// 待报销页签：顶上「待报销合计」卡 + 行。
  Widget _pendingTab(RstarStrings s) {
    return RefreshIndicator(
      onRefresh: _reload,
      child: ListView(
        controller: _pendingScroll,
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(
          Tokens.s16,
          Tokens.s12,
          Tokens.s16,
          Tokens.s24,
        ),
        children: <Widget>[
          _totalCard(
            key: bxPendingTotalKey,
            label: s.bxTotal,
            cents: _pendingTotal,
            count: _pendingCount,
            done: false,
          ),
          const SizedBox(height: Tokens.s12),
          if (_pendingRows.isEmpty)
            EmptyState(
              message: s.noReimburse,
              illustration: Icon(
                Icons.receipt_long_outlined,
                size: Tokens.iconEmpty,
                color: Theme.of(context).colorScheme.outline,
              ),
              action: FilledButton.icon(
                onPressed: _goCreate,
                icon: const Icon(Icons.add, size: Tokens.iconMd),
                label: Text(s.bxGoCreate),
              ),
            )
          else
            for (final d in _pendingRows) _row(d, s, doneTab: false),
          _footer(s, loading: _loadingMorePending),
        ],
      ),
    );
  }

  /// 已报销页签：顶上「已报销合计」卡 + 行。
  Widget _doneTab(RstarStrings s) {
    return RefreshIndicator(
      onRefresh: _reload,
      child: ListView(
        controller: _doneScroll,
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(
          Tokens.s16,
          Tokens.s12,
          Tokens.s16,
          Tokens.s24,
        ),
        children: <Widget>[
          _totalCard(
            key: bxDoneTotalKey,
            label: s.bxDoneTotal,
            netHint: s.bxDoneNetHint,
            cents: _doneTotal,
            count: _doneCount,
            done: true,
          ),
          const SizedBox(height: Tokens.s12),
          if (_doneRows.isEmpty)
            EmptyState(
              message: s.noDoneReimburse,
              illustration: Icon(
                Icons.task_alt,
                size: Tokens.iconEmpty,
                color: Theme.of(context).colorScheme.outline,
              ),
              action: _pendingCount > 0
                  ? OutlinedButton(
                      onPressed: _viewPending,
                      child: Text(s.bxViewPending),
                    )
                  : FilledButton.icon(
                      onPressed: _goCreate,
                      icon: const Icon(Icons.add, size: Tokens.iconMd),
                      label: Text(s.bxGoCreate),
                    ),
            )
          else
            for (final d in _doneRows) _row(d, s, doneTab: true),
          _footer(s, loading: _loadingMoreDone),
        ],
      ),
    );
  }

  /// 分页脚：加载中转圈；失败给重试（合计仍保留全量值）。
  Widget _footer(RstarStrings s, {required bool loading}) {
    if (loading) {
      return const Padding(
        padding: EdgeInsets.all(Tokens.s16),
        child: Center(child: CircularProgressIndicator()),
      );
    }
    if (_loadMoreError != null) {
      return Padding(
        padding: const EdgeInsets.all(Tokens.s8),
        child: Center(
          child: TextButton(onPressed: _reload, child: Text(s.retry)),
        ),
      );
    }
    return const SizedBox.shrink();
  }

  /// 合计头卡：流程徽标 + 标签 + 合并的副行 + 贴右金额大字。
  Widget _totalCard({
    required Key key,
    required String label,
    String? netHint,
    required int cents,
    required int count,
    required bool done,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final countText = count > 0
        ? stringsOf(context).searchResultSummary(count)
        : null;
    final subStyle = TextStyle(
      fontSize: Tokens.fontCaption,
      color: scheme.onSurfaceVariant,
    );
    return AppCard(
      key: key,
      child: LayoutBuilder(
        builder: (BuildContext context, BoxConstraints constraints) {
          final maxAmountWidth = constraints.maxWidth * 0.45;
          return Row(
            children: <Widget>[
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Wrap(
                      spacing: Tokens.s8,
                      runSpacing: Tokens.s4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: <Widget>[
                        Text(
                          label,
                          style: theme.textTheme.titleMedium?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                        ReimburseStatusBadge(done: done),
                      ],
                    ),
                    if (countText != null || netHint != null) ...<Widget>[
                      const SizedBox(height: Tokens.s4),
                      Wrap(
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: <Widget>[
                          if (countText != null)
                            Text(countText, style: subStyle),
                          if (countText != null && netHint != null)
                            Text(' · ', style: subStyle),
                          if (netHint != null) Text(netHint, style: subStyle),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: Tokens.s8),
              ConstrainedBox(
                constraints: BoxConstraints(maxWidth: maxAmountWidth),
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerRight,
                  child: MoneyText(
                    cents,
                    size: MoneySize.headline,
                    kind: MoneyKind.neutral,
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  /// 单条报销卡：上行分类圆标 + 名称/时间/账户/备注 + 贴右金额；
  /// 下行发丝线隔开的紧凑底栏，左流程状态徽标、右真实动作胶囊按钮。
  ///
  /// 金额使用中性色（不使用普通支出红）：本页的颜色语义是「流程状态」，
  /// 状态同时有文字徽标（[ReimburseStatusBadge]），不只依赖颜色。
  Widget _row(DetailDto d, RstarStrings s, {required bool doneTab}) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final currency = CurrencyScope.maybeCurrencyOf(context) ?? CurrencyInfo.cny;
    final sub = <String>[
      localMmddHhmm(d.timeMs),
      if (d.accountName.isNotEmpty) d.accountName,
      if (d.remark.isNotEmpty) d.remark,
    ];
    return AmountColumnLayout(
      horizontalPadding: Tokens.s16 * 2,
      leadingFixed: Tokens.avatarMd + Tokens.s12,
      trailingSlotWidth: 0,
      amountStrings: <String>[
        moneyNumberTextOf(d.amountCents, currency: currency),
      ],
      currency: currency,
      amountStyle: amountColumnBodyStyle(context),
      builder: (BuildContext context, double amountColumnWidth, double _) {
        return AppCard(
          key: bxRowKey(d.id.toInt()),
          margin: const EdgeInsets.only(bottom: Tokens.s8),
          padding: EdgeInsets.zero,
          onTap: () => _openDetail(d),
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
                    CategoryAvatar(
                      icon: categoryIconFor(d.categoryName),
                      color: Tokens.categoryColor(d.groupId.toInt()),
                    ),
                    const SizedBox(width: Tokens.s12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Text(
                            d.categoryName.isEmpty
                                ? s.uncategorized
                                : d.categoryName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.titleMedium,
                          ),
                          const SizedBox(height: Tokens.s4),
                          Text(
                            sub.join(' · '),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: Tokens.fontCaption,
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (amountColumnWidth > 0) ...<Widget>[
                      const SizedBox(width: kAmountColumnGap),
                      TrailingAmountColumn(
                        width: amountColumnWidth,
                        child: MoneyText(
                          d.amountCents,
                          size: MoneySize.body,
                          kind: MoneyKind.neutral,
                          signed: false,
                          textAlign: TextAlign.right,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              Divider(
                height: Tokens.dividerThickness,
                thickness: Tokens.dividerThickness,
                color: Tokens.hairlineOf(context),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: Tokens.s16),
                child: Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  runSpacing: Tokens.s4,
                  children: <Widget>[
                    ReimburseStatusBadge(
                      key: bxBadgeKey(d.id.toInt()),
                      done: doneTab,
                    ),
                    _rowAction(d, s, doneTab: doneTab),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  /// 行底栏真实动作：待报销用主色胶囊，已报销用细描边胶囊 + 撤销图标。
  Widget _rowAction(DetailDto d, RstarStrings s, {required bool doneTab}) {
    final scheme = Theme.of(context).colorScheme;
    final child = Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Icon(doneTab ? Icons.undo : Icons.check, size: Tokens.iconSm),
        const SizedBox(width: Tokens.s4),
        Flexible(
          child: FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerRight,
            child: Text(
              doneTab ? s.bxCancel : s.bxMarkDone,
              maxLines: 1,
              style: const TextStyle(fontSize: Tokens.fontLabel),
            ),
          ),
        ),
      ],
    );
    final padding = const EdgeInsets.symmetric(
      horizontal: Tokens.s12,
      vertical: Tokens.s8,
    );
    const minSize = Size(0, Tokens.chipHeight + Tokens.s8);
    if (doneTab) {
      return OutlinedButton(
        style: OutlinedButton.styleFrom(
          shape: const StadiumBorder(),
          minimumSize: minSize,
          padding: padding,
          foregroundColor: scheme.onSurface,
          side: BorderSide(
            color: scheme.outlineVariant,
            width: Tokens.borderWidth,
          ),
        ),
        onPressed: () => _cancelDone(d),
        child: child,
      );
    }
    return FilledButton.tonal(
      style: FilledButton.styleFrom(
        shape: const StadiumBorder(),
        minimumSize: minSize,
        padding: padding,
      ),
      onPressed: () => _markDone(d),
      child: child,
    );
  }
}

/// 流程状态徽标：待报销（警示色）/ 已报销（完成色），始终带文字。
class ReimburseStatusBadge extends StatelessWidget {
  /// 创建流程状态徽标。
  const ReimburseStatusBadge({super.key, required this.done});

  /// true = 已报销，false = 待报销。
  final bool done;

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    // 流程完成态固定绿色常量（不随「红涨绿跌」金额配色互换）。
    final color = done
        ? (Tokens.isDark(context) ? Tokens.incomeDark : Tokens.incomeLight)
        : Tokens.warnOf(context);
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: Tokens.s8,
        vertical: Tokens.s4 / 2,
      ),
      decoration: BoxDecoration(
        color: color.withValues(alpha: Tokens.alphaSoft),
        borderRadius: Tokens.brFull,
      ),
      child: Text(
        done ? s.bxDone : s.bxPending,
        maxLines: 1,
        style: TextStyle(fontSize: Tokens.fontCaption, color: color),
      ),
    );
  }
}
