// 高级筛选页（WP-19 / UI-05）：规格 `docs/ui-migration-v5/02-page-specs.md` §4.2。
//
// 结构（首屏只放时间、金额、分类、账户；其余收进「更多条件」）：
//   金额区间   最低金额 － 最高金额（点按弹输入 Sheet；min>max 行内报错并禁用应用）
//   日期区间   起始日期 － 截止日期（Material 日历）
//   快捷日期   全部 / 今天 / 本周 / 本月 / 上月 / 近三月 / 本年 / 近7天（胶囊）
//   首屏择项   账本 / 分类 / 账户（PickerSheet）
//   更多条件   属性 chips + 标签 / 商家 / 成员 / 币种 / 报销（默认折叠）
//   底栏       重置 ｜ 查看 N 笔（N 来自同条件全量 totalCount）
//
// 口径：
// - 过滤条件一率落 `SearchFilterDto`（Rust 侧 SQL），Dart 不自造查询；
// - 金额 i64 分、时间毫秒 UTC；日期快捷区间用本地日历边界（展示口径，Rust 按时区归窗）；
// - `SearchFilterDto` 不含账本，故本页返回 [SearchFilterResult]（过滤器 + 目标账本）；
// - 「查看 N 笔」只读 `SearchPageDto.totalCount`，不累加当前页，也不伪造收支分项。
library;

import 'dart:async';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show Int64List;
import 'package:material_ui/material_ui.dart';

import '../amount.dart' show AmountInput, formatCents;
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
import 'create/account_picker.dart';
import 'create/attr_picker_sheets.dart';
import 'create/category_picker.dart';

/// 高级筛选页的字典数据（分类树 / 账户 / 标签 / 成员 / 商家 / 币种）。
///
/// 测试可注入合成字典，避免依赖 bridge。
class SearchFilterData {
  /// 创建字典数据。
  const SearchFilterData({
    this.tree = const <CategoryGroupTreeDto>[],
    this.accounts = const <AccountDto>[],
    this.tags = const <TagDto>[],
    this.members = const <MemberDto>[],
    this.shops = const <ShopDto>[],
    this.currencies = const <CurrencyDto>[],
  });

  /// 分类树（支出 + 收入）。
  final List<CategoryGroupTreeDto> tree;

  /// 账户。
  final List<AccountDto> accounts;

  /// 标签。
  final List<TagDto> tags;

  /// 成员。
  final List<MemberDto> members;

  /// 商家。
  final List<ShopDto> shops;

  /// 币种。
  final List<CurrencyDto> currencies;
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
  });

  /// 过滤条件（Rust 侧解析）。
  final SearchFilterDto filter;

  /// 目标账本 id。
  final int bookId;

  /// 目标账本名（择项行右侧回显）。
  final String bookName;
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
    f.tagIds.isEmpty &&
    f.memberIds.isEmpty &&
    f.shopId == 0 &&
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
    this.savedFilterStore,
  });

  /// 进入时的初始条件（搜索页当前状态）。
  final SearchFilterResult initial;

  /// 字典加载（null = 调用现有 list* 接口）。
  final SearchFilterDataLoader? loadData;

  /// 同条件全量笔数（null = 调用 `searchDetailsPage` 取 `totalCount`）。
  final SearchFilterCountLoader? loadCount;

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
  int _memberId = 0;
  int _shopId = 0;
  int _currencyId = -1;
  int _bxState = -1;
  final Set<int> _tagIds = <int>{};

  /// 账本（筛选库）。
  int _bookId = 0;
  String _bookName = '';

  // ---- 回显名（字典加载后解析） ----
  String _categoryName = '';
  String _accountName = '';
  String _memberName = '';
  String _shopName = '';
  String _currencyCode = '';
  List<String> _tagNames = const <String>[];

  // ---- 字典 ----
  List<CategoryGroupTreeDto> _tree = const <CategoryGroupTreeDto>[];
  List<AccountDto> _accounts = const <AccountDto>[];
  List<TagDto> _tags = const <TagDto>[];
  List<MemberDto> _members = const <MemberDto>[];
  List<ShopDto> _shops = const <ShopDto>[];
  List<CurrencyDto> _currencies = const <CurrencyDto>[];

  bool _loading = true;
  String? _error;

  /// 「更多条件」是否展开（标签 / 商家 / 成员 / 属性 / 币种 / 报销）。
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
    _memberId = f.memberIds.isEmpty ? 0 : f.memberIds.first.toInt();
    _shopId = f.shopId;
    _currencyId = f.currencyId;
    _bxState = f.bxState;
    _tagIds.clear();
    for (final id in f.tagIds) {
      _tagIds.add(id.toInt());
    }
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
        data = SearchFilterData(
          tree: <CategoryGroupTreeDto>[...expenseTree, ...incomeTree],
          accounts: await listAccounts(bookId: bookId),
          tags: await listTags(bookId: bookId),
          members: await listMembers(bookId: bookId),
          shops: await listShops(bookId: bookId),
          currencies: await listCurrencies(),
        );
        _bookId = bookId;
        _bookName = bookName;
      }
      if (!mounted) return;
      setState(() {
        _tree = data.tree;
        _accounts = data.accounts;
        _tags = data.tags;
        _members = data.members;
        _shops = data.shops;
        _currencies = data.currencies;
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

  /// 条件变化后延迟刷新「查看 N 笔」（非法区间时不查）。
  void _scheduleCount() {
    _countTimer?.cancel();
    if (_amountRangeInvalid) {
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
    for (final member in _members) {
      if (member.id == _memberId) _memberName = member.name;
    }
    for (final shop in _shops) {
      if (shop.id == _shopId) _shopName = shop.name;
    }
    for (final currency in _currencies) {
      if (currency.id == _currencyId) _currencyCode = currency.code;
    }
    _tagNames = <String>[
      for (final tag in _tags)
        if (_tagIds.contains(tag.id)) tag.name,
    ];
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
      _memberId = 0;
      _shopId = 0;
      _currencyId = -1;
      _tagIds.clear();
      _categoryName = '';
      _accountName = '';
      _memberName = '';
      _shopName = '';
      _currencyCode = '';
      _tagNames = const <String>[];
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

  /// 编辑金额下限 / 上限（Sheet 内 TextField，IME 避让交给 PickerSheet）。
  Future<void> _editAmount({required bool isMin}) async {
    final s = stringsOf(context);
    final current = isMin ? _minCents : _maxCents;
    final cents = await PickerSheet.show<int>(
      context: context,
      title: isMin ? s.minAmount : s.maxAmount,
      child: _AmountSheet(initialCents: current),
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
    final initial = DateTime.fromMillisecondsSinceEpoch(
      (isStart ? _startMs : _endMs) > 0
          ? (isStart ? _startMs : _endMs)
          : now.millisecondsSinceEpoch,
    );
    final picked = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: DateTime(2000),
      lastDate: DateTime(2100),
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

  /// 标签多选。
  Future<void> _pickTags() async {
    final picked = await TagPickerSheet.show(
      context: context,
      tags: _tags,
      selectedIds: _tagIds.toList(),
    );
    if (picked == null || !mounted) return;
    _changed(() {
      _tagIds
        ..clear()
        ..addAll(picked);
      _resolveNames();
    });
  }

  /// 角色（成员）选择。
  Future<void> _pickMember() async {
    final picked = await MemberPickerSheet.show(
      context: context,
      members: _members,
      selectedId: _memberId,
    );
    if (picked == null || !mounted) return;
    _changed(() {
      _memberId = picked.id;
      _memberName = picked.name;
    });
  }

  /// 商家选择。
  Future<void> _pickShop() async {
    final picked = await ShopPickerSheet.show(
      context: context,
      shops: _shops,
      selectedId: _shopId,
    );
    if (picked == null || !mounted) return;
    _changed(() {
      _shopId = picked.id;
      _shopName = picked.name;
    });
  }

  /// 币种选择（含「全部」）。
  Future<void> _pickCurrency() async {
    final s = stringsOf(context);
    final picked = await PickerSheet.show<int>(
      context: context,
      title: s.filterCurrency,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          GroupedListTile(
            icon: Icons.all_inclusive,
            title: s.all,
            trailing: _currencyId == -1
                ? Icon(Icons.check, size: Tokens.iconMd)
                : null,
            onTap: () => Navigator.of(context).pop(-1),
          ),
          for (final currency in _currencies)
            GroupedListTile(
              icon: Icons.currency_exchange,
              title: currency.code,
              subtitle: currency.name,
              trailing: _currencyId == currency.id
                  ? Icon(Icons.check, size: Tokens.iconMd)
                  : null,
              onTap: () => Navigator.of(context).pop(currency.id),
            ),
        ],
      ),
    );
    if (picked == null || !mounted) return;
    _changed(() {
      _currencyId = picked;
      _currencyCode = '';
      for (final currency in _currencies) {
        if (currency.id == picked) _currencyCode = currency.code;
      }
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

  /// 账本选择。
  Future<void> _pickBook() async {
    final books = await listBooks();
    if (!mounted) return;
    final picked = await BookPickerSheet.show(context: context, books: books);
    if (picked == null || !mounted) return;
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
      _memberId = 0;
      _shopId = 0;
      _currencyId = -1;
      _bxState = -1;
      _tagIds.clear();
      _categoryName = '';
      _accountName = '';
      _memberName = '';
      _shopName = '';
      _currencyCode = '';
      _tagNames = const <String>[];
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
    tagIds: Int64List.fromList(_tagIds.toList()),
    memberIds: Int64List.fromList(
      _memberId == 0 ? const <int>[] : <int>[_memberId],
    ),
    shopId: _shopId,
    currencyId: _currencyId,
    bxState: _bxState,
    hasPhoto: _hasPhoto,
    hasRefund: _hasRefund,
    hasPreferential: _hasDiscount,
    notIncludeOnly: _notInclude,
    sortByAmount: 0,
  );

  /// 确定：回传过滤器 + 账本。
  void _confirm() {
    Navigator.of(context).pop(
      SearchFilterResult(
        filter: _buildFilter(),
        bookId: _bookId,
        bookName: _bookName,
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
                    onPressed: _loading || _error != null || _amountRangeInvalid
                        ? null
                        : _confirm,
                    style: FilledButton.styleFrom(
                      minimumSize: const Size(0, Tokens.actionMin),
                    ),
                    child: Text(
                      _amountRangeInvalid || _count == null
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
      body: _body(s),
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
    Widget label(String text) => SizedBox(
      width: 96,
      child: Text(
        text,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: theme.textTheme.titleMedium,
      ),
    );
    Widget field(String placeholder, String value, VoidCallback onTap) =>
        Expanded(
          child: OutlinedButton(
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
          ),
        );
    return AppCard(
      child: Column(
        children: <Widget>[
          Row(
            children: <Widget>[
              label(s.amountRange),
              field(
                s.minAmount,
                _minCents > 0 ? formatCents(_minCents) : '',
                () => _editAmount(isMin: true),
              ),
              const Padding(
                padding: EdgeInsets.symmetric(horizontal: Tokens.s4),
                child: Text('-'),
              ),
              field(
                s.maxAmount,
                _maxCents > 0 ? formatCents(_maxCents) : '',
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
          Row(
            children: <Widget>[
              label(s.dateRange),
              field(
                s.startDate,
                _startMs > 0 ? _dateText(_startMs) : '',
                () => _pickDate(isStart: true),
              ),
              const Padding(
                padding: EdgeInsets.symmetric(horizontal: Tokens.s4),
                child: Text('-'),
              ),
              field(
                s.endDate,
                // 截止日存的是「次日 0 点」（右开区间），回显退一天
                _endMs > 0 ? _dateText(_endMs - 1) : '',
                () => _pickDate(isStart: false),
              ),
            ],
          ),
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
    return _tileCard(<Widget>[
      GroupedListTile(
        icon: Icons.menu_book_outlined,
        title: s.filterBook,
        trailing: _valueText(
          _bookName.isEmpty ? s.appName : _bookName,
          scheme.onSurfaceVariant,
        ),
        showChevron: true,
        onTap: _pickBook,
      ),
      GroupedListTile(
        icon: Icons.category_outlined,
        title: s.filterCategory,
        trailing: _valueText(
          _categoryName.isEmpty ? s.all : _categoryName,
          _categoryName.isEmpty ? scheme.onSurfaceVariant : scheme.onSurface,
        ),
        showChevron: true,
        onTap: _pickCategory,
      ),
      GroupedListTile(
        icon: Icons.account_balance_wallet_outlined,
        title: s.filterAccount,
        trailing: _valueText(
          _accountName.isEmpty ? s.all : _accountName,
          _accountName.isEmpty ? scheme.onSurfaceVariant : scheme.onSurface,
        ),
        showChevron: true,
        onTap: _pickAccount,
      ),
    ]);
  }

  /// 「更多条件」：属性 chips + 标签 / 商家 / 成员 / 币种 / 报销（默认折叠）。
  Widget _moreCard(RstarStrings s) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final rows = <Widget>[
      if (_moreOpen) _attrChips(s),
      if (_moreOpen)
        GroupedListTile(
          icon: Icons.sell_outlined,
          title: s.filterTag,
          trailing: _valueText(
            _multiLabel(s, _tagNames),
            _tagNames.isEmpty ? scheme.onSurfaceVariant : scheme.onSurface,
          ),
          showChevron: true,
          onTap: _pickTags,
        ),
      if (_moreOpen)
        GroupedListTile(
          icon: Icons.storefront_outlined,
          title: s.filterShop,
          trailing: _valueText(
            _shopName.isEmpty ? s.all : _shopName,
            _shopName.isEmpty ? scheme.onSurfaceVariant : scheme.onSurface,
          ),
          showChevron: true,
          onTap: _pickShop,
        ),
      if (_moreOpen)
        GroupedListTile(
          icon: Icons.person_outline,
          title: s.filterMember,
          trailing: _valueText(
            _memberName.isEmpty ? s.all : _memberName,
            _memberName.isEmpty ? scheme.onSurfaceVariant : scheme.onSurface,
          ),
          showChevron: true,
          onTap: _pickMember,
        ),
      if (_moreOpen)
        GroupedListTile(
          icon: Icons.currency_exchange,
          title: s.filterCurrency,
          trailing: _valueText(
            _currencyCode.isEmpty ? s.all : _currencyCode,
            _currencyCode.isEmpty ? scheme.onSurfaceVariant : scheme.onSurface,
          ),
          showChevron: true,
          onTap: _pickCurrency,
        ),
      if (_moreOpen)
        GroupedListTile(
          icon: Icons.receipt_long_outlined,
          title: s.filterBx,
          trailing: _valueText(
            _bxState == -1 ? s.all : (_bxState == 1 ? s.bxPending : s.bxDone),
            _bxState == -1 ? scheme.onSurfaceVariant : scheme.onSurface,
          ),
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
    if (_tagIds.isNotEmpty) count++;
    if (_shopId > 0) count++;
    if (_memberId > 0) count++;
    if (_currencyId != -1) count++;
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

  /// 多选值回显：1 个显示名字，多个显示「首个 +N」。
  String _multiLabel(RstarStrings s, List<String> names) {
    if (names.isEmpty) return s.all;
    if (names.length == 1) return names.first;
    return '${names.first} +${names.length - 1}';
  }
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
          child: AnimatedContainer(
            duration: Tokens.chipDuration,
            curve: Tokens.chipCurve,
            height: Tokens.chipHeight,
            padding: const EdgeInsets.symmetric(horizontal: Tokens.s16),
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
              maxLines: 1,
              style: TextStyle(
                fontSize: Tokens.fontLabel,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                color: selected ? scheme.onPrimary : scheme.onSurfaceVariant,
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
  const _AmountSheet({required this.initialCents});

  final int initialCents;

  @override
  State<_AmountSheet> createState() => _AmountSheetState();
}

class _AmountSheetState extends State<_AmountSheet> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.initialCents > 0 ? formatCents(widget.initialCents) : '',
  );

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  /// 文本 → 分（整数运算；非法字符忽略，空串 = 0）。
  int _parseCents(String text) {
    final input = AmountInput();
    for (final char in text.trim().replaceAll(',', '').split('')) {
      if (char == '.') {
        input.pushDot();
        continue;
      }
      final code = char.codeUnitAt(0);
      if (code >= 0x30 && code <= 0x39) input.pushDigit(code - 0x30);
    }
    return input.cents;
  }

  void _submit() => Navigator.of(context).pop(_parseCents(_controller.text));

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
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            textInputAction: TextInputAction.done,
            onSubmitted: (_) => _submit(),
            decoration: InputDecoration(
              hintText: '0.00',
              suffixText: s.yuan,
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
                    setState(() {});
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
