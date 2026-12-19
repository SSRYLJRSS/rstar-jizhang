// 全局搜索页（WP-19 / UI-05）：规格 `docs/ui-migration-v5/02-page-specs.md` §4.2。
//
// 结构：
//   AppBar  ← [搜索金额、分类、备注 ______ ✕] ……  漏斗（高级筛选）
//   提示态  只显示最近搜索 chips（为空时整组隐藏，无教学段落）
//   结果态  「共 N 笔 · 合计 x.xx」 + 与明细列表同样的行（[DetailListRow]），点击进编辑
//   空结果  「没有找到相关记录」+ 清除筛选
//
// 口径：
// - 输入 300ms 防抖 → `searchDetailsPage(keyword, filter, limit, offset)`（Rust 侧 SQL，
//   含金额表达式解析）；滚动到底继续取下一页，合计/命中数始终取全量（RP-33）；
// - 全量笔数与金额统计只读 `SearchPageDto.totalCount`、`expenseCents`、`incomeCents`、
//   `matchedNetCents`，不累加当前页；
// - 金额表达式（`>100` / `=88.5` / `<=50`）原样透传，Dart 不解析；
// - 高级筛选结果由 [SearchFilterPage] 回传（过滤器 + 账本），本页不造 SQL。
library;

import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../currency.dart';
import '../db.dart';
import '../design/components/card_input.dart';
import '../design/components/empty_state.dart';
import '../design/components/money_text.dart';
import '../design/components/section_header.dart';
import '../design/tokens.dart';
import '../format.dart';
import '../l10n.dart';
import '../photo/photo_viewer_page.dart';
import '../photo_store.dart';
import '../rust/api.dart';
import '../saved_filter_store.dart';
import '../search_history_store.dart';
import 'list_page.dart' show DetailListRow;
import 'search_filter_page.dart';

/// 单页条数（bridge `search_details_page` 的 limit；滚动到底继续取下一页）。
const int _searchPageSize = 200;

/// 输入防抖时长（规格 §3：300ms）。
const Duration _searchDebounce = Duration(milliseconds: 300);

/// 搜索分页取数（生产走 bridge；测试可注入假实现验证加载/失败/翻页）。
typedef SearchPageLoader = Future<SearchPageDto> Function(
  int bookId,
  String keyword,
  SearchFilterDto filter,
  int limit,
  int offset,
);

/// 全局搜索页。
class SearchPage extends StatefulWidget {
  /// 创建全局搜索页。
  const SearchPage({
    super.key,
    this.loadPage,
    this.initialInfo,
    this.pageSize = _searchPageSize,
    this.historyStore,
    this.savedFilterStore,
    this.filterDataLoader,
    this.filterCountLoader,
  });

  /// 分页取数（null = 调用 bridge `searchDetailsPage`）。
  final SearchPageLoader? loadPage;

  /// 预置账本信息（测试用；null = 启动时 `ensureDb()`）。
  final AppInfo? initialInfo;

  /// 单页条数（测试可缩小以避免构造上百行）。
  final int pageSize;

  /// 搜索历史存储（测试可注入；null = config 键）。
  final SearchHistoryStore? historyStore;

  /// 常用筛选存储（测试可注入；null = config 键）。
  final SavedFilterStore? savedFilterStore;

  /// 筛选页字典加载（测试可注入；null = 筛选页调用 bridge）。
  final SearchFilterDataLoader? filterDataLoader;

  /// 筛选页同条件笔数（测试可注入；null = 筛选页调用 bridge）。
  final SearchFilterCountLoader? filterCountLoader;

  @override
  State<SearchPage> createState() => _SearchPageState();
}

class _SearchPageState extends State<SearchPage> {
  final TextEditingController _controller = TextEditingController();
  final ScrollController _scroll = ScrollController();
  Timer? _timer;

  /// 搜索请求序号（防抖 + 异步返回乱序保护：只认最后一次请求）。
  int _seq = 0;

  AppInfo? _info;

  /// 最近备注（空输入态的 chips）。
  List<String> _recent = const <String>[];

  /// 搜索历史（F1-07；最近在前，最多 20 条）。
  List<String> _history = const <String>[];

  /// 常用筛选方案（F1-07）。
  List<SavedFilter> _savedFilters = const <SavedFilter>[];

  late final SearchHistoryStore _historyStore =
      widget.historyStore ?? SearchHistoryStore();
  late final SavedFilterStore _savedFilterStore =
      widget.savedFilterStore ?? SavedFilterStore();

  List<DetailDto> _results = const <DetailDto>[];

  /// 全量命中数与合计（Rust 对全部匹配行计算，不是已加载页求和）。
  int _totalCount = 0;
  int _totalCents = 0;
  bool _hasMore = false;
  bool _loadingMore = false;
  String? _loadMoreError;

  /// 当前过滤条件 + 目标账本（null = 字典尚未加载完）。
  SearchFilterResult? _query;

  bool _searching = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_onScroll);
    _bootstrap();
  }

  @override
  void dispose() {
    _timer?.cancel();
    _scroll.dispose();
    _controller.dispose();
    super.dispose();
  }

  // ==========================================================================
  // 数据
  // ==========================================================================

  /// 打开库 → 取账本 / 最近备注 → 组装默认（全不限制）过滤条件。
  Future<void> _bootstrap() async {
    try {
      final injected = widget.initialInfo;
      final info = injected ?? await ensureDb();
      final recent = injected == null
          ? await recentRemarks(bookId: info.bookId, limit: 12)
          : const <String>[];
      // 注入账本的测试不触碰 bridge/config；生产或无注入时读历史。
      final history = injected == null || widget.historyStore != null
          ? await _historyStore.load(info.bookId)
          : const <String>[];
      final savedFilters = injected == null || widget.savedFilterStore != null
          ? await _savedFilterStore.load(info.bookId)
          : const <SavedFilter>[];
      if (!mounted) return;
      setState(() {
        _info = info;
        _recent = recent;
        _history = history;
        _savedFilters = savedFilters;
        _query = SearchFilterResult(
          filter: _defaultFilter(),
          bookId: info.bookId,
          bookName: info.bookName,
          currency: displayCurrencyForAppInfo(info),
        );
        _error = null;
      });
      // 用户可能在字典加载完成前已经输入（autofocus 即弹键盘），补一次搜索
      if (_controller.text.trim().isNotEmpty) await _search();
    } catch (e) {
      if (!mounted) return;
      final s = stringsOf(context);
      setState(() => _error = userError(e, s, fallback: s.loadFailed));
    }
  }

  /// 默认过滤器（与 Rust `SearchFilterDto::default()` 同口径：id/金额/时间为 0，
  /// 币种与报销态为 -1，属性全 false）。
  SearchFilterDto _defaultFilter() => SearchFilterDto(
    minCents: 0,
    maxCents: 0,
    startMs: 0,
    endMs: 0,
    groupId: 0,
    categoryId: 0,
    accountId: 0,
    currencyId: -1,
    bxState: -1,
    hasPhoto: false,
    hasRefund: false,
    hasPreferential: false,
    notIncludeOnly: false,
    sortByAmount: 0,
  );

  /// 输入变化：300ms 防抖后发起搜索。
  void _onChanged(String _) {
    setState(() {}); // 刷新「清空 ✕」与提示/结果态
    _timer?.cancel();
    _timer = Timer(_searchDebounce, _search);
  }

  /// 立即搜索（键盘搜索键 / 筛选回传）。
  void _submit() {
    _timer?.cancel();
    _recordHistory();
    _search();
  }

  /// 记录非空关键词（去重置顶；失败不影响搜索）。
  Future<void> _recordHistory() async {
    final info = _info;
    final text = _controller.text.trim();
    if (info == null || text.isEmpty) return;
    if (widget.initialInfo != null && widget.historyStore == null) return;
    try {
      final next = await _historyStore.add(info.bookId, text);
      if (mounted) setState(() => _history = next);
    } catch (_) {
      // 历史只是便利功能；写失败不阻断搜索。
    }
  }

  /// 清空搜索历史。
  Future<void> _clearHistory() async {
    final info = _info;
    if (info == null) return;
    if (widget.initialInfo != null && widget.historyStore == null) {
      setState(() => _history = const <String>[]);
      return;
    }
    try {
      await _historyStore.clear(info.bookId);
    } catch (_) {}
    if (mounted) setState(() => _history = const <String>[]);
  }

  /// 执行搜索：关键词为空且无过滤条件时回到提示态。
  Future<void> _search() async {
    final query = _query;
    final info = _info;
    if (query == null || info == null) return;
    final keyword = _controller.text.trim();
    final filterEmpty = isSearchFilterEmpty(query.filter);
    if (keyword.isEmpty && filterEmpty) {
      setState(() {
        _results = const <DetailDto>[];
        _totalCount = 0;
        _totalCents = 0;
        _hasMore = false;
        _loadingMore = false;
        _loadMoreError = null;
        _searching = false;
        _error = null;
      });
      return;
    }
    final token = ++_seq;
    setState(() {
      _searching = true;
      _error = null;
      _loadMoreError = null;
      _loadingMore = false;
    });
    try {
      final page = await _fetchPage(query, keyword, 0);
      if (!mounted || token != _seq) return;
      setState(() {
        _results = page.rows;
        _totalCount = page.totalCount;
        _totalCents = page.matchedNetCents;
        _hasMore = page.hasMore && page.rows.isNotEmpty;
        _searching = false;
      });
    } catch (e) {
      if (!mounted || token != _seq) return;
      final s = stringsOf(context);
      setState(() {
        _error = userError(e, s, fallback: s.loadFailed);
        _searching = false;
      });
    }
  }

  /// 取一页（测试可用 [SearchPage.loadPage] 注入）。
  Future<SearchPageDto> _fetchPage(
    SearchFilterResult query,
    String keyword,
    int offset,
  ) {
    final loader = widget.loadPage;
    if (loader != null) {
      return loader(
        query.bookId,
        keyword,
        query.filter,
        widget.pageSize,
        offset,
      );
    }
    return searchDetailsPage(
      bookId: query.bookId,
      keyword: keyword,
      filter: query.filter,
      limit: widget.pageSize,
      offset: offset,
    );
  }

  /// 距底部 400px 时预取下一页（已无更多/正在加载时忽略）。
  void _onScroll() {
    if (!_scroll.hasClients) return;
    if (_scroll.position.extentAfter > 400) return;
    _loadNextPage();
  }

  /// 追加下一页：offset 用当前已加载条数，按 id 去重，过期请求直接丢弃。
  Future<void> _loadNextPage() async {
    final query = _query;
    if (query == null || _searching || _loadingMore || !_hasMore) return;
    final token = _seq;
    setState(() {
      _loadingMore = true;
      _loadMoreError = null;
    });
    try {
      final page = await _fetchPage(
        query,
        _controller.text.trim(),
        _results.length,
      );
      if (!mounted || token != _seq) return;
      final seen = <int>{for (final row in _results) row.id};
      final appended = <DetailDto>[
        ..._results,
        for (final row in page.rows)
          if (seen.add(row.id)) row,
      ];
      setState(() {
        _results = appended;
        _totalCount = page.totalCount;
        _totalCents = page.matchedNetCents;
        // 空页/没有新增（后端并发变化）时停止，避免原地重复请求
        _hasMore = page.hasMore && page.rows.isNotEmpty;
        _loadingMore = false;
      });
    } catch (e) {
      if (!mounted || token != _seq) return;
      final s = stringsOf(context);
      setState(() {
        _loadMoreError = userError(e, s, fallback: s.loadFailed);
        _loadingMore = false;
      });
    }
  }

  /// 清空关键字（回到提示态 / 仅按过滤条件搜索）。
  void _clearKeyword() {
    _controller.clear();
    _timer?.cancel();
    _seq++;
    setState(() {
      _results = const <DetailDto>[];
      _totalCount = 0;
      _totalCents = 0;
      _hasMore = false;
      _loadingMore = false;
      _loadMoreError = null;
      _searching = false;
    });
    _search();
  }

  /// 无结果时的「清除筛选」：关键字与筛选条件一起清空，回到提示态。
  void _clearAll() {
    _controller.clear();
    _timer?.cancel();
    _seq++;
    final query = _query;
    setState(() {
      if (query != null) {
        _query = SearchFilterResult(
          filter: _defaultFilter(),
          bookId: query.bookId,
          bookName: query.bookName,
          currency: query.currency,
        );
      }
      _results = const <DetailDto>[];
      _totalCount = 0;
      _totalCents = 0;
      _hasMore = false;
      _loadingMore = false;
      _loadMoreError = null;
      _searching = false;
      _error = null;
    });
    _search();
  }

  /// 点「最近备注」chip：填入关键字并立即搜。
  void _useRecent(String text) {
    _controller.text = text;
    _controller.selection = TextSelection.collapsed(offset: text.length);
    setState(() {});
    _submit();
  }

  /// 打开高级筛选，回传后按新条件重搜。
  Future<void> _openFilter() async {
    final query = _query;
    if (query == null) return;
    final result = await Navigator.of(context).push<SearchFilterResult>(
      MaterialPageRoute<SearchFilterResult>(
        builder: (_) => SearchFilterPage(
          initial: query,
          loadData: widget.filterDataLoader,
          loadCount: widget.filterCountLoader,
          savedFilterStore: widget.savedFilterStore,
        ),
      ),
    );
    if (!mounted) return;
    await _reloadSavedFilters();
    if (result == null || !mounted) return;
    setState(() => _query = result);
    await _search();
  }

  /// 重新读取常用筛选（筛选页可能刚保存过方案）。
  Future<void> _reloadSavedFilters() async {
    final info = _info;
    if (info == null) return;
    if (widget.initialInfo != null && widget.savedFilterStore == null) return;
    try {
      final saved = await _savedFilterStore.load(info.bookId);
      if (mounted) setState(() => _savedFilters = saved);
    } catch (_) {}
  }

  /// 应用常用筛选：直接以方案条件重搜（保留当前关键词）。
  Future<void> _applySavedFilter(SavedFilter saved) async {
    final query = _query;
    if (query == null) return;
    setState(() {
      _query = SearchFilterResult(
        filter: SavedFilterStore.normalizeFilter(saved.filter),
        bookId: query.bookId,
        bookName: query.bookName,
        currency: query.currency,
      );
    });
    await _search();
  }

  /// 长按常用筛选：确认后删除。
  Future<void> _deleteSavedFilter(SavedFilter saved) async {
    final query = _query;
    final s = stringsOf(context);
    if (query == null) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(s.savedFilters),
        content: Text(s.msgDeleteFilterConfirm),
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
      final next = await _savedFilterStore.delete(query.bookId, saved.id);
      if (mounted) setState(() => _savedFilters = next);
    } catch (_) {}
  }

  /// 点结果行进编辑；返回 true（改过）则重搜。
  Future<void> _openDetail(int id) async {
    final saved = await Navigator.of(context)
        .pushNamed('/create', arguments: id);
    if (saved == true && mounted) await _search();
  }

  Future<void> _openPhotoViewer(
    DetailDto detail,
    List<String> photos,
    int index,
  ) async {
    final bookId = _query?.bookId ?? _info?.bookId ?? 0;
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (context) => PhotoViewerPage(
          detailId: detail.id.toInt(),
          bookId: bookId,
          photos: photos,
          initialIndex: index,
        ),
      ),
    );
    // 查看器可增删排序，返回后重搜以刷新缩略图与张数。
    if (mounted) await _search();
  }

  // ==========================================================================
  // 构建
  // ==========================================================================

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final query = _query;
    final filterActive = query != null && !isSearchFilterEmpty(query.filter);
    return Scaffold(
      appBar: AppBar(
        titleSpacing: 0,
        title: TextField(
          controller: _controller,
          autofocus: true,
          textInputAction: TextInputAction.search,
          onChanged: _onChanged,
          onSubmitted: (_) => _submit(),
          style: theme.textTheme.titleMedium,
          decoration: cardInputDecoration(hint: s.searchHint).copyWith(
            suffixIcon: _controller.text.isEmpty
                ? null
                : IconButton(
                    icon: const Icon(Icons.close, size: Tokens.iconSm),
                    tooltip: s.clear,
                    onPressed: _clearKeyword,
                  ),
          ),
        ),
        actions: <Widget>[
          IconButton(
            icon: Icon(
              filterActive ? Icons.filter_alt : Icons.filter_alt_outlined,
            ),
            tooltip: s.searchFilterTitle,
            onPressed: _openFilter,
          ),
        ],
      ),
      body: _body(s),
    );
  }

  Widget _body(RstarStrings s) {
    if (_error != null) return _errorView(s);
    if (_info == null || _query == null) {
      return const Center(child: CircularProgressIndicator());
    }
    final keyword = _controller.text.trim();
    final filterActive = !isSearchFilterEmpty(_query!.filter);
    if (keyword.isEmpty && !filterActive) return _hintView(s);
    if (_searching && _results.isEmpty) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_results.isEmpty) {
      return EmptyState(
        message: s.searchNoResult,
        action: OutlinedButton(
          onPressed: _clearAll,
          style: OutlinedButton.styleFrom(
            minimumSize: const Size(0, Tokens.touchTarget),
          ),
          child: Text(s.clearFilters),
        ),
      );
    }
    return _resultView(s);
  }

  Widget _errorView(RstarStrings s) => Center(
    child: Padding(
      padding: const EdgeInsets.all(Tokens.s24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Text('${s.loadFailed}: $_error', textAlign: TextAlign.center),
          const SizedBox(height: Tokens.s12),
          FilledButton(
            onPressed: () {
              setState(() => _error = null);
              _bootstrap();
            },
            child: Text(s.retry),
          ),
        ],
      ),
    ),
  );

  /// 空输入态：常用筛选 + 最近搜索（可清空）+ 常用备注 chips；都为空的整组隐藏。
  Widget _hintView(RstarStrings s) {
    if (_savedFilters.isEmpty && _history.isEmpty && _recent.isEmpty) {
      return const SizedBox.expand();
    }
    Widget chips(List<String> items) => Wrap(
      spacing: Tokens.s8,
      runSpacing: Tokens.s8,
      children: <Widget>[
        for (final text in items)
          PillChip(label: text, selected: false, onTap: () => _useRecent(text)),
      ],
    );
    return ListView(
      padding: const EdgeInsets.fromLTRB(
        Tokens.s16,
        Tokens.s16,
        Tokens.s16,
        Tokens.s32,
      ),
      children: <Widget>[
        if (_savedFilters.isNotEmpty) ...<Widget>[
          SectionHeader(
            s.savedFilters,
            padding: const EdgeInsets.fromLTRB(
              Tokens.s4,
              Tokens.s8,
              Tokens.s4,
              Tokens.s8,
            ),
          ),
          Wrap(
            spacing: Tokens.s8,
            runSpacing: Tokens.s8,
            children: <Widget>[
              for (final saved in _savedFilters)
                PillChip(
                  label: saved.name,
                  selected: false,
                  onTap: () => _applySavedFilter(saved),
                  onLongPress: () => _deleteSavedFilter(saved),
                ),
            ],
          ),
        ],
        if (_history.isNotEmpty) ...<Widget>[
          SectionHeader(
            s.searchHistoryTitle,
            trailing: TextButton(
              onPressed: _clearHistory,
              child: Text(s.clear),
            ),
            padding: const EdgeInsets.fromLTRB(
              Tokens.s4,
              Tokens.s8,
              Tokens.s4,
              Tokens.s8,
            ),
          ),
          chips(_history),
        ],
        if (_recent.isNotEmpty) ...<Widget>[
          SectionHeader(
            s.recentRemarkTitle,
            padding: const EdgeInsets.fromLTRB(
              Tokens.s4,
              Tokens.s16,
              Tokens.s4,
              Tokens.s8,
            ),
          ),
          chips(_recent),
        ],
      ],
    );
  }

  /// 当前搜索目标账本的有效显示币种（旧构造未带 currency 时回退当前作用域）。
  CurrencyInfo _targetCurrencyOf(BuildContext context) {
    final query = _query;
    return query == null
        ? CurrencyScope.currencyOf(context)
        : (query.currency ?? CurrencyScope.currencyOf(context));
  }

  /// 结果态：「共 N 笔 · 合计 x.xx」+ 结果行（与明细列表同样的行样式）。
  ///
  /// 结果行按视口懒构建：`SliverList.builder` 只为可见区 + cacheExtent 内的行
  /// 创建 widget/状态，不随 `_results` 总量增长（图片缩略图接入后不会一次解码全部行）。
  Widget _resultView(RstarStrings s) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final currency = _targetCurrencyOf(context);
    return CustomScrollView(
      controller: _scroll,
      slivers: <Widget>[
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(
            Tokens.s8,
            Tokens.s8,
            Tokens.s8,
            0,
          ),
          sliver: SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: Tokens.s4,
                vertical: Tokens.s8,
              ),
              child: LayoutBuilder(
                builder: (BuildContext context, BoxConstraints constraints) {
                  // 右侧组非弹性且封顶，摘要占剩余宽度；金额纯数字贴右。
                  final maxRight = constraints.maxWidth * 0.6;
                  return Row(
                    children: <Widget>[
                      Expanded(
                        child: Text(
                          '${s.searchResultSummary(_totalCount)} · '
                          '${s.totalLabel} ',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: Tokens.fontLabel,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                      const SizedBox(width: Tokens.s8),
                      ConstrainedBox(
                        constraints: BoxConstraints(maxWidth: maxRight),
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          alignment: Alignment.centerRight,
                          child: MoneyText(
                            _totalCents,
                            size: MoneySize.label,
                            currency: currency,
                          ),
                        ),
                      ),
                    ],
                  );
                },
              ),
            ),
          ),
        ),
        SliverPadding(
          padding: const EdgeInsets.symmetric(horizontal: Tokens.s8),
          sliver: SliverList.builder(
            itemCount: _results.length,
            itemBuilder: (context, index) => _resultRow(index),
          ),
        ),
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.only(bottom: Tokens.s32),
            child: _resultFooter(s),
          ),
        ),
      ],
    );
  }

  /// 单条结果行：逐行拼出结果卡的表面/发丝线/圆角/分隔线与分层阴影。
  ///
  /// sliver 无法让外层 `AppCard` 跨行绘制，所以把卡片外观下沉到每一行：首行上圆角、
  /// 末行下圆角，左右各 1px 发丝线，分隔线随行绘制。阴影也按行平铺——行间部分被
  /// 相邻行的不透明表面盖住，只在外轮廓露出；深色主题的阴影列表为空。
  Widget _resultRow(int index) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final detail = _results[index];
    final isFirst = index == 0;
    final isLast = index == _results.length - 1;
    final radius = BorderRadius.only(
      topLeft: isFirst ? const Radius.circular(Tokens.r16) : Radius.zero,
      topRight: isFirst ? const Radius.circular(Tokens.r16) : Radius.zero,
      bottomLeft: isLast ? const Radius.circular(Tokens.r16) : Radius.zero,
      bottomRight: isLast ? const Radius.circular(Tokens.r16) : Radius.zero,
    );
    final side = BorderSide(
      color: Tokens.hairlineOf(context),
      width: Tokens.borderWidth,
    );

    final photos = parsePhotoPaths(detail.imgJson);
    final scope = CurrencyScope.maybeOf(context);
    // 目标账本可能与当前账本币种位数不同：局部作用域按目标 decimals 格式化行内金额。
    Widget content = CurrencyScope(
      currency: _targetCurrencyOf(context),
      legacyAuditReadOnly: scope?.legacyAuditReadOnly ?? false,
      currencies: scope?.currencies ?? const <int, CurrencyInfo>{},
      catalogReady: scope?.catalogReady ?? true,
      catalogFailed: scope?.catalogFailed ?? false,
      child: DetailListRow(
        detail: detail,
        photos: photos,
        onPhotoTap: photos.isEmpty
            ? null
            : (index) => _openPhotoViewer(detail, photos, index),
        onTap: detailEditable(detail.detailType)
            ? () => _openDetail(detail.id)
            : null,
      ),
    );
    if (!isLast) {
      content = Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          content,
          Divider(
            height: Tokens.dividerThickness,
            thickness: Tokens.dividerThickness,
            indent: Tokens.s16,
            endIndent: Tokens.s16,
            color: scheme.outlineVariant,
          ),
        ],
      );
    }

    // 投影画在裁剪层之外（与 `AppCard` 同一层级顺序），否则会被圆角裁剪掉。
    return DecoratedBox(
      decoration: BoxDecoration(
        color: scheme.surface,
        borderRadius: radius,
        border: Border(
          top: isFirst ? side : BorderSide.none,
          bottom: isLast ? side : BorderSide.none,
          left: side,
          right: side,
        ),
        boxShadow: Tokens.shadowsFor(theme.brightness),
      ),
      child: ClipRRect(
        borderRadius: radius,
        child: Material(type: MaterialType.transparency, child: content),
      ),
    );
  }

  /// 结果尾部：加载下一页的转圈 / 失败重试；底部留白与原列表一致。
  Widget _resultFooter(RstarStrings s) {
    if (_loadingMore) {
      return const Padding(
        padding: EdgeInsets.all(Tokens.s16),
        child: Center(child: CircularProgressIndicator()),
      );
    }
    if (_loadMoreError != null) {
      return Padding(
        padding: const EdgeInsets.all(Tokens.s8),
        child: Center(
          child: TextButton(onPressed: _loadNextPage, child: Text(s.retry)),
        ),
      );
    }
    return const SizedBox.shrink();
  }
}
