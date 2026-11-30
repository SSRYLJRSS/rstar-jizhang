// 全局搜索页（WP-19）：规格 `docs/ui-spec/05-spec-list-search.md` §3 / 原版 26-search。
//
// 结构：
//   AppBar  ← [请输入关键字 ______ ✕] ……  漏斗（高级筛选）
//   提示态  可输入金额、类别、标签、商家和备注 / 点击右上角漏斗可进行高级筛选
//           + 最近备注 chips（`recent_remarks`，点一下即搜）
//   结果态  「共 N 笔 · 合计 x.xx」 + 与明细列表同样的行（[DetailListRow]），点击进编辑
//
// 口径：
// - 输入 300ms 防抖 → `searchDetailsPage(keyword, filter, limit, offset)`（Rust 侧 SQL，
//   含金额表达式解析）；滚动到底继续取下一页，合计/命中数始终取全量（RP-33）；
// - 金额表达式（`>100` / `=88.5` / `<=50`）原样透传，Dart 不解析；
// - 高级筛选结果由 [SearchFilterPage] 回传（过滤器 + 账本），本页不造 SQL。
library;

import 'dart:async';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show Int64List;
import 'package:material_ui/material_ui.dart';

import '../db.dart';
import '../design/components/app_card.dart';
import '../design/components/empty_state.dart';
import '../design/components/money_text.dart';
import '../design/components/section_header.dart';
import '../design/tokens.dart';
import '../format.dart';
import '../l10n.dart';
import '../rust/api.dart';
import 'list_page.dart' show DetailListRow;
import 'search_filter_page.dart';

/// 单页条数（bridge `search_details_page` 的 limit；滚动到底继续取下一页）。
const int _searchPageSize = 200;

/// 输入防抖时长（规格 §3：300ms）。
const Duration _searchDebounce = Duration(milliseconds: 300);

/// 搜索分页取数（生产走 bridge；测试可注入假实现验证加载/失败/翻页）。
typedef SearchPageLoader =
    Future<SearchPageDto> Function(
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
  });

  /// 分页取数（null = 调用 bridge `searchDetailsPage`）。
  final SearchPageLoader? loadPage;

  /// 预置账本信息（测试用；null = 启动时 `ensureDb()`）。
  final AppInfo? initialInfo;

  /// 单页条数（测试可缩小以避免构造上百行）。
  final int pageSize;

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

  /// 标签 id → 名称（`DetailDto` 只带 tag_ids）。
  Map<int, String> _tagNames = const <int, String>{};

  /// 最近备注（空输入态的 chips，原版为「最近搜索」，v1 无搜索历史表）。
  List<String> _recent = const <String>[];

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

  /// 打开库 → 取账本 / 标签字典 / 最近备注 → 组装默认（全不限制）过滤条件。
  Future<void> _bootstrap() async {
    try {
      final injected = widget.initialInfo;
      final info = injected ?? await ensureDb();
      final tags = injected == null
          ? await listTags(bookId: info.bookId)
          : const <TagDto>[];
      final recent = injected == null
          ? await recentRemarks(bookId: info.bookId, limit: 12)
          : const <String>[];
      if (!mounted) return;
      setState(() {
        _info = info;
        _tagNames = <int, String>{for (final t in tags) t.id: t.name};
        _recent = recent;
        _query = SearchFilterResult(
          filter: _defaultFilter(),
          bookId: info.bookId,
          bookName: info.bookName,
        );
        _error = null;
      });
      // 用户可能在字典加载完成前已经输入（autofocus 即弹键盘），补一次搜索
      if (_controller.text.trim().isNotEmpty) await _search();
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = e.toString());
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
    tagIds: Int64List(0),
    memberIds: Int64List(0),
    shopId: 0,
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
    _search();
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
        _totalCents = page.totalAmountCents;
        _hasMore = page.hasMore && page.rows.isNotEmpty;
        _searching = false;
      });
    } catch (e) {
      if (!mounted || token != _seq) return;
      setState(() {
        _error = e.toString();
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
        _totalCents = page.totalAmountCents;
        // 空页/没有新增（后端并发变化）时停止，避免原地重复请求
        _hasMore = page.hasMore && page.rows.isNotEmpty;
        _loadingMore = false;
      });
    } catch (e) {
      if (!mounted || token != _seq) return;
      setState(() {
        _loadMoreError = e.toString();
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

  /// 点「最近备注」chip：填入关键字并立即搜。
  void _useRecent(String text) {
    _controller.text = text;
    _controller.selection = TextSelection.collapsed(offset: text.length);
    setState(() {});
    _submit();
  }

  /// 打开高级筛选，回传后按新条件重搜（换账本时同时刷新标签字典）。
  Future<void> _openFilter() async {
    final query = _query;
    if (query == null) return;
    final result = await Navigator.of(context).push<SearchFilterResult>(
      MaterialPageRoute<SearchFilterResult>(
        builder: (_) => SearchFilterPage(initial: query),
      ),
    );
    if (result == null || !mounted) return;
    if (result.bookId != query.bookId) {
      final tags = await listTags(bookId: result.bookId);
      if (!mounted) return;
      _tagNames = <int, String>{for (final t in tags) t.id: t.name};
    }
    setState(() => _query = result);
    await _search();
  }

  /// 点结果行进编辑；返回 true（改过）则重搜。
  Future<void> _openDetail(int id) async {
    final saved = await Navigator.of(context)
        .pushNamed('/create', arguments: id);
    if (saved == true && mounted) await _search();
  }

  /// 明细的标签名（未知 id 丢弃；`tagIds` 元素是 BigInt，转 int 后查表）。
  List<String> _tagNamesOf(DetailDto detail) => <String>[
    for (final id in detail.tagIds)
      if (_tagNames[id.toInt()] != null) _tagNames[id.toInt()]!,
  ];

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
          decoration: InputDecoration(
            border: InputBorder.none,
            hintText: s.searchHint,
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
      return EmptyState(message: s.searchNoResult);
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

  /// 空输入态：两行提示 + 最近备注 chips（原版 26-search 的提示区位置）。
  Widget _hintView(RstarStrings s) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return ListView(
      padding: const EdgeInsets.fromLTRB(
        Tokens.s16,
        // 原版 26-search：提示区距顶栏约 120dp（617px / 2.75）
        Tokens.s32 * 3 + Tokens.s24,
        Tokens.s16,
        Tokens.s32,
      ),
      children: <Widget>[
        Text(
          s.searchTip,
          textAlign: TextAlign.center,
          style: theme.textTheme.bodyLarge?.copyWith(
            fontSize: Tokens.fontTitle,
            color: scheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: Tokens.s12),
        Text(
          s.searchTipFilter,
          textAlign: TextAlign.center,
          style: theme.textTheme.bodySmall?.copyWith(
            color: scheme.onSurfaceVariant,
          ),
        ),
        if (_recent.isNotEmpty) ...<Widget>[
          SectionHeader(
            s.recentRemarkTitle,
            padding: const EdgeInsets.fromLTRB(
              Tokens.s4,
              Tokens.s32,
              Tokens.s4,
              Tokens.s8,
            ),
          ),
          Wrap(
            spacing: Tokens.s8,
            runSpacing: Tokens.s8,
            children: <Widget>[
              for (final remark in _recent)
                PillChip(
                  label: remark,
                  selected: false,
                  onTap: () => _useRecent(remark),
                ),
            ],
          ),
        ],
      ],
    );
  }

  /// 结果态：「共 N 笔 · 合计 x.xx」+ 结果行（与明细列表同样的行样式）。
  Widget _resultView(RstarStrings s) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return ListView(
      controller: _scroll,
      padding: const EdgeInsets.fromLTRB(
        Tokens.s8,
        Tokens.s8,
        Tokens.s8,
        Tokens.s32,
      ),
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: Tokens.s4,
            vertical: Tokens.s8,
          ),
          child: Row(
            children: <Widget>[
              Text(
                '${s.searchResultSummary(_totalCount)} · ${s.totalLabel} ',
                style: TextStyle(
                  fontSize: Tokens.fontLabel,
                  color: scheme.onSurfaceVariant,
                ),
              ),
              MoneyText(_totalCents, size: MoneySize.label),
            ],
          ),
        ),
        AppCard(
          padding: EdgeInsets.zero,
          child: Column(
            children: <Widget>[
              for (var i = 0; i < _results.length; i++) ...<Widget>[
                if (i > 0)
                  Divider(
                    height: Tokens.dividerThickness,
                    thickness: Tokens.dividerThickness,
                    indent: Tokens.s16,
                    endIndent: Tokens.s16,
                    color: scheme.outlineVariant,
                  ),
                DetailListRow(
                  detail: _results[i],
                  tagNames: _tagNamesOf(_results[i]),
                  onTap: detailEditable(_results[i].detailType)
                      ? () => _openDetail(_results[i].id)
                      : null,
                ),
              ],
            ],
          ),
        ),
        if (_loadingMore)
          const Padding(
            padding: EdgeInsets.all(Tokens.s16),
            child: Center(child: CircularProgressIndicator()),
          )
        else if (_loadMoreError != null)
          Padding(
            padding: const EdgeInsets.all(Tokens.s8),
            child: Center(
              child: TextButton(
                onPressed: _loadNextPage,
                child: Text(s.retry),
              ),
            ),
          ),
      ],
    );
  }
}
