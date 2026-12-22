// 高级筛选页（WP-19 / UI-05）：规格 `docs/ui-migration-v5/02-page-specs.md` §4.2。
//
// 结构（首屏只放时间、金额、分类、账户；其余收进「更多条件」）：
//   金额区间   最低金额 － 最高金额（点按弹输入 Sheet；min>max 行内报错并禁用应用）
//   日期区间   起始日期 － 截止日期（Material 日历；起始晚于截止行内红字并禁用应用）
//   快捷日期   全部 / 今天 / 本周 / 本月 / 上月 / 近三月 / 本年 / 近7天（胶囊）
//   首屏择项   账本 / 分类 / 账户（PickerSheet）
//   更多条件   属性 chips + 报销（默认折叠）
//   底栏       重置 ｜ 查看 N 笔（N 来自同条件全量 totalCount）
//
// 口径：
// - 过滤条件一率落 `SearchFilterDto`（Rust 侧 SQL），Dart 不自造查询；
// - 金额 i64 分、时间毫秒 UTC；日期快捷区间用本地日历边界（展示口径，Rust 按时区归窗）；
// - `SearchFilterDto` 不含账本，故本页返回 [SearchFilterResult]（过滤器 + 目标账本）；
// - 「查看 N 笔」只读 `SearchPageDto.totalCount`，不累加当前页，也不伪造收支分项。
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../amount.dart' show tryParseAmountText;
import '../currency.dart';
import '../design/components/money_text.dart';
import '../db.dart';
import '../design/components/app_card.dart';
import '../design/components/grouped_list_tile.dart';
import '../design/components/picker_sheet.dart';
import '../design/components/pill_tabs.dart';
import '../design/tokens.dart';
import '../format.dart';
import '../l10n.dart';
import '../rust/api.dart';
import '../saved_filter_store.dart';
import '../record/model/record_models.dart';
import '../record/pickers/account_picker.dart';
import '../record/pickers/category_picker.dart';
import 'create/attr_picker_sheets.dart';
import 'create/record_model_adapters.dart';
import '../design/components/responsive_body.dart';

/// 高级筛选页的字典数据（分类树 / 账户 / 账本；币种字段保留兼容测试夹具，页面不使用）。
///
/// ADR-0081 后标签/商家/成员分摊字段已退场；测试可注入合成字典，避免依赖 bridge。
class SearchFilterData {
  /// 创建字典数据。
  const SearchFilterData({
    this.tree = const <CategoryGroupTreeDto>[],
    this.accounts = const <AccountDto>[],
    this.currencies = const <CurrencyDto>[],
    this.books = const <BookDto>[],
  });

  /// 分类树（支出 + 收入）。
  final List<CategoryGroupTreeDto> tree;

  /// 账户。
  final List<AccountDto> accounts;

  /// 币种（兼容测试夹具；筛选页不再展示币种筛选）。
  final List<CurrencyDto> currencies;

  /// 账本列表（用于按目标账本有效显示币种解析金额区间小数位）。
  final List<BookDto> books;
}

/// 字典加载（生产走现有 list* 接口；测试注入）。
typedef SearchFilterDataLoader = Future<SearchFilterData> Function(
  int bookId,
  String bookName,
);

/// 同条件全量笔数（生产走 `searchDetailsPage` 的 `totalCount`；测试注入）。
typedef SearchFilterCountLoader = Future<int> Function(
  int bookId,
  SearchFilterDto filter,
);

/// 高级筛选结果：过滤器 + 目标账本。
///
/// `SearchFilterDto` 里没有账本字段（账本是 `search_details` 的独立入参），
/// 因此本页把「用户选的账本」一并回传，搜索页据此换库重查。
class SearchFilterResult {
  /// 创建筛选结果。
  const SearchFilterResult({
    required this.filter,
    required this.bookId,
    required this.bookName,
    this.currency,
    this.categoryName = '',
    this.accountName = '',
  });

  /// 过滤条件（Rust 侧解析）。
  final SearchFilterDto filter;

  /// 目标账本 id。
  final int bookId;

  /// 目标账本名（择项行右侧回显）。
  final String bookName;

  /// 目标账本有效显示币种（只用于小数位；旧构造未传时搜索页回退当前作用域）。
  final CurrencyInfo? currency;

  /// 已选分类回显名（供搜索页筛选芯片条展示；可选）。
  final String categoryName;

  /// 已选账户回显名（供搜索页筛选芯片条展示；可选）。
  final String accountName;
}

/// 过滤器是否「全不限制」（用于判断搜索页是否进入提示态）。
///
/// 与 Rust `SearchFilterDto::default()` 同口径：id/金额/时间为 0，
/// 币种与报销态为 -1，属性全 false。
bool isSearchFilterEmpty(SearchFilterDto f) =>
    f.minCents == 0 &&
    f.maxCents == 0 &&
    f.startMs == 0 &&
    f.endMs == 0 &&
    f.groupId == 0 &&
    f.categoryId == 0 &&
    f.accountId == 0 &&
    f.currencyId == -1 &&
    f.bxState == -1 &&
    !f.hasPhoto &&
    !f.hasRefund &&
    !f.hasPreferential &&
    !f.notIncludeOnly;

/// 高级筛选页。
class SearchFilterPage extends StatefulWidget {
  /// 创建高级筛选页。
  const SearchFilterPage({
    super.key,
    required this.initial,
    this.loadData,
    this.loadCount,
    this.loadBooks,
    this.savedFilterStore,
  });

  /// 进入时的初始条件（搜索页当前状态）。
  final SearchFilterResult initial;

  /// 字典加载（null = 调用现有 list* 接口）。
  final SearchFilterDataLoader? loadData;

  /// 同条件全量笔数（null = 调用 `searchDetailsPage` 取 `totalCount`）。
  final SearchFilterCountLoader? loadCount;

  /// 账本列表加载（仅 `_pickBook` 字典无账本时调用；测试可注入故障）。
  final Future<List<BookDto>> Function()? loadBooks;

  /// 常用筛选存储（测试可注入；null = config 键）。
  final SavedFilterStore? savedFilterStore;

  @override
  State<SearchFilterPage> createState() => _SearchFilterPageState();
}

class _SearchFilterPageState extends State<SearchFilterPage> {
  late final SavedFilterStore _savedStore =
      widget.savedFilterStore ?? SavedFilterStore();

  /// 日期快捷档（与 [PillTabs] 下标一致）。
  static const int _presetAll = 0;

  /// 日期快捷档数量（全部/今天/本周/本月/上月/近三月/本年/近7天）。
  ///
  /// 不能在 initState 里用 `_presetLabels()` 数长度（那里不可读 Localizations）。
  static const int _presetCount = 8;

  // ---- 金额 / 时间 ----
  int _minCents = 0;
  int _maxCents = 0;
  int _startMs = 0;
  int _endMs = 0;

  /// 日期快捷档（-1 = 自定义区间，无胶囊选中）。
  int _preset = _presetAll;

  // ---- 属性 ----
  bool _hasPhoto = false;
  bool _hasRefund = false;
  bool _hasDiscount = false;
  bool _notInclude = false;

  // ---- 择项 id（0 / -1 表示不限制，口径同 SearchFilterDto） ----
  int _groupId = 0;
  int _categoryId = 0;
  int _accountId = 0;
  int _bxState = -1;

  /// 账本（筛选库）。
  int _bookId = 0;
  String _bookName = '';

  // ---- 回显名（字典加载后解析） ----
  String _categoryName = '';
  String _accountName = '';

  // ---- 字典 ----
  List<RecordCategoryGroup> _tree = const <RecordCategoryGroup>[];
  List<RecordAccount> _accounts = const <RecordAccount>[];
  List<BookDto> _books = const <BookDto>[];

  bool _loading = true;
  String? _error;

  /// 「更多条件」是否展开（属性 / 报销）。
  bool _moreOpen = false;

  /// 同条件全量笔数（null = 尚未取到，按钮回退为「确定」）。
  int? _count;

  /// 笔数请求代次（丢弃过期响应）。
  int _countSeq = 0;

  /// 笔数防抖（连续改条件时只查一次）。
  Timer? _countTimer;

  static const Duration _countDebounce = Duration(milliseconds: 250);

  @override
  void initState() {
    super.initState();
    _bookId = widget.initial.bookId;
    _bookName = widget.initial.bookName;
    _categoryName = widget.initial.categoryName;
    _accountName = widget.initial.accountName;
    _applyFilter(widget.initial.filter);
    _load();
  }

  @override
  void dispose() {
    _countTimer?.cancel();
    super.dispose();
  }

  /// 把外部过滤器灌入本页状态（进入时回填）。
  void _applyFilter(SearchFilterDto f) {
    _minCents = f.minCents;
    _maxCents = f.maxCents;
    _startMs = f.startMs;
    _endMs = f.endMs;
    _preset = _matchPreset(f.startMs, f.endMs);
    _hasPhoto = f.hasPhoto;
    _hasRefund = f.hasRefund;
    _hasDiscount = f.hasPreferential;
    _notInclude = f.notIncludeOnly;
    _groupId = f.groupId;
    _categoryId = f.categoryId;
    _accountId = f.accountId;
    _bxState = f.bxState;
  }

  /// 反查日期区间是否命中某个快捷档（命中则回显胶囊）。
  int _matchPreset(int startMs, int endMs) {
    for (var i = 0; i < _presetCount; i++) {
      final (start, end) = _presetRange(i);
      if (start == startMs && end == endMs) return i;
    }
    return -1;
  }

  /// 加载账本维度字典（分类树取支出 + 收入两棵，搜索跨类型）。
  Future<void> _load() async {
    try {
      final SearchFilterData data;
      final loader = widget.loadData;
      if (loader != null) {
        data = await loader(_bookId, _bookName.isEmpty ? 'current' : _bookName);
      } else {
        var bookId = _bookId;
        var bookName = _bookName;
        if (bookId <= 0) {
          final info = await ensureDb();
          bookId = info.bookId;
          bookName = info.bookName;
        }
        final expenseTree = await listCategoryTree(
          bookId: bookId,
          storageType: 0,
        );
        final incomeTree = await listCategoryTree(
          bookId: bookId,
          storageType: 1,
        );
        var books = const <BookDto>[];
        try {
          books = await listBooks();
        } catch (_) {
          // 账本列表失败不阻断筛选页；金额区间退回当前作用域币种。
        }
        data = SearchFilterData(
          tree: <CategoryGroupTreeDto>[...expenseTree, ...incomeTree],
          accounts: await listAccounts(bookId: bookId),
          books: books,
        );
        _bookId = bookId;
        _bookName = bookName;
      }
      if (!mounted) return;
      final tree = recordTreeFromDto(data.tree);
      final accounts = recordAccountsFromDto(data.accounts);
      setState(() {
        _tree = tree;
        _accounts = accounts;
        if (data.books.isNotEmpty) _books = data.books;
        _loading = false;
        _error = null;
        _resolveNames();
      });
      _scheduleCount();
    } catch (e) {
      if (!mounted) return;
      final s = stringsOf(context);
      setState(() {
        _error = userError(e, s, fallback: s.loadFailed);
        _loading = false;
      });
    }
  }

  /// 金额区间是否非法（最低金额高于最高金额）。
  bool get _amountRangeInvalid =>
      _minCents > 0 && _maxCents > 0 && _minCents > _maxCents;

  /// 日期区间是否非法（起始日期晚于截止日期；_endMs 为右开边界次日 0 点）。
  bool get _dateRangeInvalid =>
      _startMs > 0 && _endMs > 0 && _startMs > _endMs - 1;

  /// 任一区间校验非法时均禁用应用并暂停笔数查询。
  bool get _rangeInvalid => _amountRangeInvalid || _dateRangeInvalid;

  /// 条件变化后延迟刷新「查看 N 笔」（非法区间时不查）。
  void _scheduleCount() {
    _countTimer?.cancel();
    if (_rangeInvalid) {
      _countSeq++;
      if (_count != null) setState(() => _count = null);
      return;
    }
    _countTimer = Timer(_countDebounce, _refreshCount);
  }

  /// 取同条件全量笔数（来自接口 totalCount，不用当前页累加）。
  Future<void> _refreshCount() async {
    final bookId = _bookId;
    if (bookId <= 0 || _loading) return;
    final token = ++_countSeq;
    try {
      final count = await _fetchCount(bookId, _buildFilter());
      if (!mounted || token != _countSeq) return;
      setState(() => _count = count);
    } catch (_) {
      if (!mounted || token != _countSeq) return;
      // 取不到笔数不影响筛选本身：按钮回退为「确定」。
      setState(() => _count = null);
    }
  }

  /// 查询笔数（测试可注入 [SearchFilterPage.loadCount]）。
  Future<int> _fetchCount(int bookId, SearchFilterDto filter) {
    final loader = widget.loadCount;
    if (loader != null) return loader(bookId, filter);
    return searchDetailsPage(
      bookId: bookId,
      keyword: '',
      filter: filter,
      limit: 1,
      offset: 0,
    ).then((page) => page.totalCount);
  }

  /// 修改筛选条件：重建界面并刷新笔数。
  void _changed(VoidCallback mutate) {
    setState(mutate);
    _scheduleCount();
  }

  /// 用字典把已选 id 解析成回显名（进入时 / 换账本后都要跑一次）。
  void _resolveNames() {
    for (final group in _tree) {
      for (final category in group.categories) {
        if (category.id == _categoryId) _categoryName = category.name;
      }
      if (group.id == _groupId) {
        _categoryName = _categoryName.isEmpty ? group.name : _categoryName;
      }
    }
    for (final account in _accounts) {
      if (account.id == _accountId) _accountName = account.name;
    }
  }

  /// 换账本：清空依赖旧库的选择并重载字典。
  Future<void> _switchBook(BookDto book) async {
    if (book.id == _bookId) return;
    setState(() {
      _bookId = book.id;
      _bookName = book.name;
      _groupId = 0;
      _categoryId = 0;
      _accountId = 0;
      _categoryName = '';
      _accountName = '';
      _count = null;
      _loading = true;
    });
    await _load();
  }

  // ==========================================================================
  // 日期快捷区间
  // ==========================================================================

  List<String> _presetLabels() {
    final s = stringsOf(context);
    return <String>[
      s.all,
      s.todayMarker,
      s.dateThisWeek,
      s.dateThisMonth,
      s.dateLastMonth,
      s.dateLast3Months,
      s.dateThisYear,
      s.dateLast7Days,
    ];
  }

  /// 第 [index] 档的 `[startMs, endMs)`（0/0 = 不限制）。
  (int, int) _presetRange(int index) {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    int ms(DateTime t) => t.millisecondsSinceEpoch;
    switch (index) {
      case 0:
        return (0, 0);
      case 1: // 今天
        return (ms(today), ms(DateTime(now.year, now.month, now.day + 1)));
      case 2: // 本周（周一起）
        final monday = DateTime(
          now.year,
          now.month,
          now.day - (now.weekday - DateTime.monday),
        );
        return (
          ms(monday),
          ms(DateTime(monday.year, monday.month, monday.day + 7)),
        );
      case 3: // 本月
        return (
          ms(DateTime(now.year, now.month)),
          ms(DateTime(now.year, now.month + 1)),
        );
      case 4: // 上月
        return (
          ms(DateTime(now.year, now.month - 1)),
          ms(DateTime(now.year, now.month)),
        );
      case 5: // 近三月（含本月）
        return (
          ms(DateTime(now.year, now.month - 2)),
          ms(DateTime(now.year, now.month + 1)),
        );
      case 6: // 本年
        return (ms(DateTime(now.year)), ms(DateTime(now.year + 1)));
      default: // 近7天
        return (
          ms(DateTime(now.year, now.month, now.day - 6)),
          ms(DateTime(now.year, now.month, now.day + 1)),
        );
    }
  }

  /// 应用快捷档（0 = 全部 → 清空区间）。
  void _applyPreset(int index) {
    final (start, end) = _presetRange(index);
    _changed(() {
      _preset = index;
      _startMs = start;
      _endMs = end;
    });
  }

  // ==========================================================================
  // 交互
  // ==========================================================================

  /// 当前筛选账本的有效显示币种（目标书用 displayCurrencyForBook；
  /// 未取到账本列表时退回根作用域）。
  CurrencyInfo? _currencyOfBook() {
    for (final b in _books) {
      if (b.id.toInt() == _bookId) return displayCurrencyForBookDto(b);
    }
    return CurrencyScope.maybeCurrencyOf(context);
  }

  /// 编辑金额下限 / 上限（Sheet 内 TextField，IME 避让交给 PickerSheet）。
  Future<void> _editAmount({required bool isMin}) async {
    final s = stringsOf(context);
    final current = isMin ? _minCents : _maxCents;
    final cents = await PickerSheet.show<int>(
      context: context,
      title: isMin ? s.minAmount : s.maxAmount,
      child: _AmountSheet(initialCents: current, currency: _currencyOfBook()),
    );
    if (cents == null || !mounted) return;
    _changed(() {
      if (isMin) {
        _minCents = cents;
      } else {
        _maxCents = cents;
      }
    });
  }

  /// 选起始 / 截止日期（本地日边界：起始含当天 0 点，截止含当天 23:59 → 次日 0 点）。
  Future<void> _pickDate({required bool isStart}) async {
    final now = DateTime.now();
    final firstDate = DateTime(2000);
    final lastDate = DateTime(2100);
    // 截止日内部存右开边界（次日 0 点），打开选择器前退 1ms 以回显正确日期。
    final rawMs = isStart ? _startMs : (_endMs > 0 ? _endMs - 1 : 0);
    var initial = rawMs > 0 ? DateTime.fromMillisecondsSinceEpoch(rawMs) : now;
    if (initial.isBefore(firstDate)) initial = firstDate;
    if (initial.isAfter(lastDate)) initial = lastDate;
    final picked = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: firstDate,
      lastDate: lastDate,
    );
    if (picked == null || !mounted) return;
    _changed(() {
      _preset = -1;
      final start = DateTime(picked.year, picked.month, picked.day);
      if (isStart) {
        _startMs = start.millisecondsSinceEpoch;
      } else {
        _endMs = DateTime(
          picked.year,
          picked.month,
          picked.day + 1,
        ).millisecondsSinceEpoch;
      }
    });
  }

  /// 类别选择（分类树含支出 + 收入两组）。
  Future<void> _pickCategory() async {
    final s = stringsOf(context);
    final choice = await CategoryPickerSheet.show(
      context: context,
      tree: _tree,
      groupId: _groupId,
      categoryId: _categoryId,
      title: s.filterCategory,
      canCreate: false,
    );
    if (choice == null || !mounted) return;
    _changed(() {
      _groupId = choice.groupId;
      _categoryId = choice.category.id;
      _categoryName = choice.category.name;
    });
  }

  /// 账户选择。
  Future<void> _pickAccount() async {
    final s = stringsOf(context);
    final picked = await AccountPickerSheet.show(
      context: context,
      accounts: _accounts,
      selectedId: _accountId,
      title: s.filterAccount,
    );
    final account = picked?.account;
    if (account == null || !mounted) return;
    _changed(() {
      _accountId = account.id;
      _accountName = account.name;
    });
  }

  /// 报销态选择（全部 / 待报销 / 已报销）。
  Future<void> _pickBxState() async {
    final s = stringsOf(context);
    final picked = await PickerSheet.show<int>(
      context: context,
      title: s.filterBx,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          for (final (value, label) in <(int, String)>[
            (-1, s.all),
            (1, s.bxPending),
            (2, s.bxDone),
          ])
            GroupedListTile(
              icon: Icons.receipt_long_outlined,
              title: label,
              trailing: _bxState == value
                  ? Icon(Icons.check, size: Tokens.iconMd)
                  : null,
              onTap: () => Navigator.of(context).pop(value),
            ),
        ],
      ),
    );
    if (picked == null || !mounted) return;
    _changed(() => _bxState = picked);
  }

  /// 单项清除分类筛选。
  void _clearCategory() {
    _changed(() {
      _groupId = 0;
      _categoryId = 0;
      _categoryName = '';
    });
  }

  /// 单项清除账户筛选。
  void _clearAccount() {
    _changed(() {
      _accountId = 0;
      _accountName = '';
    });
  }

  /// 账本选择（读取失败给可重试提示，不吞异常）。
  Future<void> _pickBook() async {
    final s = stringsOf(context);
    var books = _books;
    if (books.isEmpty) {
      try {
        final loader = widget.loadBooks;
        books = loader != null ? await loader() : await listBooks();
      } catch (e) {
        if (!mounted) return;
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(
              content: Text(userError(e, s, fallback: s.filterBooksLoadFailed)),
              action: SnackBarAction(label: s.retry, onPressed: _pickBook),
            ),
          );
        return;
      }
    }
    if (!mounted) return;
    final picked = await BookPickerSheet.show(context: context, books: books);
    if (picked == null || !mounted) return;
    if (_books.isEmpty) setState(() => _books = books);
    await _switchBook(picked);
  }

  /// 重置为「全不限制」。
  void _reset() {
    _changed(() {
      _minCents = 0;
      _maxCents = 0;
      _startMs = 0;
      _endMs = 0;
      _preset = _presetAll;
      _hasPhoto = false;
      _hasRefund = false;
      _hasDiscount = false;
      _notInclude = false;
      _groupId = 0;
      _categoryId = 0;
      _accountId = 0;
      _bxState = -1;
      _categoryName = '';
      _accountName = '';
    });
  }

  /// 组装过滤器（口径与 Rust `SearchFilterDto::default()` 一致）。
  SearchFilterDto _buildFilter() => SearchFilterDto(
    minCents: _minCents,
    maxCents: _maxCents,
    startMs: _startMs,
    endMs: _endMs,
    groupId: _groupId,
    categoryId: _categoryId,
    accountId: _accountId,
    currencyId: -1,
    bxState: _bxState,
    hasPhoto: _hasPhoto,
    hasRefund: _hasRefund,
    hasPreferential: _hasDiscount,
    notIncludeOnly: _notInclude,
    sortByAmount: 0,
  );

  /// 确定：回传过滤器 + 账本（含目标账本有效显示币种与已选名称，供搜索页芯片条展示）。
  void _confirm() {
    Navigator.of(context).pop(
      SearchFilterResult(
        filter: _buildFilter(),
        bookId: _bookId,
        bookName: _bookName,
        currency: _currencyOfBook(),
        categoryName: _categoryName,
        accountName: _accountName,
      ),
    );
  }

  /// 保存当前条件为常用筛选（同名覆盖）。
  Future<void> _saveFilter() async {
    final s = stringsOf(context);
    final filter = _buildFilter();
    if (isSearchFilterEmpty(filter)) {
      _toast(s.msgFilterEmpty);
      return;
    }
    final name = await showDialog<String>(
      context: context,
      builder: (_) => const _FilterNameDialog(),
    );
    if (name == null || !mounted) return;
    try {
      await _savedStore.save(_bookId, name, filter);
      if (mounted) _toast(s.filterSaved);
    } catch (e) {
      if (mounted) _toast(userError(e, s, fallback: s.msgSaveFailed));
    }
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  // ==========================================================================
  // 构建
  // ==========================================================================

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: Text(s.searchFilterTitle),
        actions: <Widget>[
          IconButton(
            tooltip: s.saveFilter,
            onPressed: _saveFilter,
            icon: const Icon(Icons.bookmark_add_outlined),
          ),
        ],
      ),
      bottomNavigationBar: Material(
        color: scheme.surfaceContainerLow,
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
                  child: OutlinedButton(
                    onPressed: _reset,
                    style: OutlinedButton.styleFrom(
                      minimumSize: const Size(0, Tokens.actionMin),
                    ),
                    child: Text(s.reset),
                  ),
                ),
                const SizedBox(width: Tokens.s12),
                Expanded(
                  child: FilledButton(
                    onPressed: _loading || _error != null || _rangeInvalid
                        ? null
                        : _confirm,
                    style: FilledButton.styleFrom(
                      minimumSize: const Size(0, Tokens.actionMin),
                    ),
                    child: Text(
                      _rangeInvalid || _count == null
                          ? s.ok
                          : s.applyFilterCount(_count!),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
      body: ResponsiveBody(child: _body(s)),
    );
  }

  Widget _body(RstarStrings s) {
    if (_error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(Tokens.s24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Text('${s.loadFailed}: $_error', textAlign: TextAlign.center),
              const SizedBox(height: Tokens.s12),
              FilledButton(onPressed: _load, child: Text(s.retry)),
            ],
          ),
        ),
      );
    }
    if (_loading) return const Center(child: CircularProgressIndicator());
    return ListView(
      padding: const EdgeInsets.fromLTRB(
        Tokens.s16,
        Tokens.s8,
        Tokens.s16,
        Tokens.s24,
      ),
      children: <Widget>[
        _rangeCard(s),
        const SizedBox(height: Tokens.s12),
        _primaryCard(s),
        const SizedBox(height: Tokens.s12),
        _moreCard(s),
      ],
    );
  }

  /// 金额区间 + 日期区间（原版两行：左标题 + 两个按钮 + 中间 `-`）。
  Widget _rangeCard(RstarStrings s) {
    final theme = Theme.of(context);
    final currency = _currencyOfBook();
    Widget label(String text) => SizedBox(
      width: 96,
      child: Text(
        text,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: theme.textTheme.titleMedium,
      ),
    );
    Widget fieldButton(String placeholder, String value, VoidCallback onTap) =>
        OutlinedButton(
          onPressed: onTap,
          style: OutlinedButton.styleFrom(
            minimumSize: const Size(0, Tokens.actionMin),
            padding: const EdgeInsets.symmetric(horizontal: Tokens.s8),
          ),
          child: Text(
            value.isEmpty ? placeholder : value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: Tokens.fontLabel,
              color: value.isEmpty
                  ? Theme.of(context).colorScheme.onSurfaceVariant
                  : Theme.of(context).colorScheme.onSurface,
            ),
          ),
        );
    Widget field(String placeholder, String value, VoidCallback onTap) =>
        Expanded(child: fieldButton(placeholder, value, onTap));
    return AppCard(
      child: Column(
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  s.amountRange,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.titleMedium,
                ),
              ),
            ],
          ),
          const SizedBox(height: Tokens.s8),
          Row(
            children: <Widget>[
              field(
                s.minAmount,
                _minCents > 0 ? moneyTextOf(_minCents, currency: currency) : '',
                () => _editAmount(isMin: true),
              ),
              const Padding(
                padding: EdgeInsets.symmetric(horizontal: Tokens.s4),
                child: Text('-'),
              ),
              field(
                s.maxAmount,
                _maxCents > 0 ? moneyTextOf(_maxCents, currency: currency) : '',
                () => _editAmount(isMin: false),
              ),
            ],
          ),
          // 最低金额高于最高金额：行内报错 + 禁用底部应用按钮。
          if (_amountRangeInvalid) ...<Widget>[
            const SizedBox(height: Tokens.s8),
            Align(
              alignment: Alignment.centerLeft,
              child: Text(
                s.amountRangeInvalid,
                style: TextStyle(
                  fontSize: Tokens.fontCaption,
                  color: Theme.of(context).colorScheme.error,
                ),
              ),
            ),
          ],
          const SizedBox(height: Tokens.s8),
          LayoutBuilder(
            builder: (BuildContext context, BoxConstraints constraints) {
              final largeText =
                  MediaQuery.textScalerOf(context).scale(Tokens.fontLabel) >
                  Tokens.fontLabel * 1.25;
              final stacked = constraints.maxWidth < 320 || largeText;
              final startValue = _startMs > 0 ? _dateText(_startMs) : '';
              // 截止日存的是「次日 0 点」（右开区间），回显退一天
              final endValue = _endMs > 0 ? _dateText(_endMs - 1) : '';
              if (stacked) {
                // 窄屏 / 大字号：标签独占一行、两个日期上下叠放，避免日期被截断。
                return Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    Align(
                      alignment: Alignment.centerLeft,
                      child: Text(
                        s.dateRange,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.titleMedium,
                      ),
                    ),
                    const SizedBox(height: Tokens.s8),
                    fieldButton(
                      s.startDate,
                      startValue,
                      () => _pickDate(isStart: true),
                    ),
                    const SizedBox(height: Tokens.s4),
                    fieldButton(
                      s.endDate,
                      endValue,
                      () => _pickDate(isStart: false),
                    ),
                  ],
                );
              }
              return Row(
                children: <Widget>[
                  label(s.dateRange),
                  field(
                    s.startDate,
                    startValue,
                    () => _pickDate(isStart: true),
                  ),
                  const Padding(
                    padding: EdgeInsets.symmetric(horizontal: Tokens.s4),
                    child: Text('-'),
                  ),
                  field(s.endDate, endValue, () => _pickDate(isStart: false)),
                ],
              );
            },
          ),
          // 起始日期晚于截止日期：行内红字提示 + 禁用底部应用按钮。
          if (_dateRangeInvalid) ...<Widget>[
            const SizedBox(height: Tokens.s8),
            Align(
              alignment: Alignment.centerLeft,
              child: Text(
                s.dateRangeInvalid,
                style: TextStyle(
                  fontSize: Tokens.fontCaption,
                  color: Theme.of(context).colorScheme.error,
                ),
              ),
            ),
          ],
          const SizedBox(height: Tokens.s12),
          // 快捷日期胶囊（原版与金额/日期区间同卡，横向可滚）
          PillTabs(
            items: _presetLabels(),
            selectedIndex: _preset,
            onChanged: _applyPreset,
            padding: EdgeInsets.zero,
          ),
        ],
      ),
    );
  }

  /// 毫秒 UTC → 本地 `YYYY-MM-DD`。
  String _dateText(int ms) {
    final t = DateTime.fromMillisecondsSinceEpoch(ms);
    return '${t.year}-${t.month.toString().padLeft(2, '0')}-'
        '${t.day.toString().padLeft(2, '0')}';
  }

  /// 首屏条件：账本 / 分类 / 账户（时间与金额在上一张卡）。
  Widget _primaryCard(RstarStrings s) {
    final scheme = Theme.of(context).colorScheme;
    final hasCategory = _categoryId > 0 || _groupId > 0;
    final hasAccount = _accountId > 0;
    return _tileCard(<Widget>[
      GroupedListTile(
        icon: Icons.menu_book_outlined,
        title: s.filterBook,
        trailing: _valueText(
          _bookName.isEmpty ? s.appName : _bookName,
          scheme.onSurfaceVariant,
        ),
        trailingMaxWidthFactor: 0.48,
        showChevron: true,
        onTap: _pickBook,
      ),
      GroupedListTile(
        icon: Icons.category_outlined,
        title: s.filterCategory,
        trailing: _clearableValue(
          value: _categoryName.isEmpty
              ? (hasCategory ? s.filterCategory : s.all)
              : _categoryName,
          color: hasCategory ? scheme.onSurface : scheme.onSurfaceVariant,
          clearTooltip: hasCategory ? s.clearCategoryFilter : null,
          onClear: hasCategory ? _clearCategory : null,
        ),
        showChevron: true,
        onTap: _pickCategory,
      ),
      GroupedListTile(
        icon: Icons.account_balance_wallet_outlined,
        title: s.filterAccount,
        trailing: _clearableValue(
          value: _accountName.isEmpty
              ? (hasAccount ? s.filterAccount : s.all)
              : _accountName,
          color: hasAccount ? scheme.onSurface : scheme.onSurfaceVariant,
          clearTooltip: hasAccount ? s.clearAccountFilter : null,
          onClear: hasAccount ? _clearAccount : null,
        ),
        showChevron: true,
        onTap: _pickAccount,
      ),
    ]);
  }

  /// 带可选单项清除 `✕` 的择项回显（限宽避免 320dp 溢出）。
  Widget _clearableValue({
    required String value,
    required Color color,
    String? clearTooltip,
    VoidCallback? onClear,
  }) {
    final maxTextWidth = math.max(
      56.0,
      MediaQuery.sizeOf(context).width * 0.28,
    );
    final label = ConstrainedBox(
      constraints: BoxConstraints(maxWidth: maxTextWidth),
      child: _valueText(value, color),
    );
    if (onClear == null) return label;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        label,
        const SizedBox(width: Tokens.s4),
        IconButton(
          tooltip: clearTooltip,
          onPressed: onClear,
          padding: EdgeInsets.zero,
          constraints: const BoxConstraints(
            minWidth: Tokens.touchTarget,
            minHeight: Tokens.touchTarget,
          ),
          icon: Icon(
            Icons.close,
            size: Tokens.iconSm,
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
        ),
      ],
    );
  }

  /// 「更多条件」：属性 chips + 报销（默认折叠；ADR-0083 币种筛选已移除）。
  ///
  /// ADR-0081 后标签/商家/成员分摊筛选已退场。
  Widget _moreCard(RstarStrings s) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final rows = <Widget>[
      if (_moreOpen) _attrChips(s),
      if (_moreOpen)
        GroupedListTile(
          icon: Icons.receipt_long_outlined,
          title: s.filterBx,
          trailing: _valueText(
            _bxState == -1 ? s.all : (_bxState == 1 ? s.bxPending : s.bxDone),
            _bxState == -1 ? scheme.onSurfaceVariant : scheme.onSurface,
          ),
          trailingMaxWidthFactor: 0.48,
          showChevron: true,
          onTap: _pickBxState,
        ),
    ];
    return AppCard(
      padding: EdgeInsets.zero,
      child: Column(
        children: <Widget>[
          InkWell(
            onTap: () => setState(() => _moreOpen = !_moreOpen),
            child: ConstrainedBox(
              constraints: const BoxConstraints(
                minHeight: Tokens.touchTarget + Tokens.s8,
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: Tokens.s16,
                  vertical: Tokens.s8,
                ),
                child: Row(
                  children: <Widget>[
                    Icon(
                      Icons.tune,
                      size: Tokens.iconMd,
                      color: scheme.onSurfaceVariant,
                    ),
                    const SizedBox(width: Tokens.s12),
                    Expanded(
                      child: Text(
                        s.moreConditions,
                        style: theme.textTheme.titleMedium,
                      ),
                    ),
                    if (_moreActiveCount > 0) ...<Widget>[
                      Text(
                        '$_moreActiveCount',
                        style: TextStyle(
                          fontSize: Tokens.fontCaption,
                          color: scheme.primary,
                        ),
                      ),
                      const SizedBox(width: Tokens.s4),
                    ],
                    Icon(
                      _moreOpen ? Icons.expand_less : Icons.expand_more,
                      size: Tokens.iconMd,
                      color: scheme.onSurfaceVariant,
                    ),
                  ],
                ),
              ),
            ),
          ),
          for (var i = 0; i < rows.length; i++) ...<Widget>[
            Divider(
              height: Tokens.dividerThickness,
              thickness: Tokens.dividerThickness,
              indent: Tokens.s16,
              endIndent: Tokens.s16,
              color: scheme.outlineVariant,
            ),
            rows[i],
          ],
        ],
      ),
    );
  }

  /// 属性 chips（更多条件内；多选）。
  Widget _attrChips(RstarStrings s) {
    final chips = <(String, bool, VoidCallback)>[
      (s.attrHasPhoto, _hasPhoto, () => _changed(() => _hasPhoto = !_hasPhoto)),
      (
        s.attrHasRefund,
        _hasRefund,
        () => _changed(() => _hasRefund = !_hasRefund),
      ),
      (
        s.attrHasDiscount,
        _hasDiscount,
        () => _changed(() => _hasDiscount = !_hasDiscount),
      ),
      (
        s.attrExcludeBudget,
        _notInclude,
        () => _changed(() => _notInclude = !_notInclude),
      ),
      (
        s.attrReimbursed,
        _bxState == 2,
        () => _changed(() {
          _bxState = _bxState == 2 ? -1 : 2;
        }),
      ),
    ];
    return Padding(
      padding: const EdgeInsets.all(Tokens.s16),
      child: Wrap(
        spacing: Tokens.s8,
        runSpacing: Tokens.s8,
        children: <Widget>[
          for (final (label, selected, onTap) in chips)
            PillChip(label: label, selected: selected, onTap: onTap),
        ],
      ),
    );
  }

  /// 更多条件里已启用的项数（用于折叠态提示，不暴露技术细节）。
  int get _moreActiveCount {
    var count = 0;
    if (_bxState != -1) count++;
    if (_hasPhoto) count++;
    if (_hasRefund) count++;
    if (_hasDiscount) count++;
    if (_notInclude) count++;
    return count;
  }

  /// 卡片化择项列表（行间 16dp 缩进分隔线）。
  Widget _tileCard(List<Widget> rows) {
    final scheme = Theme.of(context).colorScheme;
    return AppCard(
      padding: EdgeInsets.zero,
      child: Column(
        children: <Widget>[
          for (var i = 0; i < rows.length; i++) ...<Widget>[
            if (i > 0)
              Divider(
                height: Tokens.dividerThickness,
                thickness: Tokens.dividerThickness,
                indent: Tokens.s16,
                endIndent: Tokens.s16,
                color: scheme.outlineVariant,
              ),
            rows[i],
          ],
        ],
      ),
    );
  }

  /// 择项行右侧取值文本（未选 = 次要色「全部」）。
  Widget _valueText(String text, Color color) => Text(
    text,
    maxLines: 1,
    overflow: TextOverflow.ellipsis,
    style: TextStyle(fontSize: Tokens.fontLabel, color: color),
  );
}

/// 可选中胶囊（属性筛选 / 搜索历史共用；样式对齐 PillTabs 的单胶囊）。
class PillChip extends StatelessWidget {
  /// 创建胶囊。
  const PillChip({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
    this.onLongPress,
  });

  /// 文案。
  final String label;

  /// 是否选中（选中为主色填充 + 白字）。
  final bool selected;

  /// 点击回调。
  final VoidCallback onTap;

  /// 长按回调（常用筛选用：删除方案）。
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Semantics(
      selected: selected,
      button: true,
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          onTap: onTap,
          onLongPress: onLongPress,
          borderRadius: Tokens.brFull,
          // 透明命中区扩到 48×48，视觉胶囊仍按 chipHeight 随字号增高。
          child: ConstrainedBox(
            constraints: const BoxConstraints(
              minWidth: Tokens.touchTarget,
              minHeight: Tokens.touchTarget,
            ),
            child: Align(
              widthFactor: 1,
              heightFactor: 1,
              child: AnimatedContainer(
                duration: Tokens.chipDuration,
                curve: Tokens.chipCurve,
                constraints: const BoxConstraints(minHeight: Tokens.chipHeight),
                padding: const EdgeInsets.symmetric(
                  horizontal: Tokens.s16,
                  vertical: Tokens.s4,
                ),
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: selected ? scheme.primary : Tokens.transparent,
                  borderRadius: Tokens.brFull,
                  border: Border.all(
                    color: selected
                        ? Tokens.transparent
                        : scheme.outlineVariant,
                    width: Tokens.borderWidth,
                  ),
                ),
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: Tokens.fontLabel,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                    color: selected
                        ? scheme.onPrimary
                        : scheme.onSurfaceVariant,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 金额输入 Sheet（PickerSheet 内嵌 TextField；IME 避让由 PickerSheet 负责）。
///
/// 回传：> 0 的分值；0 = 清除该端（空输入）。
class _AmountSheet extends StatefulWidget {
  const _AmountSheet({required this.initialCents, this.currency});

  final int initialCents;
  final CurrencyInfo? currency;

  @override
  State<_AmountSheet> createState() => _AmountSheetState();
}

class _AmountSheetState extends State<_AmountSheet> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.initialCents > 0
        ? moneyInputTextOf(widget.initialCents, currency: widget.currency)
        : '',
  );
  String? _error;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  int get _decimals => widget.currency?.decimals ?? 2;

  /// 空输入 = 清除该端（返回 0）；非法输入保留原文并显示行内错误，不静默清零。
  void _submit() {
    final raw = _controller.text.trim();
    if (raw.isEmpty) {
      Navigator.of(context).pop(0);
      return;
    }
    final parsed = tryParseAmountText(raw, decimals: _decimals);
    if (parsed == null) {
      setState(() => _error = stringsOf(context).amountInputInvalid);
      return;
    }
    Navigator.of(context).pop(parsed);
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    return Padding(
      padding: const EdgeInsets.all(Tokens.s16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          TextField(
            controller: _controller,
            autofocus: true,
            keyboardType: TextInputType.numberWithOptions(
              decimal: _decimals == 2,
            ),
            textInputAction: TextInputAction.done,
            onChanged: (_) {
              if (_error != null) setState(() => _error = null);
            },
            onSubmitted: (_) => _submit(),
            decoration: InputDecoration(
              hintText: _decimals == 0 ? '0' : '0.00',
              errorText: _error,
              border: const OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: Tokens.s16),
          Row(
            children: <Widget>[
              Expanded(
                child: OutlinedButton(
                  onPressed: () {
                    _controller.clear();
                    setState(() => _error = null);
                  },
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(0, Tokens.actionMin),
                  ),
                  child: Text(s.clear),
                ),
              ),
              const SizedBox(width: Tokens.s12),
              Expanded(
                child: FilledButton(
                  onPressed: _submit,
                  style: FilledButton.styleFrom(
                    minimumSize: const Size(0, Tokens.actionMin),
                  ),
                  child: Text(s.ok),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// 筛选方案命名弹窗（自持 controller，退场动画期间不提前释放）。
class _FilterNameDialog extends StatefulWidget {
  const _FilterNameDialog();

  @override
  State<_FilterNameDialog> createState() => _FilterNameDialogState();
}

class _FilterNameDialogState extends State<_FilterNameDialog> {
  final TextEditingController _controller = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final name = _controller.text.trim();
    if (name.isEmpty) {
      setState(() => _error = stringsOf(context).msgFilterNameEmpty);
      return;
    }
    Navigator.of(context).pop(name);
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    return AlertDialog(
      title: Text(s.saveFilter),
      content: TextField(
        controller: _controller,
        autofocus: true,
        textInputAction: TextInputAction.done,
        onSubmitted: (_) => _submit(),
        decoration: InputDecoration(labelText: s.filterName, errorText: _error),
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
