// 记一笔页（WP-18 整体重做）：新建 / 编辑双模式，四档页签 + 分类行 + 常用网格 +
// 账户行 + 备注弹层 + 两行属性 chips + 自绘键盘。
//
// 规格：`docs/ui-spec/04-spec-create.md`（结构 §1 / 四档差异 §2 / 交互 §3 / 校验 §4）。
// 纪律（AGENTS §5 + ADR-0017）：
// - 结构与顺序以 04 规格为准；颜色/圆角/字号只取 `design/tokens.dart`；
// - 金额只用 `amount.dart` 的 AmountInput（i64 分，禁 double）；
// - 备注只能走弹层 + 系统 IME（页面内不嵌 TextField，避免与自绘键盘抢屏）；
// - 时间/换算等业务口径在 Rust 侧，Dart 只渲染与传参。
library;

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show Int64List;
import 'package:material_ui/material_ui.dart';

import '../amount.dart';
import '../db.dart';
import '../design/components/app_card.dart';
import '../design/components/category_avatar.dart';
import '../design/components/key_pad.dart';
import '../design/tokens.dart';
import '../format.dart';
import '../l10n.dart';
import '../rust/api.dart';
import 'create/account_picker.dart';
import 'create/attr_chip.dart';
import 'create/attr_picker_sheets.dart';
import 'create/calculator_sheet.dart';
import 'create/category_icon.dart';
import 'create/category_picker.dart';
import 'create/create_tabs.dart';
import 'create/remark_sheet.dart';

/// 记账类型四档（对照旧 UI EntryKind；顺序即页签顺序）。
enum EntryKind { expense, income, transfer, loan }

/// 记一笔页。
class CreatePage extends StatefulWidget {
  /// 创建记一笔页。
  const CreatePage({super.key, this.editId});

  /// 编辑目标明细 id（null = 新建模式）。
  final int? editId;

  @override
  State<CreatePage> createState() => _CreatePageState();
}

class _CreatePageState extends State<CreatePage> {
  // ---- 基础 ----
  AppInfo? _info;
  EntryKind _kind = EntryKind.expense;

  /// 每档独立金额缓冲：原版四档是 ViewPager 的四个页面，各持自己的 tv_amount，
  /// 切档不串值（06-tab-transfer.xml 里转账页初值仍是 0.00）。
  final Map<EntryKind, AmountInput> _amounts = <EntryKind, AmountInput>{
    for (final k in EntryKind.values) k: AmountInput(),
  };

  /// 当前档位的金额缓冲（所有既有引用共用此入口）。
  AmountInput get _amount => _amounts[_kind]!;

  /// 每档已选分类（同理由，切档回来仍是原来那次选择）。
  final Map<EntryKind, (int?, int?)> _kindPicked = <EntryKind, (int?, int?)>{};
  bool _loading = true;
  bool _saving = false;

  /// 是否有弹层打开（打开时隐藏自绘键盘，避免与 IME / 弹层抢屏）。
  bool _sheetOpen = false;

  // ---- 分类（当前档位的组 / 二级分类 / 选择器树） ----
  List<CategoryGroupTreeDto> _tree = [];
  int? _selectedGroup;
  List<CategoryDto> _cats = [];
  int? _selectedCategory;

  // ---- 账户 ----
  List<AccountDto> _accounts = [];
  int? _selectedAccount;
  int? _selectedTarget;

  // ---- 成员 / 标签 / 商家 ----
  List<MemberDto> _members = [];
  int? _selectedMemberId;

  /// 成员是否被用户改过（未改则不回写分摊，避免覆盖多成员历史数据）。
  bool _memberTouched = false;
  List<TagDto> _tags = [];
  List<int> _selectedTagIds = [];
  List<ShopDto> _shops = [];
  int? _selectedShopId;
  String _selectedShopName = '';

  // ---- 币种 ----
  List<CurrencyDto> _currencies = [];
  int _currencyId = 0;
  int _currencyRate = 1000;
  String _convertedHint = '';

  // ---- 账本 / 时间 / 备注 ----
  List<BookDto> _books = [];
  int _occurredMs = 0;
  String _remark = '';
  List<String> _recentRemarks = [];

  // ---- 属性 chips（循环切换项） ----
  /// 报销状态（0 非报销 / 1 待报销 / 2 已报销；落库走 setBxState）。
  int _bxState = 0;

  /// 报销状态是否被用户改过（编辑态未改不回写）。
  bool _bxTouched = false;

  /// 已付款 / 已收款（本地占位：bridge 无对应字段，TODO WP-22）。
  bool _paid = true;

  /// 退款金额（0 = 无退款；本地占位，bridge 无入参）。
  int _refundCents = 0;

  /// 计入收支和预算（本地占位，bridge 无入参）。
  bool _includeInBudget = true;

  /// 优惠（本地占位，bridge 无入参）。
  bool _discounted = false;

  /// 转账手续费 / 补贴（本地占位，bridge 无入参）。
  bool _hasFee = false;

  /// 借贷还款日（本地占位，bridge 无入参）。
  int? _dueDateMs;

  @override
  void initState() {
    super.initState();
    _occurredMs = DateTime.now().millisecondsSinceEpoch;
    _bootstrap();
  }

  // ==========================================================================
  // 数据加载
  // ==========================================================================

  /// 初始化：先开库并取公共字典，再按新建 / 编辑分支加载。
  Future<void> _bootstrap() async {
    try {
      final info = await ensureDb();
      if (!mounted) return;
      _info = info;
      await _loadDictionaries(info);
      if (!mounted) return;
      final editId = widget.editId;
      if (editId != null) {
        final d = await getDetail(id: editId);
        if (!mounted) return;
        // 编辑白名单（借贷 / 系统行只读，口径同旧 UI load_edit_target）
        if (!detailEditable(d.detailType)) {
          _fail(stringsOf(context).msgSaveFailed);
          return;
        }
        _applyDetail(d);
        await _reloadSelectors(
          prefill: (groupId: d.groupId, categoryId: d.categoryId),
        );
        await _refreshConvertedHint();
      } else {
        await _reloadSelectors();
      }
      if (!mounted) return;
      setState(() => _loading = false);
    } catch (e) {
      _fail(e.toString());
    }
  }

  /// 账本维度的公共字典（成员 / 标签 / 商家 / 常用备注 / 币种 / 账本列表）。
  Future<void> _loadDictionaries(AppInfo info) async {
    _currencies = await listCurrencies();
    _books = await listBooks();
    _members = await listMembers(bookId: info.bookId);
    _tags = await listTags(bookId: info.bookId);
    _shops = await listShops(bookId: info.bookId);
    _recentRemarks = await recentRemarks(bookId: info.bookId, limit: 10);
    _currencyId = info.currencyId;
    _currencyRate = 1000;
    // 借贷档原版默认「未选择」（07-tab-loan.txt：未选择 → 现金），必须显式选对方
    // 才能保存；支出 / 收入才默认「自己」。
    _selectedMemberId = _kind == EntryKind.loan
        ? null
        : _defaultMemberId(_members);
  }

  /// 默认成员（原版角色 chip 默认「自己」）。
  int? _defaultMemberId(List<MemberDto> members) {
    for (final m in members) {
      if (m.isDefault) return m.id;
    }
    return members.isEmpty ? null : members.first.id;
  }

  /// 编辑态：把明细字段回填到表单（金额 / 分类 / 账户 / 时间 / 备注 / 属性）。
  void _applyDetail(DetailDto d) {
    _kind = switch (d.detailType) {
      1 => EntryKind.income,
      2 => EntryKind.transfer,
      _ => EntryKind.expense,
    };
    // 外币行按原币金额回填；基准币行按基准金额（换算口径只在 Rust）
    _currencyId = d.currencyId;
    _currencyRate = d.currencyRateX1000 == 0 ? 1000 : d.currencyRateX1000;
    prefillCents(
      _amount,
      d.currencyAmountCents > 0 ? d.currencyAmountCents : d.amountCents,
    );
    _selectedAccount = d.accountId > 0 ? d.accountId : null;
    _selectedTarget = d.targetAccountId > 0 ? d.targetAccountId : null;
    _occurredMs = d.timeMs;
    _remark = d.remark;
    _bxState = d.bxState.clamp(0, 2).toInt();
    _includeInBudget = d.includeInBudget;
    _refundCents = d.refundCents;
    _discounted = d.preferentialCents > 0;
    _hasFee = d.feeCents > 0;
    _selectedShopId = d.shopId > 0 ? d.shopId : null;
    _selectedShopName = d.shopName;
    _selectedTagIds = <int>[for (final id in d.tagIds) id.toInt()];
    final memberIds = <int>[for (final id in d.memberIds) id.toInt()];
    if (memberIds.isNotEmpty) _selectedMemberId = memberIds.first;
  }

  /// 切换账本：重新加载账本维度字典并清空已选（顶栏「账本名 ▾」）。
  Future<void> _switchBook(BookDto book) async {
    final info = _info;
    if (info == null || info.bookId == book.id) return;
    try {
      final next = await switchBook(bookId: book.id);
      if (!mounted) return;
      _info = next;
      _selectedGroup = null;
      _selectedCategory = null;
      _selectedAccount = null;
      _selectedTarget = null;
      _selectedTagIds = <int>[];
      _selectedShopId = null;
      _selectedShopName = '';
      _memberTouched = false;
      await _loadDictionaries(next);
      await _reloadSelectors();
      if (mounted) setState(() {});
    } catch (e) {
      _fail(e.toString());
    }
  }

  /// 按当前档位重载分类组 / 分类树 / 账户缓存（切档位与切账本共用）。
  ///
  /// 转账档不挂分类（口径同旧 UI build_draft）：清空分类与当前选择。
  /// [prefill] 携带编辑回填的组 / 分类 id（校验存在性后再选中）。
  Future<void> _reloadSelectors({
    ({int groupId, int categoryId})? prefill,
  }) async {
    final info = _info;
    if (info == null) return;
    final accounts = await listAccounts(bookId: info.bookId);
    if (!mounted) return;
    _accounts = accounts;
    // 回填账户已被删除时不再选中（避免脏引用）
    if (_selectedAccount != null &&
        !_accounts.any((a) => a.id == _selectedAccount)) {
      _selectedAccount = null;
    }
    if (_selectedTarget != null &&
        !_accounts.any((a) => a.id == _selectedTarget)) {
      _selectedTarget = null;
    }
    // 新建态默认选中第一个账户（原版默认「现金」；编辑态不兜底，避免静默换账户）
    if (widget.editId == null) {
      if (_selectedAccount == null && accounts.isNotEmpty) {
        _selectedAccount = accounts.first.id;
      }
      if (_kind == EntryKind.transfer &&
          _selectedTarget == null &&
          accounts.length > 1) {
        for (final a in accounts) {
          if (a.id != _selectedAccount) {
            _selectedTarget = a.id;
            break;
          }
        }
      }
    }
    if (_kind == EntryKind.transfer) {
      _tree = <CategoryGroupTreeDto>[];
      _cats = <CategoryDto>[];
      _selectedGroup = null;
      _selectedCategory = null;
      return;
    }
    final detailType = _detailType;
    final groups = await listGroups(
      bookId: info.bookId,
      detailType: detailType,
    );
    final tree = await listCategoryTree(
      bookId: info.bookId,
      storageType: detailType,
    );
    if (!mounted) return;
    _tree = tree;
    _selectedGroup = groups.isEmpty ? null : groups.first.id;
    var prefillGroup = prefill?.groupId ?? 0;
    if (prefill != null && prefill.categoryId > 0) {
      // 组缺失 / 不匹配时按分类反查组（旧数据 group_id 可能为空，
      // 否则会静默落到第一组第一分类；Rust 侧同规则，两侧都保留兜底）。
      if (prefillGroup <= 0 || !groups.any((g) => g.id == prefillGroup)) {
        for (final g in tree) {
          if (g.categories.any((c) => c.id == prefill.categoryId)) {
            prefillGroup = g.id;
            break;
          }
        }
      }
    }
    if (prefillGroup > 0 && groups.any((g) => g.id == prefillGroup)) {
      _selectedGroup = prefillGroup;
    }
    await _reloadCategories(prefillCategory: prefill?.categoryId);
  }

  /// 重载当前组下二级分类（编辑回填的分类不存在时**不选中**，不落到第一个）。
  Future<void> _reloadCategories({int? prefillCategory}) async {
    final gid = _selectedGroup;
    if (gid == null) {
      _cats = <CategoryDto>[];
      _selectedCategory = null;
      return;
    }
    final cats = await listCategoriesByGroup(groupId: gid);
    if (!mounted) return;
    _cats = cats;
    if (prefillCategory != null) {
      _selectedCategory = cats.any((c) => c.id == prefillCategory)
          ? prefillCategory
          : null;
    } else {
      _selectedCategory = cats.isEmpty ? null : cats.first.id;
    }
  }

  /// 当前档位对应的存储常量（0 支出 / 1 收入 / 2 转账 / 3 借贷）。
  int get _detailType => switch (_kind) {
    EntryKind.expense => 0,
    EntryKind.income => 1,
    EntryKind.transfer => 2,
    EntryKind.loan => 3,
  };

  /// 当前档位的页签文案。
  String _kindName(RstarStrings s) => switch (_kind) {
    EntryKind.expense => s.kindExpense,
    EntryKind.income => s.kindIncome,
    EntryKind.transfer => s.kindTransfer,
    EntryKind.loan => s.kindLoan,
  };

  // ==========================================================================
  // 交互：切档位 / 键盘 / 弹层
  // ==========================================================================

  /// 切档位：保留金额与账户，分类按新档位重载并默认第一个（§3.1）。
  Future<void> _switchKind(EntryKind kind) async {
    if (kind == _kind) return;
    // 原版四档各自持有页面状态：切走时记住当前档的分类，切回时还原。
    _kindPicked[_kind] = (_selectedGroup, _selectedCategory);
    final restored = _kindPicked[kind];
    setState(() {
      _kind = kind;
      // 借贷档不预选对方（原版「未选择」）；支出 / 收入回到默认「自己」。
      if (!_memberTouched) {
        _selectedMemberId = kind == EntryKind.loan
            ? null
            : _defaultMemberId(_members);
      }
    });
    final cat = restored?.$2 ?? 0;
    await _reloadSelectors(
      prefill: cat > 0
          ? (groupId: restored?.$1 ?? 0, categoryId: cat)
          : null,
    );
    if (mounted) setState(() {});
  }

  /// 弹层统一包装：打开期间隐藏自绘键盘。
  Future<T?> _withSheet<T>(Future<T?> Function() open) async {
    setState(() => _sheetOpen = true);
    try {
      return await open();
    } finally {
      if (mounted) setState(() => _sheetOpen = false);
    }
  }

  /// 分类选择器（左组右类）。
  Future<void> _pickCategory() async {
    if (_kind == EntryKind.transfer || _tree.isEmpty) return;
    final s = stringsOf(context);
    final choice = await _withSheet(
      () => CategoryPickerSheet.show(
        context: context,
        tree: _tree,
        groupId: _selectedGroup ?? 0,
        categoryId: _selectedCategory ?? 0,
        title: _kindName(s),
      ),
    );
    if (choice == null || !mounted) return;
    setState(() => _selectedGroup = choice.groupId);
    await _reloadCategories();
    if (!mounted) return;
    setState(() => _selectedCategory = choice.category.id);
  }

  /// 账户选择器（单选；组合账户未接入）。
  Future<AccountDto?> _pickAccount(String title) async {
    final selected = await _withSheet(
      () => AccountPickerSheet.show(
        context: context,
        accounts: _accounts,
        selectedId: _selectedAccount ?? 0,
        title: title,
      ),
    );
    if (!mounted) return null;
    return selected;
  }

  /// 成员选择器（角色 / 借贷对方）。
  Future<void> _pickMember() async {
    final m = await _withSheet(
      () => MemberPickerSheet.show(
        context: context,
        members: _members,
        selectedId: _selectedMemberId ?? 0,
      ),
    );
    if (m == null || !mounted) return;
    setState(() {
      _selectedMemberId = m.id;
      _memberTouched = true;
    });
  }

  /// 标签选择器（多选）。
  Future<void> _pickTags() async {
    final picked = await _withSheet(
      () => TagPickerSheet.show(
        context: context,
        tags: _tags,
        selectedIds: _selectedTagIds,
      ),
    );
    if (picked == null || !mounted) return;
    setState(() => _selectedTagIds = picked);
  }

  /// 商家选择器（本轮只展示列表）。
  Future<void> _pickShop() async {
    final shop = await _withSheet(
      () => ShopPickerSheet.show(
        context: context,
        shops: _shops,
        selectedId: _selectedShopId ?? 0,
      ),
    );
    if (shop == null || !mounted) return;
    setState(() {
      _selectedShopId = shop.id;
      _selectedShopName = shop.name;
    });
  }

  /// 币种选择器（换算仍由 bridge 完成）。
  Future<void> _pickCurrency() async {
    final c = await _withSheet(
      () => CurrencyPickerSheet.show(
        context: context,
        currencies: _currencies,
        selectedId: _currencyId,
      ),
    );
    if (c == null || !mounted) return;
    setState(() {
      _currencyId = c.id;
      _currencyRate = c.rateX1000;
    });
    await _refreshConvertedHint();
  }

  /// 顶栏账本选择器。
  Future<void> _pickBook() async {
    if (widget.editId != null) return;
    final book = await _withSheet(
      () => BookPickerSheet.show(context: context, books: _books),
    );
    if (book == null || !mounted) return;
    await _switchBook(book);
  }

  /// 备注弹层（系统 IME；弹层打开时自绘键盘隐藏）。
  Future<void> _openRemark() async {
    final text = await _withSheet(
      () => RemarkSheet.show(
        context: context,
        initial: _remark,
        recent: _recentRemarks,
      ),
    );
    if (text == null || !mounted) return;
    setState(() => _remark = text);
  }

  /// 计算器弹层：结果（> 0，整数分）回填金额。
  Future<void> _openCalculator() async {
    final cents = await _withSheet(
      () => CalculatorSheet.show(context: context),
    );
    if (cents == null || cents <= 0 || !mounted) return;
    prefillCents(_amount, cents);
    setState(() {});
    await _refreshConvertedHint();
  }

  /// 日期选择（Material 日历；保留原时间）。
  Future<void> _pickDate() async {
    final old = DateTime.fromMillisecondsSinceEpoch(_occurredMs);
    final picked = await showDatePicker(
      context: context,
      initialDate: old,
      firstDate: DateTime(2000),
      lastDate: DateTime(2100),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _occurredMs = DateTime(
        picked.year,
        picked.month,
        picked.day,
        old.hour,
        old.minute,
      ).millisecondsSinceEpoch;
    });
  }

  /// 时间选择（Material 时钟；保留原日期）。
  Future<void> _pickTime() async {
    final old = DateTime.fromMillisecondsSinceEpoch(_occurredMs);
    final picked = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(old),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _occurredMs = DateTime(
        old.year,
        old.month,
        old.day,
        picked.hour,
        picked.minute,
      ).millisecondsSinceEpoch;
    });
  }

  /// 还款日（借贷；本地占位，TODO 待 bridge 提供字段）。
  Future<void> _pickDueDate() async {
    final initial = DateTime.fromMillisecondsSinceEpoch(
      _dueDateMs ?? _occurredMs,
    );
    final picked = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: DateTime(2000),
      lastDate: DateTime(2100),
    );
    if (picked == null || !mounted) return;
    setState(() => _dueDateMs = picked.millisecondsSinceEpoch);
  }

  /// 外币换算提示刷新（bridge 计算；基准币下为空操作）。
  Future<void> _refreshConvertedHint() async {
    final info = _info;
    final cents = _amount.cents;
    if (info == null || cents <= 0 || _currencyId == info.currencyId) {
      if (mounted) setState(() => _convertedHint = '');
      return;
    }
    try {
      final r = await currencyAmountFields(
        baseCurrencyId: info.currencyId,
        selectedCurrencyId: _currencyId,
        inputCents: cents,
        rateX1000: _currencyRate,
      );
      if (!mounted) return;
      setState(() => _convertedHint = formatCents(r.amountCents));
    } catch (_) {
      if (mounted) setState(() => _convertedHint = '');
    }
  }

  // ==========================================================================
  // 保存
  // ==========================================================================

  /// 保存（新建 / 编辑）：校验 → create_* / update_detail → 标签 / 分摊 / 报销态落库。
  ///
  /// [again] 为 true 表示「再记」：成功后停留本页，清空金额与备注，其余保留（§3.3）。
  Future<void> _save({required bool again}) async {
    final s = stringsOf(context);
    final info = _info;
    if (info == null || _saving) return;
    final cents = _amount.cents;
    if (cents <= 0) {
      _toast(s.msgEnterAmount);
      return;
    }
    final account = _selectedAccount;
    if (account == null) {
      _toast(s.msgSelectAccount);
      return;
    }
    if (_kind != EntryKind.transfer && _selectedCategory == null) {
      _toast(s.msgSelectCategory);
      return;
    }
    if (_kind == EntryKind.transfer) {
      if (_selectedTarget == null) {
        _toast(s.msgSelectTargetAccount);
        return;
      }
      // 转账两账户相同 → 拒绝（§4）
      if (_selectedTarget == account) {
        _toast(s.msgSameAccounts);
        return;
      }
    }
    if (_kind == EntryKind.loan &&
        _members.isNotEmpty &&
        _selectedMemberId == null) {
      _toast(s.msgSelectCounterparty);
      return;
    }
    setState(() => _saving = true);
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final remark = _remark.trim();
    final editId = widget.editId;
    try {
      // 分摊需要「基准币金额」：金额换算口径只在 Rust（与 create_* 内部一致）
      final baseCents = await _baseCentsFor(cents, info);
      final int detailId;
      if (editId != null) {
        await updateDetail(
          id: editId,
          detailType: _detailType,
          amountCents: cents,
          groupId: _selectedGroup ?? 0,
          categoryId: _selectedCategory ?? 0,
          accountId: account,
          targetAccountId: _selectedTarget ?? 0,
          occurredAtMs: _occurredMs,
          nowMs: nowMs,
          remark: remark,
          currencyId: _currencyId,
          currencyRateX1000: _currencyRate,
        );
        detailId = editId;
      } else {
        detailId = switch (_kind) {
          EntryKind.expense => await createExpense(
            bookId: info.bookId,
            amountCents: cents,
            groupId: _selectedGroup ?? 0,
            categoryId: _selectedCategory ?? 0,
            accountId: account,
            occurredAtMs: _occurredMs,
            remark: remark,
            currencyId: _currencyId,
            currencyRateX1000: _currencyRate,
          ),
          EntryKind.income => await createIncome(
            bookId: info.bookId,
            amountCents: cents,
            groupId: _selectedGroup ?? 0,
            categoryId: _selectedCategory ?? 0,
            accountId: account,
            occurredAtMs: _occurredMs,
            remark: remark,
            currencyId: _currencyId,
            currencyRateX1000: _currencyRate,
          ),
          EntryKind.transfer => await createTransfer(
            bookId: info.bookId,
            amountCents: cents,
            accountId: account,
            targetAccountId: _selectedTarget ?? 0,
            occurredAtMs: _occurredMs,
            remark: remark,
            currencyId: _currencyId,
            currencyRateX1000: _currencyRate,
          ),
          EntryKind.loan => await createLoan(
            bookId: info.bookId,
            amountCents: cents,
            groupId: _selectedGroup ?? 0,
            categoryId: _selectedCategory ?? 0,
            accountId: account,
            occurredAtMs: _occurredMs,
            remark: remark,
            currencyId: _currencyId,
            currencyRateX1000: _currencyRate,
          ),
        };
      }
      // 标签：编辑态总是同步（含清空）；新建只在选了标签时写入
      if (editId != null || _selectedTagIds.isNotEmpty) {
        await setDetailTags(
          detailId: detailId,
          tagIds: Int64List.fromList(_selectedTagIds),
        );
      }
      // 成员分摊：角色 chip 仅支出/收入有；只在用户改过或新建时写入（不覆盖多成员历史）
      final memberId = _selectedMemberId;
      final hasRoleChip =
          _kind == EntryKind.expense || _kind == EntryKind.income;
      if (hasRoleChip &&
          memberId != null &&
          (_memberTouched || editId == null)) {
        await setDetailMembers(
          detailId: detailId,
          shares: <MemberShareDto>[
            MemberShareDto(
              memberId: memberId,
              amountCents: baseCents,
              isCustom: false,
            ),
          ],
        );
      }
      // 报销状态：编辑态改过才回写（含改回 0）；新建时 0 即默认，省一次调用
      if (_bxTouched || (editId == null && _bxState != 0)) {
        await setBxState(id: detailId, state: _bxState);
      }
      if (!mounted) return;
      if (again && editId == null) {
        setState(() {
          _amount.clear();
          _remark = '';
          _convertedHint = '';
          _memberTouched = false;
          _saving = false;
        });
      } else {
        Navigator.of(context).pop(true);
      }
    } catch (e) {
      _fail('${s.msgSaveFailed}: $e');
    }
  }

  /// 当前金额的基准币金额（基准币直返；外币经 bridge 换算）。
  Future<int> _baseCentsFor(int cents, AppInfo info) async {
    if (_currencyId == info.currencyId) return cents;
    final r = await currencyAmountFields(
      baseCurrencyId: info.currencyId,
      selectedCurrencyId: _currencyId,
      inputCents: cents,
      rateX1000: _currencyRate,
    );
    return r.amountCents;
  }

  /// 统一错误出口：复位加载/保存态并提示。
  void _fail(String message) {
    if (!mounted) return;
    setState(() {
      _loading = false;
      _saving = false;
    });
    _toast(message);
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
    return Scaffold(
      appBar: _buildAppBar(s),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : SafeArea(
              top: false,
              child: Column(
                children: <Widget>[
                  // 四档页签（文字 + 2dp 下划线）
                  CreateTabs(
                    labels: <String>[
                      s.kindExpense,
                      s.kindIncome,
                      s.kindTransfer,
                      s.kindLoan,
                    ],
                    selectedIndex: _kind.index,
                    onChanged: (int i) => _switchKind(EntryKind.values[i]),
                  ),
                  Divider(
                    height: Tokens.dividerThickness,
                    thickness: Tokens.dividerThickness,
                  ),
                  Expanded(
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.all(Tokens.s8),
                      child: AppCard(
                        padding: EdgeInsets.zero,
                        child: _buildBody(s),
                      ),
                    ),
                  ),
                  // 自绘键盘：弹层（含备注 IME）打开时让位（§3.5 / WP-12 教训）
                  if (!_sheetOpen)
                    KeyPad(
                      againLabel: s.keyAgain,
                      saveLabel: s.save,
                      enabled: !_saving,
                      onDigit: _pushDigit,
                      onDot: _pushDot,
                      onBackspace: _pushBackspace,
                      onCalculator: _openCalculator,
                      onSaveAndAgain: widget.editId == null && _canSave
                          ? () => _save(again: true)
                          : null,
                      onSave: _canSave ? () => _save(again: false) : null,
                    ),
                ],
              ),
            ),
    );
  }

  /// 金额 > 0 且未在保存中才允许保存（金额 0 时按钮置灰，§3.2）。
  bool get _canSave => _amount.cents > 0 && !_saving;

  void _pushDigit(int d) {
    if (!_amount.pushDigit(d)) return;
    setState(() {});
    _refreshConvertedHint();
  }

  void _pushDot() {
    if (!_amount.pushDot()) return;
    setState(() {});
  }

  void _pushBackspace() {
    if (!_amount.pushBackspace()) return;
    setState(() {});
    _refreshConvertedHint();
  }

  /// 顶栏：← 账本名▾（编辑态为「编辑明细」）…… ♡模板 ⚙设置。
  PreferredSizeWidget _buildAppBar(RstarStrings s) {
    final theme = Theme.of(context);
    final isEdit = widget.editId != null;
    final bookName = _info?.bookName ?? '';
    return AppBar(
      leading: IconButton(
        icon: const Icon(Icons.arrow_back),
        tooltip: MaterialLocalizations.of(context).backButtonTooltip,
        onPressed: () => Navigator.of(context).maybePop(),
      ),
      titleSpacing: 0,
      title: isEdit
          ? Text(s.editTitle, style: theme.textTheme.titleLarge)
          : InkWell(
              onTap: _pickBook,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Flexible(
                    child: Text(
                      bookName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleLarge,
                    ),
                  ),
                  const SizedBox(width: Tokens.s4),
                  Icon(Icons.arrow_drop_down, size: Tokens.iconLg),
                ],
              ),
            ),
      actions: <Widget>[
        // 原版顶栏右侧是文字按钮「模板」+「设置」（04-detail-create.xml #action_template）。
        // 这里保留文字形（图标用 ♡ 会读成「收藏」，语义不符）。
        TextButton(
          // TODO(WP-24)：记账模板（模板列表 / 套用）
          onPressed: () => _toast(s.msgNoTemplate),
          child: Text(s.templates),
        ),
        IconButton(
          icon: const Icon(Icons.settings_outlined),
          tooltip: s.entrySettings,
          onPressed: () => Navigator.of(context).pushNamed('/settings'),
        ),
      ],
    );
  }

  /// 卡片主体：分类行 / 常用网格 / 账户行 / 备注行 / 两行 chips。
  Widget _buildBody(RstarStrings s) {
    final scheme = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        _categoryRow(s),
        if (_kind != EntryKind.transfer) _commonCategoryGrid(s),
        Divider(
          height: Tokens.dividerThickness,
          thickness: Tokens.dividerThickness,
        ),
        _accountRow(s),
        Divider(
          height: Tokens.dividerThickness,
          thickness: Tokens.dividerThickness,
        ),
        _remarkRow(s),
        Divider(
          height: Tokens.dividerThickness,
          thickness: Tokens.dividerThickness,
        ),
        const SizedBox(height: Tokens.s12),
        _attrChipRow1(s),
        const SizedBox(height: Tokens.s8),
        _attrChipRow2(s),
        if (_convertedHint.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(
              Tokens.s16,
              Tokens.s8,
              Tokens.s16,
              0,
            ),
            child: Text(
              '≈ $_convertedHint',
              style: TextStyle(
                fontSize: Tokens.fontCaption,
                color: scheme.primary,
              ),
            ),
          ),
        const SizedBox(height: Tokens.s16),
      ],
    );
  }

  /// 分类行：40dp 圆标 + 分类名 + › …… 金额大字（支出红 / 收入绿 / 转账借贷中性）。
  Widget _categoryRow(RstarStrings s) {
    final scheme = Theme.of(context).colorScheme;
    final isTransfer = _kind == EntryKind.transfer;
    final selected = _selectedCategory;
    CategoryDto? cat;
    for (final c in _cats) {
      if (c.id == selected) {
        cat = c;
        break;
      }
    }
    final name = cat?.name ?? (isTransfer ? s.kindTransfer : s.uncategorized);
    final icon = isTransfer
        ? Icons.swap_horiz
        : categoryIconFor(cat?.name ?? s.uncategorized);
    final color = isTransfer
        ? scheme.primary
        : Tokens.categoryColor(selected ?? 0);
    return InkWell(
      onTap: isTransfer ? null : _pickCategory,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: Tokens.rowHeight),
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: Tokens.s16,
            vertical: Tokens.s8,
          ),
          child: Row(
            children: <Widget>[
              CategoryAvatar(icon: icon, color: color),
              const SizedBox(width: Tokens.s12),
              Expanded(
                child: Row(
                  children: <Widget>[
                    Flexible(
                      child: Text(
                        name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: Tokens.fontBody,
                          fontWeight: FontWeight.w500,
                          color: scheme.onSurface,
                        ),
                      ),
                    ),
                    if (!isTransfer)
                      Icon(
                        Icons.chevron_right,
                        size: Tokens.iconMd,
                        color: scheme.onSurfaceVariant,
                      ),
                  ],
                ),
              ),
              const SizedBox(width: Tokens.s8),
              _amountText(context),
            ],
          ),
        ),
      ),
    );
  }

  /// 金额大字（40sp；按档位着色；等宽数字）。
  Widget _amountText(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final color = switch (_kind) {
      EntryKind.expense => Tokens.expenseOf(context),
      EntryKind.income => Tokens.incomeOf(context),
      EntryKind.transfer || EntryKind.loan => scheme.onSurface,
    };
    return Text(
      // 空缓冲显示 0.00（原版大字初值），输入中按原始键入回显
      _amount.isEmpty ? formatCents(0) : _amount.display,
      maxLines: 1,
      // 金额大字不随「字体大小」缩放（WP-21c）：40sp 再放大一档会挤掉同行分类名。
      textScaler: TextScaler.noScaling,
      style: TextStyle(
        fontSize: Tokens.fontAmount,
        fontWeight: FontWeight.w600,
        height: Tokens.lineTight,
        letterSpacing: Tokens.letterTight,
        color: color,
        fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
      ),
    );
  }

  /// 常用分类网格：4 列 × 3 行（chip 84×32，间距 8dp）。
  ///
  /// TODO(WP-22)：原版是跨组的「常用」固定集合（按使用频率），当前暂用当前组前 12 个
  /// （bridge 尚无 common_sort 标记，04 §5 差距表）。
  Widget _commonCategoryGrid(RstarStrings s) {
    if (_cats.isEmpty) return const SizedBox.shrink();
    final cats = _cats.take(12).toList();
    const perRow = 4;
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: Tokens.s12,
        vertical: Tokens.s12,
      ),
      child: Column(
        children: <Widget>[
          for (var row = 0; row < 3; row++) ...<Widget>[
            if (row > 0) const SizedBox(height: Tokens.s8),
            Row(
              children: <Widget>[
                for (var col = 0; col < perRow; col++) ...<Widget>[
                  if (col > 0) const SizedBox(width: Tokens.s8),
                  Expanded(
                    child: row * perRow + col < cats.length
                        ? _gridChip(cats[row * perRow + col])
                        : const SizedBox(height: Tokens.chipHeight),
                  ),
                ],
              ],
            ),
          ],
        ],
      ),
    );
  }

  /// 网格里的单个分类 chip（选中 = 主色底白字）。
  Widget _gridChip(CategoryDto c) {
    final scheme = Theme.of(context).colorScheme;
    final selected = c.id == _selectedCategory;
    return Material(
      type: MaterialType.transparency,
      child: InkWell(
        onTap: () => setState(() => _selectedCategory = c.id),
        customBorder: const StadiumBorder(),
        child: AnimatedContainer(
          duration: Tokens.chipDuration,
          curve: Tokens.chipCurve,
          height: Tokens.chipHeight,
          alignment: Alignment.center,
          padding: const EdgeInsets.symmetric(horizontal: Tokens.s8),
          decoration: BoxDecoration(
            color: selected ? scheme.primary : scheme.surfaceContainerHighest,
            borderRadius: Tokens.brFull,
          ),
          child: Text(
            c.name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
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

  /// 账户行：支出「付款账户」/ 收入「收款账户」/ 转账「转出 ⇄ 转入」/ 借贷「对方 → 账户」。
  Widget _accountRow(RstarStrings s) {
    final scheme = Theme.of(context).colorScheme;
    Widget label(String text) => Text(
      text,
      style: TextStyle(fontSize: Tokens.fontBody, color: scheme.onSurface),
    );
    final padding = const EdgeInsets.symmetric(
      horizontal: Tokens.s16,
      vertical: Tokens.s8,
    );
    Widget row(Widget child) => ConstrainedBox(
      constraints: const BoxConstraints(minHeight: Tokens.rowHeight),
      child: Padding(padding: padding, child: child),
    );
    Widget accountValue(int? id) {
      final account = _accountById(id);
      if (account == null) {
        return Text(
          s.unselected,
          style: TextStyle(
            fontSize: Tokens.fontBody,
            color: scheme.onSurfaceVariant,
          ),
        );
      }
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Icon(
            accountKindIcon(account.kind),
            size: Tokens.iconMd,
            color: scheme.primary,
          ),
          const SizedBox(width: Tokens.s8),
          Flexible(
            child: Text(
              account.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: Tokens.fontBody,
                color: scheme.onSurface,
              ),
            ),
          ),
        ],
      );
    }

    switch (_kind) {
      case EntryKind.expense:
        return Material(
          type: MaterialType.transparency,
          child: InkWell(
            onTap: () async {
              final a = await _pickAccount(s.payAccount);
              if (a != null && mounted) setState(() => _selectedAccount = a.id);
            },
            child: row(
              Row(
                children: <Widget>[
                  label(s.payAccount),
                  const SizedBox(width: Tokens.s8),
                  Expanded(
                    child: Align(
                      alignment: Alignment.centerRight,
                      child: accountValue(_selectedAccount),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      case EntryKind.income:
        return Material(
          type: MaterialType.transparency,
          child: InkWell(
            onTap: () async {
              final a = await _pickAccount(s.receiveAccount);
              if (a != null && mounted) setState(() => _selectedAccount = a.id);
            },
            child: row(
              Row(
                children: <Widget>[
                  label(s.receiveAccount),
                  const SizedBox(width: Tokens.s8),
                  Expanded(
                    child: Align(
                      alignment: Alignment.centerRight,
                      child: accountValue(_selectedAccount),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      case EntryKind.transfer:
        return row(
          Row(
            children: <Widget>[
              Expanded(
                child: InkWell(
                  onTap: () async {
                    final a = await _pickAccount(s.fromAccount);
                    if (a != null && mounted) {
                      setState(() => _selectedAccount = a.id);
                    }
                  },
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: accountValue(_selectedAccount),
                  ),
                ),
              ),
              Icon(
                Icons.swap_horiz,
                size: Tokens.iconMd,
                color: scheme.onSurfaceVariant,
              ),
              Expanded(
                child: InkWell(
                  onTap: () async {
                    final a = await _pickAccount(s.toAccount);
                    if (a != null && mounted) {
                      setState(() => _selectedTarget = a.id);
                    }
                  },
                  child: Align(
                    alignment: Alignment.centerRight,
                    child: accountValue(_selectedTarget),
                  ),
                ),
              ),
            ],
          ),
        );
      case EntryKind.loan:
        final memberName = _memberName(s);
        return row(
          Row(
            children: <Widget>[
              Expanded(
                child: InkWell(
                  onTap: _pickMember,
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      memberName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: Tokens.fontBody,
                        color: _selectedMemberId == null
                            ? scheme.onSurfaceVariant
                            : scheme.onSurface,
                      ),
                    ),
                  ),
                ),
              ),
              Icon(
                Icons.arrow_forward,
                size: Tokens.iconMd,
                color: scheme.onSurfaceVariant,
              ),
              Expanded(
                child: InkWell(
                  onTap: () async {
                    final a = await _pickAccount(s.accountLabel);
                    if (a != null && mounted) {
                      setState(() => _selectedAccount = a.id);
                    }
                  },
                  child: Align(
                    alignment: Alignment.centerRight,
                    child: accountValue(_selectedAccount),
                  ),
                ),
              ),
            ],
          ),
        );
    }
  }

  /// 角色 chip 文案（未选 = 无成员）。
  String _roleLabel(RstarStrings s) =>
      _selectedMemberId == null ? s.noMember : _memberName(s);

  /// 借贷对方名称（未选时「未选择」）。
  String _memberName(RstarStrings s) {
    for (final m in _members) {
      if (m.id == _selectedMemberId) return m.name;
    }
    return s.unselected;
  }

  AccountDto? _accountById(int? id) {
    if (id == null) return null;
    for (final a in _accounts) {
      if (a.id == id) return a;
    }
    return null;
  }

  /// 备注行：`备注… 📷`；点文字区弹备注弹层，相机按钮占位（WP-24）。
  Widget _remarkRow(RstarStrings s) {
    final scheme = Theme.of(context).colorScheme;
    final hasRemark = _remark.isNotEmpty;
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: Tokens.rowHeight),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Material(
              type: MaterialType.transparency,
              child: InkWell(
                onTap: _openRemark,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: Tokens.s16,
                    vertical: Tokens.s12,
                  ),
                  child: Text(
                    hasRemark ? _remark : s.remarkEllipsis,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: Tokens.fontBody,
                      color: hasRemark
                          ? scheme.onSurface
                          : scheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ),
            ),
          ),
          IconButton(
            icon: const Icon(Icons.photo_camera_outlined),
            tooltip: s.addPhoto,
            // TODO(WP-24)：相机 / 相册 + 文件路径存储（04 §5 差距表）
            onPressed: () => _toast(s.comingSoon),
          ),
        ],
      ),
    );
  }

  /// 属性 chips 第一行：日期 / 时间 / 角色 / 标签 / 商家 / 优惠 / 手续费 / 还款日 / 币种。
  Widget _attrChipRow1(RstarStrings s) {
    final t = DateTime.fromMillisecondsSinceEpoch(_occurredMs);
    final now = DateTime.now();
    final isToday =
        t.year == now.year && t.month == now.month && t.day == now.day;
    final weekday = s.weekday(t.weekday - 1);
    final dateLabel = isToday
        ? '${s.todayMarker} $weekday'
        : '${two(t.month)}-${two(t.day)} $weekday';
    final chips = <Widget>[
      AttrChip(label: dateLabel, onTap: _pickDate),
      AttrChip(label: '${two(t.hour)}:${two(t.minute)}', onTap: _pickTime),
      if (_kind == EntryKind.expense || _kind == EntryKind.income)
        AttrChip(label: _roleLabel(s), onTap: _pickMember),
      AttrChip(label: _tagLabel(s), onTap: _pickTags),
      if (_kind == EntryKind.expense || _kind == EntryKind.income)
        AttrChip(
          label: _selectedShopName.isEmpty ? s.noShop : _selectedShopName,
          onTap: _pickShop,
        ),
      if (_kind == EntryKind.expense)
        AttrChip(
          label: _discounted ? s.discountLabel : s.noDiscount,
          // TODO(WP-22)：优惠金额需 bridge 入参（detail.preferential 已有列）
          onTap: () => setState(() => _discounted = !_discounted),
        ),
      if (_kind == EntryKind.transfer)
        AttrChip(
          label: _hasFee ? s.feeLabel : s.noFee,
          // TODO(WP-22)：手续费/补贴金额需 bridge 入参（detail.fee 已有列）
          onTap: () => setState(() => _hasFee = !_hasFee),
        ),
      if (_kind == EntryKind.loan)
        AttrChip(
          label: _dueDateMs == null
              ? s.dueDate
              : '${s.dueDate} ${_monthDay(_dueDateMs!)}',
          // TODO(WP-22)：还款日需 bridge 字段（v1 detail 表暂无）
          onTap: _pickDueDate,
        ),
      AttrChip(label: _currencyLabel(s), onTap: _pickCurrency),
    ];
    return AttrChipRow(children: chips);
  }

  /// 属性 chips 第二行：付款态 / 报销态 / 退款 / 计入收支和预算（原地循环，不弹层）。
  Widget _attrChipRow2(RstarStrings s) {
    if (_kind == EntryKind.transfer || _kind == EntryKind.loan) {
      return const SizedBox.shrink();
    }
    final paidLabel = _kind == EntryKind.expense
        ? (_paid ? s.paid : s.unpaid)
        : (_paid ? s.received : s.notReceived);
    return AttrChipRow(
      children: <Widget>[
        AttrChip(
          label: paidLabel,
          // TODO(WP-22)：付款/收款态 detail 表无独立列（借旧 UI 语义先做本地切换）
          onTap: () => setState(() => _paid = !_paid),
        ),
        AttrChip(
          label: switch (_bxState) {
            1 => s.bxPending,
            2 => s.bxDone,
            _ => s.bxNot,
          },
          highlighted: _bxState != 0,
          // 非报销 → 待报销 → 已报销 → 非报销（落库 setBxState）
          onTap: () => setState(() {
            _bxState = (_bxState + 1) % 3;
            _bxTouched = true;
          }),
        ),
        AttrChip(
          label: _refundCents > 0
              ? '${s.refundLabel} ${formatCents(_refundCents)}'
              : s.noRefund,
          highlighted: _refundCents > 0,
          // TODO(WP-22)：退款金额需 bridge 入参；本轮循环设为「全额退款」
          onTap: () => setState(() {
            _refundCents = _refundCents > 0 ? 0 : _amount.cents;
          }),
        ),
        AttrChip(
          label: _includeInBudget
              ? s.includeInBudgetLabel
              : s.excludeFromBudget,
          // TODO(WP-22)：not_include 需 bridge 入参（update_detail 未透传）
          onTap: () => setState(() => _includeInBudget = !_includeInBudget),
        ),
      ],
    );
  }

  /// 标签 chip 文案（无选中 = 无标签；单个 = 名称；多个 = 名称 +计数）。
  String _tagLabel(RstarStrings s) {
    if (_selectedTagIds.isEmpty) return s.noTag;
    final names = <String>[];
    for (final t in _tags) {
      if (_selectedTagIds.contains(t.id)) names.add(t.name);
    }
    if (names.isEmpty) return s.noTag;
    if (names.length == 1) return names.first;
    return '${names.first} +${names.length - 1}';
  }

  /// 币种 chip 文案（基准币显示代码，如「人民币」）。
  String _currencyLabel(RstarStrings s) {
    for (final c in _currencies) {
      if (c.id == _currencyId) return c.code;
    }
    return s.yuan;
  }

  /// 毫秒 → 本地 `MM-DD`（还款日 chip）。
  String _monthDay(int ms) {
    final t = DateTime.fromMillisecondsSinceEpoch(ms);
    return '${two(t.month)}-${two(t.day)}';
  }
}
