// 全局搜索页（WP-19 / UI-05 / WP-11b）：规格见 v5 迁移期页面规格（内部文档已清理）。
//
// 结构：
//   AppBar  ← [搜索金额、分类、备注 ______ ✕] ……  批量（有结果时）/ 漏斗（高级筛选）
//   芯片条  （有目标账本切换或过滤条件时）每项可单点 ✕ 移除并即时重查
//   提示态  只显示最近搜索/常用筛选 chips（为空时整组隐藏，无教学段落）
//   结果态  「共 N 笔 · 计入支出 x.xx · 计入收入 y.yy」 + 与明细列表同样的行（[DetailListRow]）
//   空结果  「没有找到相关记录」+ 清除筛选
//
// 口径：
// - 输入 300ms 防抖 → `searchDetailsPage(keyword, filter, limit, offset)`（Rust 侧 SQL，
//   含金额表达式解析）；滚动到底继续取下一页，合计/命中数始终取全量（RP-33）；
// - 全量笔数与净收支统计只读 `SearchPageDto.totalCount`、`expenseCents`、`incomeCents`
//   （计入支出 / 计入收入，不累加当前页，也不混用 `matchedNetCents`）；
// - 金额表达式（`>100` / `=88.5` / `<=50`）原样透传，Dart 不解析；
// - 高级筛选结果由 [SearchFilterPage] 回传（过滤器 + 账本），常用筛选读写删统一按 `query.bookId`；
// - 支持分类自定义样式（`listCategoryStyles` / `parseCategoryStyles`）与结果批量删除。
library;

import 'dart:async';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show Int64List;
import 'package:material_ui/material_ui.dart';

import '../category_style.dart';
import '../currency.dart';
import '../db.dart';
import '../design/components/card_input.dart';
import '../design/components/detail_row.dart';
import '../design/components/empty_state.dart';
import '../design/components/money_text.dart';
import '../design/components/section_header.dart';
import '../design/components/trailing_amount_column.dart';
import '../design/tokens.dart';
import '../format.dart';
import '../l10n.dart';
import '../photo/photo_viewer_page.dart';
import '../photo_store.dart';
import '../rust/api.dart';
import '../saved_filter_store.dart';
import '../search_history_store.dart';
import 'list_page.dart' show DetailDeleteLoader, DetailListRow;
import 'search_filter_page.dart';
import '../design/components/responsive_body.dart';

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
    this.loadStyles,
    this.deleteDetails,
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

  /// 分类样式加载（null = 生产走 bridge `listCategoryStyles`；注入账本测试默认空）。
  final CategoryStyleLoader? loadStyles;

  /// 批量软删（null = 生产走 bridge `softDeleteDetails`；测试可注入）。
  final DetailDeleteLoader? deleteDetails;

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

  /// 常用筛选方案（F1-07）及其所属账本 id（跨账本加载失败时防止旧账本方案错配）。
  List<SavedFilter> _savedFilters = const <SavedFilter>[];
  int? _savedFiltersBookId;

  late final SearchHistoryStore _historyStore =
      widget.historyStore ?? SearchHistoryStore();
  late final SavedFilterStore _savedFilterStore =
      widget.savedFilterStore ?? SavedFilterStore();

  List<DetailDto> _results = const <DetailDto>[];

  /// 分类图标/颜色（UI-20；按当前查询账本加载）及请求代次保护。
  Map<int, CategoryStyle> _catStyles = <int, CategoryStyle>{};
  int _styleSeq = 0;

  /// 全量命中数与净收支（Rust 对全部匹配行计算，复用 regular_stat_delta，不累加当前页）。
  int _totalCount = 0;
  int _expenseCents = 0;
  int _incomeCents = 0;
  bool _hasMore = false;
  bool _loadingMore = false;
  String? _loadMoreError;

  /// 批量模式与已选明细 id（UX-07a）。
  bool _batch = false;
  final Set<int> _selected = <int>{};
  bool _busy = false;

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
      var savedFilters = const <SavedFilter>[];
      var savedFilterFailed = false;
      if (injected == null || widget.savedFilterStore != null) {
        try {
          savedFilters = await _savedFilterStore.load(info.bookId);
        } catch (e) {
          savedFilterFailed = true;
          debugPrint('[search] saved filters load failed: ${errorText(e)}');
        }
      }
      final styles = await _loadCategoryStyleList(info.bookId);
      if (!mounted) return;
      setState(() {
        _info = info;
        _recent = recent;
        _history = history;
        _savedFilters = savedFilters;
        _savedFiltersBookId = savedFilterFailed ? null : info.bookId;
        _catStyles = parseCategoryStyles(styles);
        _query = SearchFilterResult(
          filter: _defaultFilter(),
          bookId: info.bookId,
          bookName: info.bookName,
          currency: displayCurrencyForAppInfo(info),
        );
        _error = null;
      });
      if (savedFilterFailed) {
        final s = stringsOf(context);
        _snack(s.savedFilterLoadFailed);
      }
      // 用户可能在字典加载完成前已经输入（autofocus 即弹键盘），补一次搜索
      if (_controller.text.trim().isNotEmpty) await _search();
    } catch (e) {
      if (!mounted) return;
      final s = stringsOf(context);
      setState(() => _error = userError(e, s, fallback: s.loadFailed));
    }
  }

  /// 读取目标账本分类样式（失败降级为空样式表，不阻断搜索；不原地变异返回列表）。
  Future<List<CategoryStyleDto>> _loadCategoryStyleList(int bookId) async {
    final loader = widget.loadStyles;
    if (loader != null) {
      try {
        return List<CategoryStyleDto>.of(await loader(bookId));
      } catch (_) {
        return const <CategoryStyleDto>[];
      }
    }
    if (widget.initialInfo != null) {
      return const <CategoryStyleDto>[];
    }
    try {
      return List<CategoryStyleDto>.of(
        await listCategoryStyles(bookId: bookId),
      );
    } catch (_) {
      return const <CategoryStyleDto>[];
    }
  }

  void _snack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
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
        _expenseCents = 0;
        _incomeCents = 0;
        _hasMore = false;
        _loadingMore = false;
        _loadMoreError = null;
        _searching = false;
        _error = null;
        _batch = false;
        _selected.clear();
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
      final alive = <int>{for (final row in page.rows) row.id.toInt()};
      setState(() {
        _results = page.rows;
        _totalCount = page.totalCount.toInt();
        _expenseCents = page.expenseCents.toInt();
        _incomeCents = page.incomeCents.toInt();
        _hasMore = page.hasMore && page.rows.isNotEmpty;
        _selected.retainWhere(alive.contains);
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
        _totalCount = page.totalCount.toInt();
        _expenseCents = page.expenseCents.toInt();
        _incomeCents = page.incomeCents.toInt();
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
      _expenseCents = 0;
      _incomeCents = 0;
      _hasMore = false;
      _loadingMore = false;
      _loadMoreError = null;
      _searching = false;
      _batch = false;
      _selected.clear();
    });
    _search();
  }

  /// 无结果时的「清除筛选」：关键字与筛选条件一起清空，回到提示态。
  Future<void> _clearAll() async {
    _controller.clear();
    _timer?.cancel();
    _seq++;
    final info = _info;
    final prevBookId = _query?.bookId;
    setState(() {
      if (info != null) {
        _query = SearchFilterResult(
          filter: _defaultFilter(),
          bookId: info.bookId,
          bookName: info.bookName,
          currency: displayCurrencyForAppInfo(info),
        );
      }
      _results = const <DetailDto>[];
      _totalCount = 0;
      _expenseCents = 0;
      _incomeCents = 0;
      _hasMore = false;
      _loadingMore = false;
      _loadMoreError = null;
      _searching = false;
      _error = null;
      _batch = false;
      _selected.clear();
    });
    if (info != null && prevBookId != null && prevBookId != info.bookId) {
      await _syncBookContext(info.bookId);
    }
    await _search();
  }

  /// 账本切换后同步目标账本的分类样式与常用筛选（CT-07 / UI-20）。
  Future<void> _syncBookContext(int bookId) async {
    final token = ++_styleSeq;
    final styles = await _loadCategoryStyleList(bookId);
    if (!mounted || token != _styleSeq) return;
    setState(() => _catStyles = parseCategoryStyles(styles));
    await _reloadSavedFilters(bookId: bookId);
  }

  /// 点「最近备注」chip：填入关键字并立即搜。
  void _useRecent(String text) {
    _controller.text = text;
    _controller.selection = TextSelection.collapsed(offset: text.length);
    setState(() {});
    _submit();
  }

  /// 打开高级筛选，回传后按新条件重搜（并同步目标账本常用筛选与分类样式）。
  Future<void> _openFilter() async {
    final query = _query;
    if (query == null) return;
    final prevBookId = query.bookId;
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
    if (result == null) {
      await _reloadSavedFilters(bookId: prevBookId);
      return;
    }
    setState(() {
      _query = result;
      if (result.bookId != prevBookId) {
        _batch = false;
        _selected.clear();
      }
    });
    if (result.bookId != prevBookId) {
      await _syncBookContext(result.bookId);
    } else {
      await _reloadSavedFilters(bookId: result.bookId);
    }
    if (!mounted) return;
    await _search();
  }

  /// 重新读取常用筛选（统一按目标查询账本 `query.bookId`，CT-07）。
  Future<void> _reloadSavedFilters({int? bookId}) async {
    final targetBookId = bookId ?? _query?.bookId ?? _info?.bookId;
    if (targetBookId == null) return;
    if (widget.initialInfo != null && widget.savedFilterStore == null) return;
    try {
      final saved = await _savedFilterStore.load(targetBookId);
      if (!mounted) return;
      setState(() {
        _savedFilters = List<SavedFilter>.of(saved);
        _savedFiltersBookId = targetBookId;
      });
    } catch (e) {
      if (!mounted) return;
      final s = stringsOf(context);
      if (_savedFiltersBookId != targetBookId) {
        setState(() {
          _savedFilters = const <SavedFilter>[];
          _savedFiltersBookId = null;
        });
      }
      _snack(userError(e, s, fallback: s.savedFilterLoadFailed));
    }
  }

  /// 应用常用筛选：直接以方案条件重搜（保留当前关键词）。
  Future<void> _applySavedFilter(SavedFilter saved) async {
    final query = _query;
    if (query == null) return;
    if (_savedFiltersBookId != null && _savedFiltersBookId != query.bookId) {
      _snack(stringsOf(context).savedFilterBookMismatch);
      return;
    }
    setState(() {
      _batch = false;
      _selected.clear();
      _query = SearchFilterResult(
        filter: SavedFilterStore.normalizeFilter(saved.filter),
        bookId: query.bookId,
        bookName: query.bookName,
        currency: query.currency,
      );
    });
    await _search();
  }

  /// 长按常用筛选：确认后按 `query.bookId` 删除，失败给用户提示。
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
      if (mounted) setState(() => _savedFilters = List<SavedFilter>.of(next));
    } catch (e) {
      if (!mounted) return;
      _snack(userError(e, s, fallback: s.deleteFailed));
    }
  }

  /// 复制过滤器并按需覆写单项字段（芯片条单项移除用）。
  SearchFilterDto _copyFilter(
    SearchFilterDto f, {
    int? minCents,
    int? maxCents,
    int? startMs,
    int? endMs,
    int? groupId,
    int? categoryId,
    int? accountId,
    int? bxState,
    bool? hasPhoto,
    bool? hasRefund,
    bool? hasPreferential,
    bool? notIncludeOnly,
  }) => SearchFilterDto(
    minCents: minCents ?? f.minCents,
    maxCents: maxCents ?? f.maxCents,
    startMs: startMs ?? f.startMs,
    endMs: endMs ?? f.endMs,
    groupId: groupId ?? f.groupId,
    categoryId: categoryId ?? f.categoryId,
    accountId: accountId ?? f.accountId,
    currencyId: f.currencyId,
    bxState: bxState ?? f.bxState,
    hasPhoto: hasPhoto ?? f.hasPhoto,
    hasRefund: hasRefund ?? f.hasRefund,
    hasPreferential: hasPreferential ?? f.hasPreferential,
    notIncludeOnly: notIncludeOnly ?? f.notIncludeOnly,
    sortByAmount: f.sortByAmount,
  );

  /// 毫秒 UTC → 本地 `YYYY-MM-DD`。
  String _dateText(int ms) {
    final t = DateTime.fromMillisecondsSinceEpoch(ms);
    return '${t.year}-${t.month.toString().padLeft(2, '0')}-'
        '${t.day.toString().padLeft(2, '0')}';
  }

  /// 更新单个筛选条件并立即重查。
  Future<void> _updateQuery(
    SearchFilterResult next, {
    bool reloadBook = false,
  }) async {
    setState(() {
      _query = next;
      if (reloadBook) {
        _batch = false;
        _selected.clear();
      }
    });
    if (reloadBook) {
      await _syncBookContext(next.bookId);
    }
    if (!mounted) return;
    await _search();
  }

  // ==========================================================================
  // 批量模式（UX-07a / 05-spec:65）
  // ==========================================================================

  void _enterBatchMode() {
    if (_results.isEmpty || _busy) return;
    setState(() {
      _batch = true;
      _selected.clear();
    });
  }

  void _enterBatch(DetailDto detail) {
    if (_busy) return;
    setState(() {
      _batch = true;
      _selected
        ..clear()
        ..add(detail.id.toInt());
    });
  }

  void _exitBatch() {
    if (!_batch && _selected.isEmpty) return;
    setState(() {
      _batch = false;
      _selected.clear();
    });
  }

  void _toggleSelected(int id) {
    if (_busy) return;
    setState(() {
      if (!_selected.remove(id)) _selected.add(id);
    });
  }

  /// 受退款删除守卫保护的行：退款子单（`from_src=5`）与含退款的父单。
  ///
  /// 与 Rust `ensure_deletable_details` 同口径；全选跳过它们，避免一次全选后
  /// 批量删除被本地守卫整体拦下；单行仍可点选做备注/分类，删除前给出原因。
  bool _isProtectedRefundRow(DetailDto row) =>
      row.fromSrc == 5 || row.refundCents > 0;

  /// 全选可选中的行 id：跳过受退款删除守卫保护的行。
  List<int> _selectableIds() => <int>[
    for (final row in _results)
      if (!_isProtectedRefundRow(row)) row.id.toInt(),
  ];

  void _toggleSelectAll() {
    final ids = _selectableIds();
    if (ids.isEmpty || _busy) return;
    setState(() {
      if (ids.every(_selected.contains)) {
        _selected.clear();
      } else {
        _selected
          ..clear()
          ..addAll(ids);
      }
    });
  }

  List<DetailDto> _selectedRows() => <DetailDto>[
    for (final row in _results)
      if (_selected.contains(row.id.toInt())) row,
  ];

  String? _deleteBlockedReason(DetailDto row, RstarStrings s) {
    if (!_isProtectedRefundRow(row)) return null;
    if (row.fromSrc == 5) return s.deleteRefundChildBlocked;
    return s.deleteRefundedParentBlocked;
  }

  /// 批量删除：守卫校验 → 确认弹窗 → 单事务软删 → 反馈并重搜。
  Future<void> _deleteSelected() async {
    final s = stringsOf(context);
    final ids = _selected.toList();
    if (ids.isEmpty || _busy) return;
    for (final row in _selectedRows()) {
      final reason = _deleteBlockedReason(row, s);
      if (reason != null) {
        _snack(reason);
        return;
      }
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(s.delete),
        content: Text(s.searchBatchDeleteConfirm(ids.length)),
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
      final delete = widget.deleteDetails;
      if (delete != null) {
        await delete(ids);
      } else {
        await softDeleteDetails(ids: Int64List.fromList(ids));
      }
      if (!mounted) return;
      setState(() {
        _busy = false;
        _batch = false;
        _selected.clear();
      });
      _snack(s.searchBatchDeleteDone(ids.length));
      await _search();
    } catch (e) {
      if (!mounted) return;
      setState(() => _busy = false);
      _snack(userError(e, s, fallback: s.msgDeleteFailed));
      await _search();
    }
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
    final selectableIds = _selectableIds();
    final allSelected =
        selectableIds.isNotEmpty && selectableIds.every(_selected.contains);
    return PopScope(
      canPop: !_batch,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        _exitBatch();
      },
      child: Scaffold(
        appBar: AppBar(
          titleSpacing: _batch ? null : 0,
          title: _batch
              ? Text(s.selectedCount(_selected.length))
              : TextField(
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
          actions: _batch
              ? <Widget>[
                  TextButton(
                    onPressed: selectableIds.isEmpty || _busy
                        ? null
                        : _toggleSelectAll,
                    child: Text(allSelected ? s.clear : s.selectAll),
                  ),
                  TextButton(
                    onPressed: _busy ? null : _exitBatch,
                    child: Text(s.cancel),
                  ),
                ]
              : <Widget>[
                  if (_results.isNotEmpty)
                    IconButton(
                      key: const Key('searchBatchEnter'),
                      icon: const Icon(Icons.checklist),
                      tooltip: s.batchManage,
                      onPressed: _enterBatchMode,
                    ),
                  IconButton(
                    icon: Icon(
                      filterActive
                          ? Icons.filter_alt
                          : Icons.filter_alt_outlined,
                    ),
                    tooltip: s.searchFilterTitle,
                    onPressed: _openFilter,
                  ),
                ],
        ),
        bottomNavigationBar: _batch ? _batchBar(s) : null,
        body: ResponsiveBody(child: _body(s)),
      ),
    );
  }

  Widget _batchBar(RstarStrings s) {
    final scheme = Theme.of(context).colorScheme;
    return Material(
      key: const Key('searchBatchBar'),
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
              const SizedBox(width: Tokens.s8),
              IconButton(
                key: const Key('searchBatchDelete'),
                tooltip: s.delete,
                style: IconButton.styleFrom(foregroundColor: scheme.error),
                icon: const Icon(Icons.delete_outline, size: Tokens.iconMd),
                onPressed: _selected.isEmpty || _busy ? null : _deleteSelected,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _body(RstarStrings s) {
    if (_error != null) return _errorView(s);
    if (_info == null || _query == null) {
      return const Center(child: CircularProgressIndicator());
    }
    final chipStrip = _filterChipStrip(s);
    final keyword = _controller.text.trim();
    final filterActive = !isSearchFilterEmpty(_query!.filter);
    if (keyword.isEmpty && !filterActive) {
      if (chipStrip == null) return _hintView(s);
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          chipStrip,
          Expanded(child: _hintView(s)),
        ],
      );
    }
    if (_searching && _results.isEmpty) {
      final spinner = const Center(child: CircularProgressIndicator());
      if (chipStrip == null) return spinner;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          chipStrip,
          Expanded(child: spinner),
        ],
      );
    }
    if (_results.isEmpty) {
      final empty = EmptyState(
        message: s.searchNoResult,
        action: OutlinedButton(
          onPressed: _clearAll,
          style: OutlinedButton.styleFrom(
            minimumSize: const Size(0, Tokens.touchTarget),
          ),
          child: Text(s.clearFilters),
        ),
      );
      if (chipStrip == null) return empty;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          chipStrip,
          Expanded(child: empty),
        ],
      );
    }
    final result = _resultView(s);
    if (chipStrip == null) return result;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        chipStrip,
        Expanded(child: result),
      ],
    );
  }

  /// 顶部可移除筛选与目标账本芯片条（B11-1；无条件且未切账本时返回 null）。
  Widget? _filterChipStrip(RstarStrings s) {
    final info = _info;
    final query = _query;
    if (info == null || query == null) return null;
    final f = query.filter;
    final currency = _targetCurrencyOf(context);
    final chips = <(String, String, VoidCallback)>[];

    if (query.bookId != info.bookId) {
      final bookLabel = query.bookName.isEmpty
          ? '#${query.bookId}'
          : query.bookName;
      final label = s.filterBookChipPrefix(bookLabel);
      chips.add((
        'book',
        label,
        () => _updateQuery(
          SearchFilterResult(
            filter: _copyFilter(f, groupId: 0, categoryId: 0, accountId: 0),
            bookId: info.bookId,
            bookName: info.bookName,
            currency: displayCurrencyForAppInfo(info),
          ),
          reloadBook: true,
        ),
      ));
    }

    if (f.minCents > 0 || f.maxCents > 0) {
      final minStr = f.minCents > 0
          ? moneyTextOf(f.minCents.toInt(), currency: currency)
          : '';
      final maxStr = f.maxCents > 0
          ? moneyTextOf(f.maxCents.toInt(), currency: currency)
          : '';
      final label = minStr.isNotEmpty && maxStr.isNotEmpty
          ? '$minStr - $maxStr'
          : (minStr.isNotEmpty ? '>= $minStr' : '<= $maxStr');
      chips.add((
        'amount',
        label,
        () => _updateQuery(
          SearchFilterResult(
            filter: _copyFilter(f, minCents: 0, maxCents: 0),
            bookId: query.bookId,
            bookName: query.bookName,
            currency: query.currency,
            categoryName: query.categoryName,
            accountName: query.accountName,
          ),
        ),
      ));
    }

    if (f.startMs > 0 || f.endMs > 0) {
      final startStr = f.startMs > 0 ? _dateText(f.startMs.toInt()) : '';
      final endStr = f.endMs > 0 ? _dateText(f.endMs.toInt() - 1) : '';
      final label = startStr.isNotEmpty && endStr.isNotEmpty
          ? '$startStr ~ $endStr'
          : (startStr.isNotEmpty ? '>= $startStr' : '<= $endStr');
      chips.add((
        'date',
        label,
        () => _updateQuery(
          SearchFilterResult(
            filter: _copyFilter(f, startMs: 0, endMs: 0),
            bookId: query.bookId,
            bookName: query.bookName,
            currency: query.currency,
            categoryName: query.categoryName,
            accountName: query.accountName,
          ),
        ),
      ));
    }

    if (f.categoryId > 0 || f.groupId > 0) {
      final label = query.categoryName.isNotEmpty
          ? query.categoryName
          : s.filterCategory;
      chips.add((
        'category',
        label,
        () => _updateQuery(
          SearchFilterResult(
            filter: _copyFilter(f, groupId: 0, categoryId: 0),
            bookId: query.bookId,
            bookName: query.bookName,
            currency: query.currency,
            accountName: query.accountName,
          ),
        ),
      ));
    }

    if (f.accountId > 0) {
      final label = query.accountName.isNotEmpty
          ? query.accountName
          : s.filterAccount;
      chips.add((
        'account',
        label,
        () => _updateQuery(
          SearchFilterResult(
            filter: _copyFilter(f, accountId: 0),
            bookId: query.bookId,
            bookName: query.bookName,
            currency: query.currency,
            categoryName: query.categoryName,
          ),
        ),
      ));
    }

    if (f.bxState != -1) {
      final label = f.bxState == 1
          ? s.bxPending
          : (f.bxState == 2 ? s.bxDone : s.bxNot);
      chips.add((
        'bx',
        label,
        () => _updateQuery(
          SearchFilterResult(
            filter: _copyFilter(f, bxState: -1),
            bookId: query.bookId,
            bookName: query.bookName,
            currency: query.currency,
            categoryName: query.categoryName,
            accountName: query.accountName,
          ),
        ),
      ));
    }

    if (f.hasPhoto) {
      chips.add((
        'hasPhoto',
        s.attrHasPhoto,
        () => _updateQuery(
          SearchFilterResult(
            filter: _copyFilter(f, hasPhoto: false),
            bookId: query.bookId,
            bookName: query.bookName,
            currency: query.currency,
            categoryName: query.categoryName,
            accountName: query.accountName,
          ),
        ),
      ));
    }

    if (f.hasRefund) {
      chips.add((
        'hasRefund',
        s.attrHasRefund,
        () => _updateQuery(
          SearchFilterResult(
            filter: _copyFilter(f, hasRefund: false),
            bookId: query.bookId,
            bookName: query.bookName,
            currency: query.currency,
            categoryName: query.categoryName,
            accountName: query.accountName,
          ),
        ),
      ));
    }

    if (f.hasPreferential) {
      chips.add((
        'hasDiscount',
        s.attrHasDiscount,
        () => _updateQuery(
          SearchFilterResult(
            filter: _copyFilter(f, hasPreferential: false),
            bookId: query.bookId,
            bookName: query.bookName,
            currency: query.currency,
            categoryName: query.categoryName,
            accountName: query.accountName,
          ),
        ),
      ));
    }

    if (f.notIncludeOnly) {
      chips.add((
        'notInclude',
        s.attrExcludeBudget,
        () => _updateQuery(
          SearchFilterResult(
            filter: _copyFilter(f, notIncludeOnly: false),
            bookId: query.bookId,
            bookName: query.bookName,
            currency: query.currency,
            categoryName: query.categoryName,
            accountName: query.accountName,
          ),
        ),
      ));
    }

    if (chips.isEmpty) return null;
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      key: const Key('searchFilterChipStrip'),
      padding: const EdgeInsets.fromLTRB(Tokens.s12, Tokens.s8, Tokens.s12, 0),
      child: Wrap(
        spacing: Tokens.s8,
        runSpacing: Tokens.s4,
        children: <Widget>[
          for (final (id, label, onRemove) in chips)
            Container(
              key: Key('searchFilterChip-$id'),
              decoration: BoxDecoration(
                color: scheme.surfaceContainerHighest,
                borderRadius: Tokens.brFull,
                border: Border.all(
                  color: scheme.outlineVariant,
                  width: Tokens.borderWidth,
                ),
              ),
              padding: const EdgeInsets.only(left: Tokens.s12),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Flexible(
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: Tokens.fontCaption,
                        color: scheme.onSurface,
                      ),
                    ),
                  ),
                  IconButton(
                    key: Key('searchFilterChipRemove-$id'),
                    tooltip: s.removeFilterChipTooltip(label),
                    onPressed: onRemove,
                    padding: const EdgeInsets.all(Tokens.s4),
                    constraints: const BoxConstraints(
                      minWidth: Tokens.touchTarget,
                      minHeight: Tokens.touchTarget,
                    ),
                    icon: Icon(
                      Icons.close,
                      size: Tokens.iconSm,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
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

  /// 结果态：「共 N 笔 · 计入支出 x.xx · 计入收入 y.yy」+ 结果行（320dp 自适应折行）。
  ///
  /// 结果行按视口懒构建：`SliverList.builder` 只为可见区 + cacheExtent 内的行
  /// 创建 widget/状态，不随 `_results` 总量增长（图片缩略图接入后不会一次解码全部行）。
  Widget _resultView(RstarStrings s) {
    final scheme = Theme.of(context).colorScheme;
    final currency = _targetCurrencyOf(context);
    final labelStyle = TextStyle(
      fontSize: Tokens.fontLabel,
      color: scheme.onSurfaceVariant,
    );
    Widget statItem(String label, int cents, MoneyKind kind, Key key) => Wrap(
      key: key,
      spacing: Tokens.s4,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: <Widget>[
        Text(label, style: labelStyle),
        MoneyText(cents, size: MoneySize.label, kind: kind, currency: currency),
      ],
    );
    // 行内容宽 W = 视口宽 − SliverPadding s16×2 − DetailRow s16×2（320dp 屏为 256）。
    return AmountColumnLayout(
      horizontalPadding: Tokens.s16 * 4,
      leadingFixed: _batch
          ? Tokens.touchTarget + Tokens.s12
          : Tokens.avatarMd + Tokens.s12,
      trailingSlotWidth: 0,
      amountStrings: <String>[
        for (final detail in _results) _resultAmountSample(detail, currency),
      ],
      currency: currency,
      amountStyle: amountColumnBodyStyle(context),
      builder:
          (
            BuildContext context,
            double amountColumnWidth,
            double rowContentWidth,
          ) {
            return CustomScrollView(
              controller: _scroll,
              slivers: <Widget>[
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(
                    Tokens.s16,
                    Tokens.s8,
                    Tokens.s16,
                    0,
                  ),
                  sliver: SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: Tokens.s8),
                      child: Wrap(
                        key: const Key('searchSummaryHeader'),
                        spacing: Tokens.s12,
                        runSpacing: Tokens.s4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: <Widget>[
                          Text(
                            s.searchResultSummary(_totalCount),
                            style: labelStyle,
                          ),
                          statItem(
                            s.searchCountedExpense,
                            _expenseCents,
                            MoneyKind.expense,
                            const Key('searchCountedExpenseStat'),
                          ),
                          statItem(
                            s.searchCountedIncome,
                            _incomeCents,
                            MoneyKind.income,
                            const Key('searchCountedIncomeStat'),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                SliverPadding(
                  padding: const EdgeInsets.symmetric(horizontal: Tokens.s16),
                  sliver: SliverList.builder(
                    itemCount: _results.length,
                    itemBuilder: (context, index) =>
                        _resultRow(index, amountColumnWidth: amountColumnWidth),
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
          },
    );
  }

  /// 结果行金额采样文本：与 [DetailListRow] 内 [DetailRow]/[MoneyText] 同口径。
  String _resultAmountSample(DetailDto detail, CurrencyInfo currency) {
    final kind = switch (detail.sign) {
      '-' => MoneyKind.expense,
      '+' => MoneyKind.income,
      _ => MoneyKind.neutral,
    };
    return detailRowAmountText(
      detail,
      amountCents: detail.amountCents,
      amountKind: kind,
      signed: kind != MoneyKind.neutral,
      currency: currency,
    );
  }

  /// 单条结果行：逐行拼出结果卡的表面/发丝线/圆角/分隔线与分层阴影。
  ///
  /// sliver 无法让外层 `AppCard` 跨行绘制，所以把卡片外观下沉到每一行：首行上圆角、
  /// 末行下圆角，左右各 1px 发丝线，分隔线随行绘制。阴影也按行平铺——行间部分被
  /// 相邻行的不透明表面盖住，只在外轮廓露出；深色主题的阴影列表为空。
  Widget _resultRow(int index, {required double amountColumnWidth}) {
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
        styles: _catStyles,
        selectable: _batch,
        selected: _selected.contains(detail.id.toInt()),
        onSelectChanged: _batch
            ? () => _toggleSelected(detail.id.toInt())
            : null,
        photos: photos,
        onPhotoTap: _batch || photos.isEmpty
            ? null
            : (index) => _openPhotoViewer(detail, photos, index),
        onTap: _batch
            ? () => _toggleSelected(detail.id.toInt())
            : (detailEditable(detail.detailType)
                  ? () => _openDetail(detail.id)
                  : null),
        onLongPress: _batch ? null : () => _enterBatch(detail),
        amountColumnWidth: amountColumnWidth,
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
