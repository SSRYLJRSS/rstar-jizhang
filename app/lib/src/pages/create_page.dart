// 记一笔页（WP-18 整体重做）：新建 / 编辑双模式，四档页签 + 分类行 + 常用网格 +
// 账户行 + 备注弹层 + 两行属性 chips + 自绘键盘。
//
// 规格：`docs/ui-spec/04-spec-create.md`（结构 §1 / 四档差异 §2 / 交互 §3 / 校验 §4）。
// 纪律（ADR-0017）：
// - 结构与顺序以 04 规格为准；颜色/圆角/字号只取 `design/tokens.dart`；
// - 金额只用 `amount.dart` 的 AmountInput（i64 分，禁 double）；
// - 备注只能走弹层 + 系统 IME（页面内不嵌 TextField，避免与自绘键盘抢屏）；
// - 时间等业务口径在 Rust 侧，Dart 只渲染与传参。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show Int64List;
import 'package:geolocator/geolocator.dart';
import 'package:material_ui/material_ui.dart';

import '../amount.dart';
import '../backup_service.dart';
import '../category_style.dart';
import '../currency.dart';
import '../cloud/photo_sync_service.dart';
import '../design/components/app_card.dart';
import '../design/components/category_avatar.dart';
import '../design/components/key_pad.dart';
import '../design/components/money_text.dart';
import '../design/tokens.dart';
import '../format.dart';
import '../l10n.dart';
import '../photo/photo_source_sheet.dart';
import '../photo_store.dart';
import '../platform/channel.dart';
import '../rust/api.dart';
import 'create/account_picker.dart';
import 'create_settings_page.dart'
    show
        createDefaultAccountKeyForBook,
        kCreateCommonCategoryCountKey,
        kCreateCommonRemarksKey,
        kCreateDefaultAccountKey,
        kCreateResetAmountKey;
import 'create/attr_chip.dart';
import 'create/attr_picker_sheets.dart';
import 'create/calculator_sheet.dart';
import 'create/category_copy.dart';
import 'create/category_picker.dart';
import 'create/combo_account_sheet.dart';
import 'create/create_data_source.dart';
import 'create/create_tabs.dart';
import 'create/remark_sheet.dart';
import 'create/refund_sheet.dart';
import 'create/template_sheet.dart';
import '../design/components/responsive_body.dart';

/// 记账类型四档（对照旧 UI EntryKind；顺序即页签顺序）。
enum EntryKind { expense, income, transfer, loan }

/// 跨账本复制分类（生产走 bridge `listCategoryTree`/`insertGroup`/`insertCategory`；
/// 测试注入计数结果）。
typedef CategoryCopier = Future<CategoryCopyResult> Function(int fromBookId);

/// 复制分类默认覆盖的四档：支出/收入/转账/借贷（顺序同页签）。
///
/// 新增分类的 `use_count` 保持写入默认 0，不改 bridge；常用分类排序按分类树顺序
/// （`common_sort, sort, id`）取前 N，不读 `use_count`。
const List<int> kCategoryCopyDetailTypes = <int>[0, 1, 2, 3];

/// 记一笔页。
class CreatePage extends StatefulWidget {
  /// 创建记一笔页。
  const CreatePage({
    super.key,
    this.editId,
    this.dataSource = const BridgeCreateDataSource(),
    this.initialKind,
    this.initialPaid,
    this.initialAccountId,
    this.categoryCopier,
    this.openCategories,
    this.deleteDetail,
  });

  /// 编辑目标明细 id（null = 新建模式）。
  final int? editId;

  /// 数据源（默认走 bridge；测试注入合成数据）。
  final CreateDataSource dataSource;

  /// 新建时的初始档位（应收应付页跳转用；null = 支出）。
  final EntryKind? initialKind;

  /// 新建时的初始收付状态（false = 待收/待付预记）；null = 已付。
  final bool? initialPaid;

  /// 新建时的预选付款账户 id（仅当该账户属于当前账本时生效；编辑态忽略）。
  final int? initialAccountId;

  /// 跨账本复制分类（null = 走 bridge；测试注入固定结果）。
  final CategoryCopier? categoryCopier;

  /// 打开分类管理页（null = push `/categories`；测试注入以便断言返回后的重载）。
  final Future<void> Function()? openCategories;

  /// 编辑态顶栏删除回调（null = 组合走 `dataSource.deleteCombo`、单笔走 `softDeleteDetails`）。
  final Future<void> Function(int id)? deleteDetail;

  @override
  State<CreatePage> createState() => _CreatePageState();
}

class _CreatePageState extends State<CreatePage> {
  // ---- 基础 ----
  AppInfo? _info;
  EntryKind _kind = EntryKind.expense;

  /// 每档独立金额缓冲：原版四档是 ViewPager 的四个页面，各持自己的 tv_amount，
  /// 切档不串值（06-tab-transfer.xml 里转账页初值仍是 0.00）。
  Map<EntryKind, AmountInput> _amounts = <EntryKind, AmountInput>{};
  bool _amountsReady = false;
  int _amountDecimals = 2;
  CurrencyInfo? _scopeCurrency;
  bool _scopeLegacyAuditReadOnly = false;

  /// 当前账本有效显示币种（单币种写入口径：金额小数位来自这里）。
  ///
  /// 跨账本编辑优先使用明细所属账本的币种，避免沿用全局作用域币种（A08）；
  /// 同账本编辑与新建沿用根作用域币种 → `AppInfo` 有效显示币种 → CNY。
  CurrencyInfo get _selectedCurrency {
    final editBook = _editBook;
    if (_isCrossBookEdit && editBook != null) {
      return displayCurrencyForBookDto(editBook);
    }
    final scope = _scopeCurrency;
    if (scope != null) return scope;
    final info = _info;
    return info == null ? CurrencyInfo.cny : displayCurrencyForAppInfo(info);
  }

  /// 旧非 RMB 待审计只读（跨账本编辑按所属账本判定，A08）。
  bool get _legacyReadOnly {
    final editBook = _editBook;
    if (_isCrossBookEdit && editBook != null) {
      return editBook.legacyAuditReadOnly;
    }
    return _info?.legacyAuditReadOnly ?? _scopeLegacyAuditReadOnly;
  }

  /// 当前表单操作的账本 id（编辑态恒为明细所属账本，不切全局账本，A08）。
  int get _effectiveBookId {
    final editBookId = _editBookId;
    if (editBookId != null && editBookId > 0) return editBookId;
    return _info?.bookId.toInt() ?? 1;
  }

  /// 当前表单账本名称。
  String get _effectiveBookName => _editBook?.name ?? _info?.bookName ?? '';

  /// 是否处于跨账本上下文（明细所属账本 != 当前全局账本；复制脱离后仍保持归属，A08/B05）。
  bool get _isCrossBookEdit =>
      _info != null &&
      _editBookId != null &&
      _editBookId != _info!.bookId.toInt();

  /// A08 编辑明细所属账本元数据（跨账本编辑时与全局 `_info` 解耦）。
  int? _editBookId;
  BookDto? _editBook;

  /// A13 原始 `budget_exclude` 值（编辑单笔或组合时原样回传，防止误清零）。
  bool? _detailBudgetExclude;

  /// 原始单据的 `detailType`、`bxState`、`preferentialCents`（用于历史脏数据只读提示与保留）。
  int? _detailOrigDetailType;
  int _detailOrigBxState = 0;
  int _detailOrigPrefCents = 0;

  /// B08 / UX-02a：本页期间是否至少成功保存过一次（含「再记」）。
  bool _savedAny = false;

  /// B05：脏检查基线快照与返回弹窗防重入标记。
  String? _initialSnapshot;
  bool _handlingPop = false;

  /// 头像/缩略图路径缓存（避免重建反复异步查路径闪烁）。
  final Map<String, Future<String>> _photoFutures = <String, Future<String>>{};

  /// 表单当前状态快照（用于 PopScope 脏检查）。
  String _formSnapshot() {
    final partsSig = _comboParts == null
        ? ''
        : _comboParts!.map((p) => '${p.accountId}:${p.amountCents}').join(',');
    return [
      _kind.index,
      _amount.cents,
      _selectedGroup ?? 0,
      _selectedCategory ?? 0,
      _selectedAccount ?? 0,
      _selectedTarget ?? 0,
      _selectedMemberId ?? 0,
      _occurredMs,
      _remark,
      _photos.join('|'),
      _address,
      _bxState,
      _paid,
      _includeInBudget,
      _dueDateMs ?? 0,
      _preferentialCents,
      _feeCents,
      partsSig,
    ].join('\x1f');
  }

  bool get _isDirty =>
      !_loading &&
      _initialSnapshot != null &&
      _formSnapshot() != _initialSnapshot;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _scopeCurrency = CurrencyScope.maybeCurrencyOf(context);
    _scopeLegacyAuditReadOnly = CurrencyScope.legacyAuditReadOnlyOf(context);
    _syncAmountDecimals();
  }

  /// 按当前账本有效显示币种小数位重建金额缓冲（0/2 切换时用同一 half-up 规则回填）。
  void _syncAmountDecimals() {
    final d = _selectedCurrency.decimals == 0 ? 0 : 2;
    if (!_amountsReady) {
      _amountsReady = true;
      _amountDecimals = d;
      _amounts = <EntryKind, AmountInput>{
        for (final k in EntryKind.values) k: AmountInput(decimals: d),
      };
      return;
    }
    if (d == _amountDecimals) return;
    _amounts = <EntryKind, AmountInput>{
      for (final k in EntryKind.values) k: _migrateAmountInput(_amounts[k], d),
    };
    _amountDecimals = d;
  }

  /// 切换账本导致小数位变化时重建缓冲：按旧分值与新小数位回填，空态保持空。
  AmountInput _migrateAmountInput(AmountInput? old, int decimals) {
    final next = AmountInput(decimals: decimals);
    if (old == null || old.isEmpty) return next;
    prefillCents(next, old.cents, decimals: decimals);
    if (old.negative && !next.isEmpty) next.toggleSign();
    return next;
  }

  /// 当前档位的金额缓冲（所有既有引用共用此入口）。
  AmountInput get _amount => _amounts[_kind]!;

  /// 每档已选分类（同理由，切档回来仍是原来那次选择）。
  final Map<EntryKind, (int?, int?)> _kindPicked = <EntryKind, (int?, int?)>{};
  bool _loading = true;
  bool _saving = false;

  /// 编辑态点「复制」后脱离原明细，改按新建保存（原版 `copy()` 语义）。
  bool _detached = false;

  /// 当前编辑目标（复制后为 null）。
  int? get _editId => _detached ? null : widget.editId;

  /// 是否处于编辑态（复制后变回新建态）。
  bool get _isEditing => _editId != null;

  /// 复制时保留原发生时间的配置键（原版同名字段 `copy_save_time`）。
  static const String _copySaveTimeKey = 'copy_save_time';

  /// 是否有弹层打开（打开时隐藏自绘键盘，避免与 IME / 弹层抢屏）。
  bool _sheetOpen = false;

  // ---- 分类（当前档位的组 / 二级分类 / 选择器树） ----
  List<CategoryGroupTreeDto> _tree = [];
  int? _selectedGroup;
  List<CategoryDto> _cats = [];
  int? _selectedCategory;

  /// 分类图标/颜色（F3-04；未设置的分类走名称/id 兜底）。
  Map<int, CategoryStyle> _catStyles = const <int, CategoryStyle>{};

  // ---- 账户 ----
  List<AccountDto> _accounts = [];
  int? _selectedAccount;
  int? _selectedTarget;

  // ---- 成员（仅服务借贷对方） ----
  List<MemberDto> _members = [];

  /// 借贷「对方」选择（仅借贷档使用；ADR-0081 成员只服务借贷对方）。
  int? _selectedMemberId;

  /// 借贷对方是否被用户改过（编辑未改时按补丁语义不回写）。
  bool _memberTouched = false;

  /// 已保存借贷对方的名字/软删标记：成员列表只含 live 成员，
  /// 编辑旧借贷时靠它回显已删除对方（ADR-0081）。
  String _counterpartyName = '';
  bool _counterpartyDeleted = false;

  // ---- 账本 / 时间 / 备注 ----
  List<BookDto> _books = [];
  int _occurredMs = 0;
  String _remark = '';
  List<String> _recentRemarks = [];

  /// 「再记一笔」是否清空金额（F3-03 设置项）。
  bool _resetAmountAfterSave = true;

  /// 设置页维护的常用备注（与最近备注合并展示）。
  List<String> _commonRemarks = <String>[];

  /// 常用分类数量（设置页可配，4..12；默认 8）。
  int _commonCategoryCount = 8;

  static List<String> _parseConfigRemarks(String raw) {
    if (raw.isEmpty) return <String>[];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        return decoded
            .whereType<String>()
            .map((e) => e.trim())
            .where((e) => e.isNotEmpty)
            .toList(growable: false);
      }
    } catch (_) {
      // 脏值忽略
    }
    return <String>[];
  }

  /// 账单照片（数据库相对路径；v6）。
  List<String> _photos = <String>[];

  /// 消费地址（v6；可手填或取定位坐标）。
  String _address = '';

  /// 正在取定位。
  bool _locating = false;

  // ---- 属性 chips（循环切换项） ----
  /// 报销状态（0 非报销 / 1 待报销 / 2 已报销；落库走 setBxState）。
  int _bxState = 0;

  /// 报销状态是否被用户改过（编辑态未改不回写）。
  bool _bxTouched = false;

  /// 已付款 / 已收款（落库 `details.paid`；RP-31）。
  bool _paid = true;

  /// 计入收支和预算（落库 `details.not_include` 取反；RP-31）。
  bool _includeInBudget = true;

  /// 借贷还款日（落库 `details.due_date_ms`；RP-31）。
  int? _dueDateMs;

  /// 编辑态父单原金额（退款上限的基准；不随未保存的金额修改变化）。
  int _parentAmountCents = 0;

  /// 编辑态已退款累计（`details.refund_amount_cents`，保存退款后刷新）。
  int _refundCents = 0;

  /// 优惠/手续费（ADR-0045：只记录与展示，不改余额/统计）。
  int _preferentialCents = 0;
  int _feeCents = 0;

  /// 「更多」是否已展开（未设置的优惠/手续费行在展开后出现；保存/再记后折叠）。
  bool _showMoreFields = false;

  /// 组合账户分片（F1-03；null = 普通单账户）。编辑组合时的组根 id。
  List<ComboPartInput>? _comboParts;
  int _comboGroupId = 0;

  // ---- 字段错误（错误靠近字段；保存失败保留全部输入） ----
  String? _amountError;
  String? _categoryError;
  String? _accountError;
  String? _memberError;
  String? _targetError;
  String? _saveError;

  @override
  void initState() {
    super.initState();
    final initKind = widget.initialKind;
    if (initKind != null) _kind = initKind;
    final initPaid = widget.initialPaid;
    if (initPaid != null) _paid = initPaid;
    _occurredMs = DateTime.now().millisecondsSinceEpoch;
    photoPathRevision.addListener(_onPhotoRevisionChanged);
    _bootstrap();
  }

  @override
  void dispose() {
    photoPathRevision.removeListener(_onPhotoRevisionChanged);
    _photoFutures.clear();
    super.dispose();
  }

  void _onPhotoRevisionChanged() {
    if (!mounted) return;
    setState(_photoFutures.clear);
  }

  // ==========================================================================
  // 数据加载
  // ==========================================================================

  /// 初始化：先开库并取账本列表；编辑态先读明细并按所属账本加载上下文（A08，禁调 switchBook）。
  Future<void> _bootstrap() async {
    try {
      final info = await widget.dataSource.openDatabase();
      if (!mounted) return;
      _info = info;
      _books = await widget.dataSource.loadBooks();
      if (!mounted) return;
      final editId = widget.editId;
      if (editId != null) {
        final d = await widget.dataSource.loadDetail(editId);
        if (!mounted) return;
        // 编辑白名单（系统行只读；支出/收入/转账/借贷可编辑，ADR-0081）
        if (!detailEditable(d.detailType)) {
          _fail(stringsOf(context).msgSaveFailed);
          return;
        }
        // A08：按 DetailDto.bookId 切换页内上下文，禁止调 switchBook 污染全局账本。
        final ownerBookId = d.bookId.toInt() > 0
            ? d.bookId.toInt()
            : info.bookId.toInt();
        _editBookId = ownerBookId;
        _editBook = null;
        for (final b in _books) {
          if (b.id.toInt() == ownerBookId) {
            _editBook = b;
            break;
          }
        }
        await _loadDictionaries(ownerBookId);
        if (!mounted) return;
        _applyDetail(d);
        // 组合账户：回显各分片金额并把总额预填为分片合计（F1-03 / CT-02）。
        if (d.comboGroupId > 0) {
          final parts = await widget.dataSource.loadComboParts(editId);
          if (!mounted) return;
          if (parts.length > 1) {
            _comboParts = <ComboPartInput>[
              for (final p in parts)
                ComboPartInput(
                  accountId: p.accountId,
                  amountCents: p.amountCents,
                  targetAccountId: 0,
                ),
            ];
            _comboGroupId = d.comboGroupId.toInt();
            final comboTotal = parts.fold<int>(
              0,
              (sum, p) => sum + p.amountCents.toInt(),
            );
            final rootPart = parts.firstWhere(
              (p) => p.id.toInt() == d.comboGroupId.toInt(),
              orElse: () => parts.first,
            );
            _syncAmountDecimals();
            prefillCents(_amount, comboTotal);
            _parentAmountCents = comboTotal;
            _detailBudgetExclude = rootPart.budgetExclude;
            // 组合地址/照片/优惠/手续费只挂在组根行：从组根回填，避免从非组根
            // 分片编辑时丢图或把根行优惠/手续费清零（B-2 / CT-02）。
            _address = rootPart.address;
            // 防御拷贝：解析结果之外再包一层可增长列表，后续拍照/删图原地改。
            _photos = List<String>.of(parsePhotoPaths(rootPart.imgJson));
            if (_remark.trim().isEmpty && rootPart.comboName.isNotEmpty) {
              _remark = rootPart.comboName;
            }
            _feeCents = rootPart.feeCents.toInt();
            _detailOrigPrefCents = rootPart.preferentialCents.toInt();
            _preferentialCents = _kind == EntryKind.transfer
                ? 0
                : rootPart.preferentialCents.toInt();
          }
        }
        await _reloadSelectors(
          prefill: (
            groupId: d.groupId.toInt(),
            categoryId: d.categoryId.toInt(),
          ),
        );
      } else {
        // 新建账单的默认类型（设置页可改；编辑/外部指定入口优先）。
        if (widget.initialKind == null &&
            widget.dataSource is BridgeCreateDataSource) {
          final raw = int.tryParse(await getConfig(key: 'create_default_kind'));
          if (raw != null && raw >= 0 && raw < EntryKind.values.length) {
            _kind = EntryKind.values[raw];
          }
          final reset = await getConfig(key: kCreateResetAmountKey);
          _resetAmountAfterSave = reset.isEmpty || reset == '1';
          final count = int.tryParse(
            await getConfig(key: kCreateCommonCategoryCountKey),
          );
          _commonCategoryCount = (count ?? 8).clamp(4, 12);
          _commonRemarks = _parseConfigRemarks(
            await getConfig(key: kCreateCommonRemarksKey),
          );
        }
        await _loadDictionaries(info.bookId.toInt());
        if (!mounted) return;
        if (_commonRemarks.isNotEmpty) {
          _recentRemarks = <String>[
            ..._recentRemarks,
            ..._commonRemarks.where((e) => !_recentRemarks.contains(e)),
          ];
        }
        await _reloadSelectors();
      }
      if (!mounted) return;
      _initialSnapshot = _formSnapshot();
      setState(() => _loading = false);
    } catch (e) {
      if (!mounted) return;
      final s = stringsOf(context);
      _fail(userError(e, s, fallback: s.loadFailed));
    }
  }

  /// 账本维度的公共字典（成员 / 常用备注 / 分类样式）。
  ///
  /// 标签/商家字典不再加载（入口已停用）；成员只服务借贷款「对方」选择器。
  Future<void> _loadDictionaries(int bookId) async {
    _members = await widget.dataSource.loadMembers(bookId);
    _recentRemarks = await widget.dataSource.loadRecentRemarks(bookId);
    _catStyles = parseCategoryStyles(
      await widget.dataSource.loadCategoryStyles(bookId),
    );
    _syncAmountDecimals();
    // 成员只服务借贷对方选择；新建不预选，借贷有 live 成员时保存前必选。
    _selectedMemberId = null;
    _counterpartyName = '';
    _counterpartyDeleted = false;
  }

  /// 编辑态：把明细字段回填到表单（金额 / 分类 / 账户 / 时间 / 备注 / 属性）。
  void _applyDetail(DetailDto d) {
    _kind = switch (d.detailType.toInt()) {
      1 => EntryKind.income,
      2 => EntryKind.transfer,
      3 => EntryKind.loan,
      _ => EntryKind.expense,
    };
    _detailOrigDetailType = d.detailType.toInt();
    _detailBudgetExclude = d.budgetExclude;
    _detailOrigBxState = d.bxState.clamp(0, 2).toInt();
    _detailOrigPrefCents = d.preferentialCents.toInt();
    // 单币种口径：旧外币行也只显示/回填主币金额（保存归一并清空原币快照）。
    _syncAmountDecimals();
    prefillCents(_amount, d.amountCents.toInt());
    _selectedAccount = d.accountId > 0 ? d.accountId.toInt() : null;
    _selectedTarget = d.targetAccountId > 0 ? d.targetAccountId.toInt() : null;
    _occurredMs = d.timeMs.toInt();
    _remark = d.remark;
    _photos = List<String>.of(parsePhotoPaths(d.imgJson));
    _address = d.address;
    _bxState = d.bxState.clamp(0, 2).toInt();
    _bxTouched = false;
    _includeInBudget = d.includeInBudget;
    _paid = d.paid;
    _dueDateMs = d.dueDateMs > 0 ? d.dueDateMs.toInt() : null;
    _parentAmountCents = d.amountCents.toInt();
    _refundCents = d.refundCents.toInt();
    // B09：历史转账的优惠仅在只读提示中展示，不进入可编辑状态。
    _preferentialCents = _kind == EntryKind.transfer
        ? 0
        : d.preferentialCents.toInt();
    _feeCents = d.feeCents.toInt();
    final cp = d.counterpartyMemberId.toInt();
    _selectedMemberId = cp > 0 ? cp : null;
    _counterpartyName = d.counterpartyMemberName;
    _counterpartyDeleted = d.counterpartyMemberDeleted;
  }

  /// 切换账本：重新加载账本维度字典并清空已选（新建态与同账本复制态顶栏「账本名 ▾」）。
  Future<void> _switchBook(BookDto book) async {
    final info = _info;
    if (_isEditing ||
        _isCrossBookEdit ||
        info == null ||
        info.bookId == book.id) {
      return;
    }
    try {
      final next = await widget.dataSource.switchToBook(book.id);
      syncCurrencySession(next);
      if (!mounted) return;
      _info = next;
      _books = await widget.dataSource.loadBooks();
      if (!mounted) return;
      // B-6：同账本复制后切到新账本时清空旧所属上下文，避免保存/币种/只读态仍指向原账本。
      _editBookId = null;
      _editBook = null;
      _scopeCurrency = displayCurrencyForAppInfo(next);
      _scopeLegacyAuditReadOnly = next.legacyAuditReadOnly;
      _syncAmountDecimals();
      _selectedGroup = null;
      _selectedCategory = null;
      _selectedAccount = null;
      _selectedTarget = null;
      _comboParts = null;
      _comboGroupId = 0;
      _memberTouched = false;
      await _loadDictionaries(next.bookId.toInt());
      await _reloadSelectors();
      if (mounted) {
        _initialSnapshot = _formSnapshot();
        setState(() {});
      }
    } catch (e) {
      if (!mounted) return;
      final s = stringsOf(context);
      _fail(userError(e, s, fallback: s.loadFailed));
    }
  }

  /// 按当前档位重载分类组 / 分类树 / 账户缓存（切档位与切账本共用）。
  ///
  /// 转账档不挂分类（口径同旧 UI build_draft）：清空分类与当前选择。
  /// [prefill] 携带编辑回填的组 / 分类 id（校验存在性后再选中）。
  /// [applyDefaults] 为 false 时（如应用缺失映射的模板，S-1）不自动补默认/首账户与转入账户。
  Future<void> _reloadSelectors({
    ({int groupId, int categoryId})? prefill,
    bool applyDefaults = true,
  }) async {
    final info = _info;
    if (info == null) return;
    final bookId = _effectiveBookId;
    final accounts = await widget.dataSource.loadAccounts(bookId);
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
    // 收/支档没有第二端；即使缓存里还留着转账目标也不带入。
    if (_kind == EntryKind.expense || _kind == EntryKind.income) {
      _selectedTarget = null;
    }
    // 新建态优先应用 external initialAccountId（仅限属于当前账本），其次按账本默认账户，最后第一个账户。
    if (_editId == null && applyDefaults) {
      if (_selectedAccount == null && accounts.isNotEmpty) {
        final initialAcc = widget.initialAccountId;
        if (initialAcc != null && accounts.any((a) => a.id == initialAcc)) {
          _selectedAccount = initialAcc;
        } else {
          final perBookKey = createDefaultAccountKeyForBook(bookId);
          String perBookRaw = '';
          try {
            perBookRaw = await widget.dataSource.loadConfig(perBookKey);
          } catch (_) {
            perBookRaw = '';
          }
          // S-2：仅当 per-book 键缺失/为空时才兼容旧全局值；显式 '0' 表示自动首户，不回退。
          final perBookTrimmed = perBookRaw.trim();
          int? preferred;
          if (perBookTrimmed.isNotEmpty) {
            preferred = int.tryParse(perBookTrimmed);
          } else {
            try {
              final legacy = int.tryParse(
                await widget.dataSource.loadConfig(kCreateDefaultAccountKey),
              );
              if (legacy != null &&
                  legacy > 0 &&
                  accounts.any((a) => a.id == legacy)) {
                preferred = legacy;
              }
            } catch (_) {
              preferred = null;
            }
          }
          if (!mounted) return;
          _selectedAccount =
              preferred != null && accounts.any((a) => a.id == preferred)
              ? preferred
              : accounts.first.id;
        }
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
    final groups = await widget.dataSource.loadGroups(bookId, detailType);
    final tree = await widget.dataSource.loadCategoryTree(bookId, detailType);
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
    final cats = await widget.dataSource.loadCategoriesByGroup(gid);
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
  ///
  /// 借贷带对方切到非借贷前先确认：取消保持原档；确认后显式清除对方，
  /// 保存时按 `Some(0)` 提交（ADR-0081）。
  Future<void> _switchKind(EntryKind kind) async {
    if (kind == _kind) return;
    final leavingLoanWithCounterparty =
        _kind == EntryKind.loan &&
        kind != EntryKind.loan &&
        _selectedMemberId != null;
    if (leavingLoanWithCounterparty) {
      final s = stringsOf(context);
      final confirmed = await _withSheet(
        () => showDialog<bool>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            content: Text(s.counterpartyPresent),
            actions: <Widget>[
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(false),
                child: Text(s.cancel),
              ),
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(true),
                child: Text(s.confirm),
              ),
            ],
          ),
        ),
      );
      if (confirmed != true || !mounted) return;
    }
    // 原版四档各自持有页面状态：切走时记住当前档的分类，切回时还原。
    _kindPicked[_kind] = (_selectedGroup, _selectedCategory);
    final restored = _kindPicked[kind];
    final clearingBx = _kind == EntryKind.expense && kind != EntryKind.expense;
    final hadBx = clearingBx && _bxState != 0;
    setState(() {
      _kind = kind;
      // 编辑已有组合时保留分片，禁止通过切档把组合误转为单笔（A09）。
      if (!(_isEditing && _comboGroupId > 0)) {
        _comboParts = null;
        _comboGroupId = 0;
      }
      _showMoreFields = false;
      // B09：切到转账档清空优惠残留（保留手续费）。
      if (kind == EntryKind.transfer) {
        _preferentialCents = 0;
      }
      // 报销收口：从支出切到非支出（收入/转账/借贷）时清空报销状态与修改标记。
      if (clearingBx) {
        _bxState = 0;
        _bxTouched = false;
      }
      // 对方账户只属于转账/借贷档：切到收/支必须清掉，否则会把上一次
      // 选中的转账目标一起提交成第二个付款账户。
      if (kind == EntryKind.expense || kind == EntryKind.income) {
        _selectedTarget = null;
      }
      if (leavingLoanWithCounterparty) {
        _selectedMemberId = null;
        _counterpartyName = '';
        _counterpartyDeleted = false;
        _memberTouched = true;
        _memberError = null;
      } else if (!_memberTouched) {
        // 借贷档不预选对方（原版「未选择」）。
        _selectedMemberId = null;
      }
    });
    if (hadBx && mounted) {
      _toast(stringsOf(context).incomeBxHiddenHint);
    }
    final cat = restored?.$2 ?? 0;
    await _reloadSelectors(
      prefill: cat > 0 ? (groupId: restored?.$1 ?? 0, categoryId: cat) : null,
    );
    if (!mounted) return;
    setState(() {});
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

  /// 选择器内新建分类后重拉当前档分类树（同时更新记账页的常用分类快照）。
  Future<List<CategoryGroupTreeDto>> _loadTreeForPicker() async {
    final info = _info;
    if (info == null) return _tree;
    final tree = await widget.dataSource.loadCategoryTree(
      _effectiveBookId,
      _detailType,
    );
    if (mounted) setState(() => _tree = tree);
    return tree;
  }

  /// 分类选择器（左组右类）。
  Future<void> _pickCategory() async {
    if (_kind == EntryKind.transfer || _tree.isEmpty) return;
    final s = stringsOf(context);
    final info = _info;
    final bookId = _effectiveBookId;
    final choice = await _withSheet(
      () => CategoryPickerSheet.show(
        context: context,
        tree: _tree,
        styles: _catStyles,
        groupId: _selectedGroup ?? 0,
        categoryId: _selectedCategory ?? 0,
        title: _kindName(s),
        manageLabel: _isCrossBookEdit ? null : s.manageCategories,
        onManage: _isCrossBookEdit ? null : _manageCategoriesFromPicker,
        loadTree: _loadTreeForPicker,
        onCreateGroup: info == null
            ? null
            : (name) =>
                  widget.dataSource.insertGroup(bookId, _detailType, name),
        onCreateCategory: info == null
            ? null
            : (groupId, name) =>
                  widget.dataSource.insertCategory(bookId, groupId, name),
      ),
    );
    if (choice == null || !mounted) return;
    setState(() {
      _selectedGroup = choice.groupId;
      _selectedCategory = choice.category.id;
      _categoryError = null;
    });
    await _reloadCategories(prefillCategory: choice.category.id);
    if (mounted) setState(() {});
  }

  /// 点常用分类 chip：同时切换一级组并选中该二级分类（跨组常用项）。
  Future<void> _selectCommonCategory(CategoryDto c) async {
    if (c.id == _selectedCategory && c.groupId == _selectedGroup) return;
    setState(() {
      _selectedGroup = c.groupId;
      _selectedCategory = c.id;
      _categoryError = null;
    });
    await _reloadCategories(prefillCategory: c.id);
    if (mounted) setState(() {});
  }

  /// 账户选择器（组合模式由 [allowCombo] 开放；编辑单笔明细时双向禁转，A09）。
  Future<AccountPick?> _pickAccount(
    String title, {
    bool allowCombo = false,
    String? comboDisabledHint,
  }) async {
    final s = stringsOf(context);
    // A09：编辑单笔明细时禁止转为组合账户。
    final lockSingleToCombo = _isEditing && _comboGroupId == 0 && allowCombo;
    final effectiveAllowCombo = allowCombo && !lockSingleToCombo;
    final effectiveHint = lockSingleToCombo
        ? s.createComboLockedForSingle
        : comboDisabledHint;
    final picked = await _withSheet(
      () => AccountPickerSheet.show(
        context: context,
        accounts: _accounts,
        selectedId: _selectedAccount ?? 0,
        title: title,
        allowCombo: effectiveAllowCombo,
        comboDisabledHint: effectiveHint,
      ),
    );
    if (!mounted || picked == null) return null;
    if (picked.combo) {
      await _editCombo();
      return null;
    }
    return picked;
  }

  /// 组合账户分片金额编辑（F1-03 / A09 / B05）：合计必须等于当前输入金额。
  Future<void> _editCombo() async {
    final s = stringsOf(context);
    final total = _amount.cents;
    if (total <= 0) {
      setState(() => _amountError = s.msgEnterAmount);
      return;
    }
    final editingExistingCombo = _isEditing && _comboGroupId > 0;
    final parts = await _withSheet(
      () => ComboAccountSheet.show(
        context: context,
        accounts: _accounts,
        totalCents: total,
        initial: _comboParts ?? const <ComboPartInput>[],
        currency: _selectedCurrency,
        lockedHint: editingExistingCombo ? s.createSingleLockedForCombo : null,
        onRevertToSingle: editingExistingCombo
            ? null
            : () {
                if (!mounted) return;
                setState(() {
                  _comboParts = null;
                  _comboGroupId = 0;
                  _accountError = null;
                });
              },
      ),
    );
    if (!mounted || parts == null || parts.length < 2) return;
    setState(() {
      _comboParts = parts;
      _comboGroupId = _editId == null ? 0 : _comboGroupId;
      _selectedAccount = parts.first.accountId.toInt();
      _accountError = null;
    });
  }

  /// 借贷「对方」成员选择器（只读现有成员列表；支出/收入分摊入口已停用）。
  Future<void> _pickMember() async {
    // 仅当账本有 live 成员时才有可选项；空列表由选择器显示空态。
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
      _counterpartyName = m.name;
      _counterpartyDeleted = false;
      _memberTouched = true;
      _memberError = null;
    });
  }

  // ---- 模板（F1-06）：应用 / 管理 / 从当前明细提取 ----

  /// 打开模板面板；点选后回填表单（不保存、不改任何账）。
  Future<void> _openTemplates() async {
    final info = _info;
    if (info == null) return;
    final bookId = _effectiveBookId;
    try {
      final list = await widget.dataSource.loadTemplates(bookId);
      if (!mounted) return;
      final picked = await _withSheet(
        () => TemplatePickerSheet.show(
          context: context,
          templates: list,
          mainCurrency: _selectedCurrency,
          onDelete: (id) => widget.dataSource.deleteTemplate(id),
          onRename: (t, name) =>
              widget.dataSource.saveTemplate(_templateInput(t, name: name)),
          reload: () => widget.dataSource.loadTemplates(bookId),
          onCreateFromDetail: _editId == null
              ? null
              : (name) =>
                    widget.dataSource.saveTemplateFromDetail(_editId!, name),
        ),
      );
      if (picked == null || !mounted) return;
      await _applyTemplate(picked);
    } catch (e) {
      if (mounted) {
        final s = stringsOf(context);
        _toast(userError(e, s, fallback: s.templateLoadFailed));
      }
    }
  }

  /// DTO → 保存输入（改名时只替换 name；金额统一按账本主币 identity 保存）。
  TemplateSaveInput _templateInput(TemplateDto t, {String? name}) =>
      TemplateSaveInput(
        editId: t.id,
        bookId: t.bookId,
        name: name ?? t.name,
        detailType: t.detailType,
        amountCents: t.amountCents,
        currencyAmountCents: 0,
        currencyId: 0,
        localDate: _fullDate(_occurredMs),
        groupId: t.groupId,
        categoryId: t.categoryId,
        accountId: t.accountId,
        targetAccountId: t.targetAccountId,
        remark: t.remark,
      );

  /// 应用模板：只回填表单，明细数与余额不变（保存前取消即无副作用）。
  ///
  /// A06：跨账本模板映射项（账户/转入账户/分类）缺失或重名置 0 时给出明确提示，
  /// 不自动建项、不修改模板 JSON。
  Future<void> _applyTemplate(TemplateDto t) async {
    final info = _info;
    if (info == null) return;
    // B-1：编辑已有组合时应用模板会清掉组合状态并进入后端拒绝保存的死路，这里显式拦截。
    if (_isEditing && _comboGroupId > 0) {
      _toast(stringsOf(context).createSingleLockedForCombo);
      return;
    }
    final mainCurrency = _selectedCurrency;
    final legacy = isLegacyForeignTemplate(t, mainCurrency);
    final crossBookTemplate =
        t.bookId.toInt() > 0 && t.bookId.toInt() != _effectiveBookId;
    final kind = switch (t.detailType.toInt()) {
      1 => EntryKind.income,
      2 => EntryKind.transfer,
      3 => EntryKind.loan,
      _ => EntryKind.expense,
    };
    final groupId = t.groupId.toInt();
    final categoryId = t.categoryId.toInt();
    final accountId = t.accountId.toInt();
    final targetAccountId = t.targetAccountId.toInt();
    final amountZeroed =
        legacy || (crossBookTemplate && t.amountCents.toInt() == 0);
    setState(() {
      _kind = kind;
      _comboParts = null;
      _comboGroupId = 0;
      _kindPicked[kind] = (
        groupId > 0 ? groupId : null,
        categoryId > 0 ? categoryId : null,
      );
      _selectedGroup = groupId > 0 ? groupId : null;
      _selectedCategory = categoryId > 0 ? categoryId : null;
      _selectedAccount = accountId > 0 ? accountId : null;
      _selectedTarget = targetAccountId > 0 ? targetAccountId : null;
      _remark = t.remark;
      _syncAmountDecimals();
      if (amountZeroed) {
        // 旧外币或跨账本无法沿用金额的模板：不沿用数值，置 0 并提示重新填写。
        _amount.clear();
      } else {
        prefillCents(_amount, t.amountCents.toInt());
      }
      // 模板不携带成员归属与已发生状态，全部按新建默认处理；旧模板里的
      // 标签/商家旧键已退场，不写回新账。
      _memberTouched = false;
      _selectedMemberId = null;
      _counterpartyName = '';
      _counterpartyDeleted = false;
      _bxTouched = false;
      _bxState = 0;
      _paid = true;
      _includeInBudget = true;
      _dueDateMs = null;
      _preferentialCents = 0;
      _feeCents = 0;
      _showMoreFields = false;
      _amountError = null;
      _categoryError = null;
      _accountError = null;
      _memberError = null;
      _targetError = null;
      _saveError = null;
    });
    await _reloadSelectors(
      prefill: (groupId: groupId, categoryId: categoryId),
      applyDefaults: false,
    );
    if (!mounted) return;
    final s = stringsOf(context);
    // A06：检查跨账本复制后被置 0 或当前账本不存在的映射项。
    final missingItems = <String>[];
    final accountMissing =
        (accountId == 0) ||
        (accountId > 0 && !_accounts.any((a) => a.id == accountId));
    if (accountMissing) {
      missingItems.add(
        kind == EntryKind.transfer ? s.fromAccount : s.accountLabel,
      );
    }
    if (kind == EntryKind.transfer) {
      final targetMissing =
          (targetAccountId == 0) ||
          (targetAccountId > 0 &&
              !_accounts.any((a) => a.id == targetAccountId));
      if (targetMissing) {
        missingItems.add(s.toAccount);
      }
    } else {
      final categoryMissing =
          (categoryId == 0) ||
          (categoryId > 0 &&
              !_tree.any((g) => g.categories.any((c) => c.id == categoryId)));
      if (categoryMissing) {
        missingItems.add(s.categoryLabel);
      }
    }
    if (missingItems.isNotEmpty) {
      _toast(s.templateMappingZeroedHint(missingItems.join('、')));
    } else if (legacy) {
      _toast(s.legacyForeignTemplateApplied);
    } else if (amountZeroed) {
      _toast(s.templateMappingAmountZeroedHint);
    }
  }

  // ---- 退款（F1-02）：编辑态对支出/收入做多次部分退款 ----

  /// 打开退款管理；写操作经数据源，关闭后重载累计并刷新页面。
  Future<void> _openRefunds() async {
    final editId = _editId;
    if (editId == null || editId <= 0) return;
    try {
      final refunds = await widget.dataSource.loadDetailRefunds(editId);
      if (!mounted) return;
      await _withSheet(
        () => RefundManageSheet.show(
          context: context,
          parentId: editId,
          parentAmountCents: _parentAmountCents,
          parentAccountId: _selectedAccount ?? 0,
          defaultTimeMs: _occurredMs,
          accounts: _accounts,
          initial: refunds,
          currency: _selectedCurrency,
          reload: () => widget.dataSource.loadDetailRefunds(editId),
          onSave: (input) => widget.dataSource.saveDetailRefund(input),
          onDelete: (id) => widget.dataSource.deleteDetailRefund(id),
        ),
      );
      if (!mounted) return;
      final latest = await widget.dataSource.loadDetailRefunds(editId);
      if (!mounted) return;
      setState(() {
        _refundCents = latest.fold<int>(0, (sum, r) => sum + r.amountCents);
      });
    } catch (e) {
      if (mounted) _toast(userError(e, stringsOf(context)));
    }
  }

  /// 顶栏账本选择器（新建态与同账本复制态可用；编辑态与跨账本上下文禁用）。
  Future<void> _pickBook() async {
    if (_editId != null || _isCrossBookEdit) return;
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

  /// 计算器弹层：预填当前金额，使用所属账本币种，结果（> 0，整数分）回填金额。
  Future<void> _openCalculator() async {
    final cents = await _withSheet(
      () => CalculatorSheet.show(
        context: context,
        initialCents: _amount.cents,
        currency: _selectedCurrency,
      ),
    );
    if (cents == null || cents <= 0 || !mounted) return;
    prefillCents(_amount, cents);
    setState(() => _amountError = null);
  }

  /// 时间行：先弹日期/时间二选一菜单，再用页面 context 打开对应选择器。
  ///
  /// 选择器必须用页面自身 context，避免菜单路由 context 关闭后归属错位。
  Future<void> _pickOccurred(BuildContext anchorContext) async {
    final choice = await _showDateTimeMenu(anchorContext);
    if (choice == null || !mounted) return;
    if (choice == 'date') {
      await _pickDate();
    } else if (choice == 'time') {
      await _pickTime();
    }
  }

  Future<String?> _showDateTimeMenu(BuildContext anchorContext) async {
    final s = stringsOf(context);
    final box = anchorContext.findRenderObject();
    final overlay = Overlay.maybeOf(context)?.context.findRenderObject();
    if (box is! RenderBox || !box.hasSize || overlay is! RenderBox) return null;
    final topLeft = box.localToGlobal(Offset.zero, ancestor: overlay);
    final bottomLeft = box.localToGlobal(
      box.size.bottomLeft(Offset.zero),
      ancestor: overlay,
    );
    return showMenu<String>(
      context: context,
      position: RelativeRect.fromRect(
        Rect.fromLTWH(topLeft.dx, bottomLeft.dy, box.size.width, 0),
        Offset.zero & overlay.size,
      ),
      items: <PopupMenuEntry<String>>[
        PopupMenuItem<String>(
          key: const ValueKey<String>('create.timeMenu.date'),
          value: 'date',
          child: Text(s.dateLabel),
        ),
        PopupMenuItem<String>(
          key: const ValueKey<String>('create.timeMenu.time'),
          value: 'time',
          child: Text(s.timeLabel),
        ),
      ],
    );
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

  /// 还款日（借贷；`dueDateMs` 已全链路保存，0/null 表示未设置）。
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

  /// 优惠金额（ADR-0045：只记录/展示）。
  Future<void> _pickPreferential() async {
    final s = stringsOf(context);
    final v = await _AmountDialog.show(
      context: context,
      title: s.discountLabel,
      initialCents: _preferentialCents,
      currency: _selectedCurrency,
    );
    if (v == null || !mounted) return;
    setState(() => _preferentialCents = v);
  }

  /// 手续费金额（ADR-0045：只记录/展示）。
  Future<void> _pickFee() async {
    final s = stringsOf(context);
    final v = await _AmountDialog.show(
      context: context,
      title: s.feeLabel,
      initialCents: _feeCents,
      currency: _selectedCurrency,
    );
    if (v == null || !mounted) return;
    setState(() => _feeCents = v);
  }

  // ==========================================================================
  // 保存
  // ==========================================================================

  /// 保存（新建 / 编辑）：校验 → saveDetailFull（含借贷对方/选项补丁）/ saveCombo。
  ///
  /// [again] 为 true 表示「再记」：成功后清空完整单据级白名单并弹「已保存」Toast（B08）。
  Future<void> _save({required bool again}) async {
    final s = stringsOf(context);
    final info = _info;
    if (info == null || _saving) return;
    if (_legacyReadOnly) {
      setState(() => _saveError = s.currencyNonRmbReadOnly);
      return;
    }
    final cents = _amount.cents;
    final account = _selectedAccount;
    final comboParts = _comboParts;
    final isCombo = comboParts != null && comboParts.length >= 2;
    final amountError = cents <= 0 ? s.msgEnterAmount : null;
    String? accountError = account == null
        ? (_kind == EntryKind.transfer
              ? s.msgSelectSourceAccount
              : s.msgSelectAccount)
        : null;
    if (isCombo && _kind == EntryKind.loan) {
      accountError ??= s.comboLoanNotAllowed;
    }
    if (isCombo && _kind != EntryKind.loan) {
      var comboSum = 0;
      var hasNonPositive = false;
      for (final p in comboParts) {
        final partCents = p.amountCents.toInt();
        if (partCents <= 0) hasNonPositive = true;
        comboSum += partCents;
      }
      if (hasNonPositive) {
        accountError ??= s.comboPartAmountMustPositive;
      } else if (comboSum != cents) {
        accountError ??= s.msgComboSumMismatch;
      }
    }
    final categoryError =
        _kind != EntryKind.transfer && _selectedCategory == null
        ? s.msgSelectCategory
        : null;
    String? targetError;
    if (_kind == EntryKind.transfer) {
      if (_selectedTarget == null) {
        targetError = s.msgSelectTargetAccount;
      } else if (_selectedTarget == account) {
        // 转账两账户相同 → 拒绝（§4）
        targetError = s.msgSameAccounts;
      } else if (isCombo &&
          comboParts.any((p) => p.accountId.toInt() == _selectedTarget)) {
        // 组合转出：任一出资账户等于转入账户 → 拒绝
        targetError = s.msgSameAccounts;
      }
    }
    final memberError =
        _kind == EntryKind.loan &&
            _members.isNotEmpty &&
            _selectedMemberId == null
        ? s.msgSelectCounterpartyMember
        : null;
    setState(() {
      _amountError = amountError;
      _categoryError = categoryError;
      _accountError = accountError;
      _targetError = targetError;
      _memberError = memberError;
      _saveError = null;
    });
    // 错误显示在对应字段下方；任一错误即不提交，且不清空任何输入。
    if (amountError != null ||
        accountError != null ||
        categoryError != null ||
        targetError != null ||
        memberError != null) {
      return;
    }
    if (account == null) return;
    setState(() => _saving = true);
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final remark = _remark.trim();
    final editId = _editId;
    final targetBookId = _effectiveBookId;
    try {
      // 报销收口：非支出档（收入/转账/借贷）绝不提交非 0 bxState；
      // 历史收入带 bx_state != 0 未修改时传 null 保留原值，用户主动清零时传 0。
      final int? bxPayload;
      if (_kind == EntryKind.expense) {
        bxPayload = (_bxTouched || (editId == null && _bxState != 0))
            ? _bxState
            : null;
      } else {
        bxPayload = (_bxTouched && _bxState == 0) ? 0 : null;
      }
      // A13：编辑态原样回传 budgetExclude，防止误清零存量。
      final bool? budgetExcludePayload = editId != null
          ? _detailBudgetExclude
          : null;
      if (isCombo) {
        // 组合账户：一支事务写 N 条普通明细（F1-03）；分摊不参与（ADR-0045 D3）。
        await widget.dataSource.saveCombo(
          ComboSaveInput(
            editGroupId: editId == null
                ? 0
                : (_comboGroupId > 0 ? _comboGroupId : editId),
            bookId: targetBookId,
            detailType: _detailType,
            totalCents: cents,
            comboName: remark,
            address: _address,
            imgJson: encodePhotoPaths(_photos),
            groupId: _selectedGroup ?? 0,
            categoryId: _selectedCategory ?? 0,
            targetAccountId: _selectedTarget ?? 0,
            occurredAtMs: _occurredMs,
            nowMs: nowMs,
            remark: remark,
            currencyId: 0,
            localDate: _fullDate(_occurredMs),
            bxState: bxPayload,
            notInclude: _kind == EntryKind.expense || _kind == EntryKind.income
                ? !_includeInBudget
                : null,
            budgetExclude: budgetExcludePayload,
            paid:
                _kind == EntryKind.expense ||
                    _kind == EntryKind.income ||
                    _kind == EntryKind.loan
                ? _paid
                : null,
            dueDateMs: _kind == EntryKind.loan ? (_dueDateMs ?? 0) : null,
            // B09：转账组合优惠恒为 0。
            preferentialCents:
                _kind == EntryKind.expense || _kind == EntryKind.income
                ? _preferentialCents
                : 0,
            feeCents:
                _kind == EntryKind.expense ||
                    _kind == EntryKind.income ||
                    _kind == EntryKind.transfer
                ? _feeCents
                : 0,
            feeIncluded: false,
            parts: <ComboPartInput>[
              for (final p in comboParts)
                ComboPartInput(
                  accountId: p.accountId,
                  amountCents: p.amountCents,
                  targetAccountId: 0,
                ),
            ],
          ),
        );
      } else {
        // RP-11：明细 + 成员 + 报销 + 余额在同一 Rust 事务内提交；
        // 任一步失败整体回滚，UI 不再连续发多个独立写请求。
        await widget.dataSource.saveDetail(
          DetailSaveInput(
            editId: editId ?? 0,
            bookId: targetBookId,
            detailType: _detailType,
            amountCents: cents,
            groupId: _selectedGroup ?? 0,
            categoryId: _selectedCategory ?? 0,
            accountId: account,
            // 只有转账/借贷有第二端；收/支即使残留选择也不提交。
            targetAccountId:
                (_kind == EntryKind.transfer || _kind == EntryKind.loan)
                ? (_selectedTarget ?? 0)
                : 0,
            occurredAtMs: _occurredMs,
            nowMs: nowMs,
            remark: remark,
            currencyId: 0,
            localDate: _fullDate(_occurredMs),
            counterpartyMemberId: _kind == EntryKind.loan
                ? ((_memberTouched || editId == null)
                      ? (_selectedMemberId ?? 0)
                      : null)
                : 0, // 非借贷显式清除（Some(0)），借贷带对方切类型由此同步清空
            bxState: bxPayload,
            // RP-31：选项按补丁语义写入；不适用类型传 null，避免误写。
            notInclude: _kind == EntryKind.expense || _kind == EntryKind.income
                ? !_includeInBudget
                : null,
            budgetExclude: budgetExcludePayload,
            paid:
                _kind == EntryKind.expense ||
                    _kind == EntryKind.income ||
                    _kind == EntryKind.loan
                ? _paid
                : null,
            dueDateMs: _kind == EntryKind.loan ? (_dueDateMs ?? 0) : null,
            // ADR-0045 / B09：转账新保存/编辑恒置 0（历史记录不动）。
            preferentialCents:
                _kind == EntryKind.expense || _kind == EntryKind.income
                ? _preferentialCents
                : (_kind == EntryKind.transfer ? 0 : null),
            feeCents:
                _kind == EntryKind.expense ||
                    _kind == EntryKind.income ||
                    _kind == EntryKind.transfer
                ? _feeCents
                : null,
            // 历史行的 fee_included 未在编辑面暴露：编辑不改，新建默认 false。
            feeIncluded: editId == null ? false : null,
            address: _address,
            imgJson: encodePhotoPaths(_photos),
          ),
        );
      }
      // 即时上传模式：每笔记账后节流上传轻量快照；失败静默。
      unawaited(BackupService.maybeCloudUpload(instant: true));
      // 照片同步：记账后 5 分钟去抖，合并连续记账。
      PhotoSyncService.instance.onBookkeepingSaved();
      if (!mounted) return;
      _savedAny = true;
      if (again && editId == null) {
        setState(() {
          if (_resetAmountAfterSave) _amount.clear();
          _remark = '';
          // B08：再记清空完整单据级白名单，防止照片/地址/优惠/报销等跨笔污染。
          _photos = <String>[];
          _address = '';
          _preferentialCents = 0;
          _feeCents = 0;
          _bxState = 0;
          _bxTouched = false;
          _includeInBudget = true;
          _dueDateMs = null;
          _paid = true;
          _selectedMemberId = null;
          _counterpartyName = '';
          _counterpartyDeleted = false;
          _memberTouched = false;
          _comboParts = null;
          _comboGroupId = 0;
          _showMoreFields = false;
          _saving = false;
          _saveError = null;
          _initialSnapshot = _formSnapshot();
        });
        // B08：仅「再记」保存成功弹「已保存」Toast。
        _toast(s.entrySavedToast);
      } else {
        Navigator.of(context).pop(true);
      }
    } catch (e) {
      if (!mounted) return;
      debugPrint('create save failed: $e');
      // 保存失败保留全部输入，错误提示留在本页。
      setState(() {
        _saving = false;
        _saveError = _saveErrorText(e, s);
      });
    }
  }

  /// 保存错误文案：稳定错误码统一由 [userError] 映射，未知异常回退保存失败。
  String _saveErrorText(Object e, RstarStrings s) =>
      userError(e, s, fallback: s.msgSaveFailed);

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

  /// B05 / UX-02a：处理系统返回或顶栏返回（脏检查确认丢弃；`_savedAny` 返回 `true` 刷新）。
  Future<void> _handlePopInvoked(bool didPop, Object? result) async {
    if (didPop || _handlingPop) return;
    _handlingPop = true;
    try {
      if (!_isDirty) {
        if (mounted) Navigator.of(context).pop(_savedAny ? true : null);
        return;
      }
      final s = stringsOf(context);
      final discard = await _withSheet(
        () => showDialog<bool>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            title: Text(s.createDiscardTitle),
            content: Text(s.createDiscardBody),
            actions: <Widget>[
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(false),
                child: Text(s.createKeepEditing),
              ),
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(true),
                child: Text(s.createDiscardAction),
              ),
            ],
          ),
        ),
      );
      if (discard == true && mounted) {
        Navigator.of(context).pop(_savedAny ? true : null);
      }
    } finally {
      _handlingPop = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final crossBook = _isCrossBookEdit;
    final scaffold = Scaffold(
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
                  if (crossBook) _crossBookBanner(s),
                  if (_legacyReadOnly) _legacyReadOnlyBanner(s),
                  Expanded(
                    child: ResponsiveBody(
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.all(Tokens.s16),
                        child: AppCard(
                          padding: EdgeInsets.zero,
                          child: _buildBody(s),
                        ),
                      ),
                    ),
                  ),
                  if (_saveError != null) _saveErrorBanner(s),
                  // 自绘键盘：弹层（含备注 IME）打开时让位（§3.5 / WP-12 教训）
                  if (!_sheetOpen)
                    KeyPad(
                      againLabel: s.keyAgain,
                      // 记账页右下主按钮文案用「确认」，不代表「保存」语义。
                      saveLabel: s.confirm,
                      enabled: !_saving,
                      allowDecimal: _amountDecimals == 2,
                      onDigit: _pushDigit,
                      onDot: _pushDot,
                      onBackspace: _pushBackspace,
                      onCalculator: _openCalculator,
                      onSaveAndAgain: _editId == null && _canSave
                          ? () => _save(again: true)
                          : null,
                      onSave: _canSave ? () => _save(again: false) : null,
                    ),
                ],
              ),
            ),
    );
    return PopScope(
      canPop: !_isDirty && !_savedAny,
      onPopInvokedWithResult: _handlePopInvoked,
      child: CurrencyScope(
        currency: _selectedCurrency,
        legacyAuditReadOnly: _legacyReadOnly,
        child: scaffold,
      ),
    );
  }

  /// 金额 > 0 且未在保存中才允许保存（金额 0/只读时置灰）。
  bool get _canSave => _amount.cents > 0 && !_saving && !_legacyReadOnly;

  void _pushDigit(int d) {
    if (!_amount.pushDigit(d)) return;
    setState(() => _amountError = null);
  }

  void _pushDot() {
    if (!_amount.pushDot()) return;
    setState(() => _amountError = null);
  }

  void _pushBackspace() {
    if (!_amount.pushBackspace()) return;
    setState(() => _amountError = null);
  }

  /// 复制当前明细为新建（原版 `copy()`）：清空完整单据级残留白名单，
  /// 时间默认改为当前（`copy_save_time=1` 时保留原时间）。
  Future<void> _duplicate() async {
    if (!_isEditing) return;
    var keepTime = false;
    try {
      keepTime = (await widget.dataSource.loadConfig(_copySaveTimeKey)) == '1';
    } catch (_) {}
    if (!mounted) return;
    final s = stringsOf(context);
    setState(() {
      _detached = true;
      if (!keepTime) _occurredMs = DateTime.now().millisecondsSinceEpoch;
      // B05：复制同样清空完整单据级残留白名单，避免把旧单照片/地址/优惠/报销等带入新单。
      _photos = <String>[];
      _address = '';
      _preferentialCents = 0;
      _feeCents = 0;
      _bxState = 0;
      _bxTouched = false;
      _includeInBudget = true;
      _dueDateMs = null;
      _paid = true;
      _selectedMemberId = null;
      _counterpartyName = '';
      _counterpartyDeleted = false;
      _memberTouched = false;
      _comboParts = null;
      _comboGroupId = 0;
      _showMoreFields = false;
      _parentAmountCents = 0;
      _refundCents = 0;
      _detailBudgetExclude = null;
      _detailOrigDetailType = null;
      _detailOrigBxState = 0;
      _detailOrigPrefCents = 0;
      // B-4：保留 _editBookId/_editBook 归属上下文时同步金额缓冲小数位。
      _syncAmountDecimals();
    });
    _toast(s.duplicateReady);
  }

  /// UX-07a：编辑态顶栏删除当前明细（有退款阻止；组合整组删除）。
  Future<void> _confirmDelete() async {
    final editId = _editId;
    if (editId == null || _saving) return;
    final s = stringsOf(context);
    if (_refundCents > 0) {
      _toast(s.deleteRefundedParentBlocked);
      return;
    }
    final isCombo = _comboGroupId > 0;
    final confirmed = await _withSheet(
      () => showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(s.confirmDelete),
          content: isCombo ? Text(s.comboDeleteHint) : null,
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
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _saving = true);
    try {
      final deleter = widget.deleteDetail;
      if (deleter != null) {
        await deleter(editId);
      } else if (isCombo) {
        await widget.dataSource.deleteCombo(_comboGroupId);
      } else {
        await softDeleteDetails(ids: Int64List.fromList(<int>[editId]));
      }
      if (!mounted) return;
      _savedAny = true;
      Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _saveError = userError(e, s, fallback: s.msgDeleteFailed);
      });
    }
  }

  /// 顶栏：← 账本名▾（编辑态为「编辑明细」）…… 删除/复制（编辑态）/ 模板。
  PreferredSizeWidget _buildAppBar(RstarStrings s) {
    final theme = Theme.of(context);
    final isEdit = _editId != null;
    final bookName = _effectiveBookName;
    return AppBar(
      leading: IconButton(
        icon: const Icon(Icons.arrow_back),
        tooltip: MaterialLocalizations.of(context).backButtonTooltip,
        onPressed: () => Navigator.of(context).maybePop(),
      ),
      titleSpacing: 0,
      title: isEdit
          ? Text(s.editTitle, style: theme.textTheme.titleLarge)
          : _isCrossBookEdit
          ? Text(
              bookName,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.titleLarge,
            )
          : InkWell(
              onTap: _pickBook,
              child: ConstrainedBox(
                constraints: const BoxConstraints(
                  minHeight: Tokens.touchTarget,
                ),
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
            ),
      actions: <Widget>[
        if (isEdit)
          IconButton(
            key: const ValueKey<String>('create.editDelete'),
            icon: const Icon(Icons.delete_outline),
            tooltip: s.editEntryDeleteTooltip,
            onPressed: _legacyReadOnly || _saving ? null : _confirmDelete,
          ),
        // 原版顶栏右侧还有「设置」齿轮；v5.2 §3.1 明确移除，设置入口只在抽屉。
        if (isEdit)
          TextButton(onPressed: _duplicate, child: Text(s.duplicateEntry)),
        // F1-06：模板可用（应用/管理/编辑态存为模板），不再是占位入口。
        TextButton(onPressed: _openTemplates, child: Text(s.templates)),
      ],
    );
  }

  /// 卡片主体：金额区 / 分类行 / 常用网格 / 连续表单行 / 时间行 / 可选金额行 / 布尔胶囊行。
  ///
  /// 优惠只在支出/收入档显示；转账档隐藏优惠行但保留手续费行（B09）；
  /// 借贷档没有优惠/手续费，也不提供「更多」入口。
  Widget _buildBody(RstarStrings s) {
    final scheme = Theme.of(context).colorScheme;
    final showCategory = _kind != EntryKind.transfer;
    final showCommon = _kind == EntryKind.expense || _kind == EntryKind.income;
    final isLoan = _kind == EntryKind.loan;
    final isTransfer = _kind == EntryKind.transfer;
    final showExtraAmounts =
        _kind == EntryKind.expense || _kind == EntryKind.income || isTransfer;
    final showLegacyTransferPref =
        isTransfer &&
        _isEditing &&
        _detailOrigDetailType == 2 &&
        _detailOrigPrefCents > 0;
    final showPrefRow =
        (_kind == EntryKind.expense || _kind == EntryKind.income) &&
        (_preferentialCents > 0 || _showMoreFields);
    final showFeeRow = showExtraAmounts && (_feeCents > 0 || _showMoreFields);
    final showMoreRow =
        showExtraAmounts &&
        !_showMoreFields &&
        (isTransfer
            ? _feeCents <= 0
            : (_preferentialCents <= 0 || _feeCents <= 0));
    final showLegacyIncomeBxHint =
        _kind == EntryKind.income &&
        _isEditing &&
        _detailOrigDetailType == 1 &&
        _detailOrigBxState != 0 &&
        _bxState != 0;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        _amountBlock(),
        if (showCategory) ...<Widget>[
          _divider(),
          // 缺分类账本（首装/第二账本/导入无分类）：分类选择器无处可选，
          // 直接给一个到分类管理的可达入口，而不是让用户卡在「请选择分类」。
          if (_tree.isEmpty)
            _emptyCategoryEntry(s)
          else ...<Widget>[
            _fieldSection(_categoryRow(s), _categoryError, scheme.error),
            if (showCommon) _commonCategoryGrid(s),
          ],
        ],
        _divider(),
        if (isLoan) ...<Widget>[
          _fieldSection(_memberRow(s), _memberError, scheme.error),
          _divider(),
          _fieldSection(_accountRow(s), _accountError, scheme.error),
          _divider(),
          _remarkRow(s),
          _mediaSection(s),
          _divider(),
          _dueDateRow(s),
        ] else ...<Widget>[
          _fieldSection(
            _accountRow(s),
            // UI-03 / UX-04a：转账档错误槽合并显示转出或转入账户错误，避免静默吞错。
            isTransfer ? (_accountError ?? _targetError) : _accountError,
            scheme.error,
          ),
          _divider(),
          _remarkRow(s),
          _mediaSection(s),
          if (_editId != null &&
              (_kind == EntryKind.expense || _kind == EntryKind.income)) ...[
            _divider(),
            _refundRow(s),
          ],
        ],
        _divider(),
        _timeRow(s),
        if (showLegacyTransferPref) ...<Widget>[
          _divider(),
          _inlineInfoRow(
            key: const ValueKey<String>('create.transferLegacyPrefHint'),
            text: s.transferPreferentialLegacyReadonly,
          ),
        ] else if (isTransfer && _showMoreFields) ...<Widget>[
          _divider(),
          _inlineInfoRow(
            key: const ValueKey<String>('create.transferPrefHiddenHint'),
            text: s.transferPreferentialHiddenHint,
          ),
        ],
        if (showPrefRow) ...<Widget>[
          _divider(),
          _amountFieldRow(
            text: _preferentialCents > 0
                ? '${s.discountLabel} ${moneyTextOf(_preferentialCents, currency: _selectedCurrency)}'
                : s.discountLabel,
            onTap: () => _withSheet(_pickPreferential),
          ),
        ],
        if (showFeeRow) ...<Widget>[
          _divider(),
          _amountFieldRow(
            text: _feeCents > 0
                ? '${s.feeLabel} ${moneyTextOf(_feeCents, currency: _selectedCurrency)}'
                : s.feeLabel,
            onTap: () => _withSheet(_pickFee),
          ),
        ],
        if (showMoreRow) ...<Widget>[_divider(), _moreRow(s)],
        if (showLegacyIncomeBxHint) ...<Widget>[
          _divider(),
          Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: Tokens.s16,
              vertical: Tokens.s8,
            ),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    s.incomeBxLegacyHint,
                    key: const ValueKey<String>('create.incomeBxLegacyHint'),
                    style: TextStyle(
                      fontSize: Tokens.fontCaption,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
                TextButton(
                  key: const ValueKey<String>('create.incomeBxClear'),
                  onPressed: () => setState(() {
                    _bxState = 0;
                    _bxTouched = true;
                  }),
                  child: Text(s.clear),
                ),
              ],
            ),
          ),
        ],
        if (!isTransfer) ...<Widget>[
          _divider(),
          const SizedBox(height: Tokens.s12),
          _attrChipRow2(s),
        ],
        const SizedBox(height: Tokens.s16),
      ],
    );
  }

  /// 行内弱提示文本（用于历史转账优惠只读说明等）。
  Widget _inlineInfoRow({Key? key, required String text}) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      key: key,
      padding: const EdgeInsets.symmetric(
        horizontal: Tokens.s16,
        vertical: Tokens.s8,
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: Tokens.fontCaption,
          color: scheme.onSurfaceVariant,
        ),
      ),
    );
  }

  /// 行分隔线（卡片内连续表单行共用）。
  Widget _divider() => const Divider(
    height: Tokens.dividerThickness,
    thickness: Tokens.dividerThickness,
  );

  /// 字段 + 紧邻字段的错误提示（错误不离开字段所在区域）。
  Widget _fieldSection(Widget child, String? error, Color errorColor) {
    if (error == null) return child;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        child,
        Padding(
          padding: const EdgeInsets.fromLTRB(
            Tokens.s16,
            Tokens.s4,
            Tokens.s16,
            Tokens.s8,
          ),
          child: Text(
            error,
            style: TextStyle(fontSize: Tokens.fontCaption, color: errorColor),
          ),
        ),
      ],
    );
  }

  /// 金额区：金额左对齐纯数字（单币种记账无币种选择/单位），支出红 / 收入绿 / 转账借贷主文字色。
  Widget _amountBlock() {
    final scheme = Theme.of(context).colorScheme;
    final color = switch (_kind) {
      EntryKind.expense => Tokens.expenseOf(context),
      EntryKind.income => Tokens.incomeOf(context),
      EntryKind.transfer || EntryKind.loan => scheme.onSurface,
    };
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        Tokens.s16,
        Tokens.s16,
        Tokens.s16,
        Tokens.s8,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: _amountText(color),
                ),
              ),
            ],
          ),
          if (_amountError != null)
            Padding(
              padding: const EdgeInsets.only(top: Tokens.s4),
              child: Text(
                _amountError!,
                style: TextStyle(
                  fontSize: Tokens.fontCaption,
                  color: scheme.error,
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// A08：跨账本上下文（含复制）提示条，显式标识明细所属账本且不切全局账本。
  Widget _crossBookBanner(RstarStrings s) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      key: const ValueKey<String>('create.crossBookBadge'),
      width: double.infinity,
      color: scheme.secondaryContainer,
      padding: const EdgeInsets.symmetric(
        horizontal: Tokens.s16,
        vertical: Tokens.s8,
      ),
      child: Text(
        s.createCrossBookBadge(_effectiveBookName),
        style: TextStyle(
          fontSize: Tokens.fontCaption,
          color: scheme.onSecondaryContainer,
        ),
      ),
    );
  }

  /// 旧非 RMB 待审计只读提示条（跨账本上下文含复制补专属提示）。
  Widget _legacyReadOnlyBanner(RstarStrings s) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      key: const ValueKey<String>('create.legacyAuditReadOnly'),
      width: double.infinity,
      color: scheme.errorContainer,
      padding: const EdgeInsets.symmetric(
        horizontal: Tokens.s16,
        vertical: Tokens.s8,
      ),
      child: Text(
        _isCrossBookEdit
            ? s.createCrossBookReadonlyHint
            : s.currencyNonRmbReadOnly,
        style: TextStyle(
          fontSize: Tokens.fontCaption,
          color: scheme.onErrorContainer,
        ),
      ),
    );
  }

  /// 保存失败提示（固定在键盘上方，所有输入仍保留在本页）。
  Widget _saveErrorBanner(RstarStrings s) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      width: double.infinity,
      color: scheme.errorContainer,
      padding: const EdgeInsets.symmetric(
        horizontal: Tokens.s16,
        vertical: Tokens.s8,
      ),
      child: Text(
        _saveError ?? s.msgSaveFailed,
        style: TextStyle(
          fontSize: Tokens.fontCaption,
          color: scheme.onErrorContainer,
        ),
      ),
    );
  }

  /// 分类行：40dp 圆标 + 分类名 + ›（金额已移至上方独立金额区）。
  Widget _categoryRow(RstarStrings s) {
    final scheme = Theme.of(context).colorScheme;
    final selected = _selectedCategory;
    CategoryDto? cat;
    for (final c in _cats) {
      if (c.id == selected) {
        cat = c;
        break;
      }
    }
    final name = cat?.name ?? s.uncategorized;
    final style = _catStyles[selected ?? 0];
    final icon = categoryIconOf(style, cat?.name ?? s.uncategorized);
    final color = style?.color ?? Tokens.categoryColor(selected ?? 0);
    return InkWell(
      onTap: _pickCategory,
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
              Icon(
                Icons.chevron_right,
                size: Tokens.iconMd,
                color: scheme.onSurfaceVariant,
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 金额大字（40sp；颜色由金额区按档位传入；等宽数字）。
  Widget _amountText(Color color) {
    return Text(
      // 空缓冲显示 0.00（原版大字初值），输入中按原始键入回显
      _amount.isEmpty ? _amount.emptyDisplay : _amount.display,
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

  /// 缺分类空态：提示 + 直达分类管理（返回后重载选择器）。
  ///
  /// 只负责「可达」，不在这里内联建分类——组的图标/颜色/排序规则都在
  /// `/categories` 页统一维护，避免两套入口写出不同默认值。
  Widget _emptyCategoryEntry(RstarStrings s) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(Tokens.s16, Tokens.s16, Tokens.s16, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            s.noCategoriesYet,
            style: TextStyle(
              fontSize: Tokens.fontBody,
              color: scheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: Tokens.s8),
          Wrap(
            spacing: Tokens.s8,
            runSpacing: Tokens.s8,
            children: <Widget>[
              TextButton.icon(
                key: const ValueKey<String>('create.createCategory'),
                // B-5：跨账本编辑时禁用跳往全局账本 /categories 的入口，避免写错账本。
                onPressed: _isCrossBookEdit ? null : _openCategories,
                icon: const Icon(Icons.add_circle_outline, size: Tokens.iconMd),
                label: Text(s.goCreateCategories),
              ),
              TextButton.icon(
                key: const ValueKey<String>('create.copyCategory'),
                onPressed: _copyFromOtherBook,
                icon: const Icon(Icons.copy_all_outlined, size: Tokens.iconMd),
                label: Text(s.copyCategories),
              ),
            ],
          ),
          if (_isCrossBookEdit)
            Padding(
              padding: const EdgeInsets.only(top: Tokens.s4),
              child: Text(
                s.createCrossBookBadge(_effectiveBookName),
                key: const ValueKey<String>('create.crossBookCategoryHint'),
                style: TextStyle(
                  fontSize: Tokens.fontCaption,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// 打开分类管理页（测试可注入 [CreatePage.openCategories] 替代路由）。
  Future<void> _pushCategories() async {
    if (_isCrossBookEdit) return;
    final open = widget.openCategories;
    if (open != null) {
      await open();
      return;
    }
    // 带上当前记账类型：从支出进来就落在支出 tab，不用再点一下（D2）。
    await Navigator.of(context)
        .pushNamed('/categories', arguments: _detailType);
  }

  /// 打开分类管理；返回后重载分类树（新建的分类立即可选）。
  Future<void> _openCategories() async {
    await _pushCategories();
    if (!mounted) return;
    await _reloadSelectors();
  }

  /// 选择器里点「管理分类」：编辑页返回后重载分类树并重新打开选择器。
  ///
  /// 选择器内部的 `_groups` 是构造时的快照，必须重载后重开才能看到新分类。
  Future<void> _manageCategoriesFromPicker() async {
    await _pushCategories();
    if (!mounted) return;
    await _reloadSelectors();
    if (!mounted) return;
    await _pickCategory();
  }

  /// 默认复制通道：读来源账本分类树，写入当前操作账本（支出/收入/转账/借贷四档）。
  Future<CategoryCopyResult> _bridgeCategoryCopier(int fromBookId) {
    final toBookId = _effectiveBookId;
    return copyCategories(
      fromBookId: fromBookId,
      toBookId: toBookId,
      detailTypes: kCategoryCopyDetailTypes,
      loadTree: (bookId, type) =>
          listCategoryTree(bookId: bookId, storageType: type),
      addGroup: (bookId, type, name) async => (await insertGroup(
        bookId: bookId,
        detailType: type,
        name: name,
      )).toInt(),
      addCategory: (bookId, groupId, name) async => (await insertCategory(
        bookId: bookId,
        groupId: groupId,
        name: name,
      )).toInt(),
    );
  }

  /// 从其他账本复制分类（按名称去重），完成后重载选择器。
  Future<void> _copyFromOtherBook() async {
    final s = stringsOf(context);
    final info = _info;
    if (info == null) return;
    final currentBookId = _effectiveBookId;
    List<BookDto> books;
    try {
      books = await widget.dataSource.loadBooks();
    } catch (_) {
      books = const <BookDto>[];
    }
    if (!mounted) return;
    final others = <BookDto>[
      for (final book in books)
        if (book.id != currentBookId) book,
    ];
    if (others.isEmpty) {
      _toast(s.noOtherBooks);
      return;
    }
    final fromBookId = await _withSheet(
      () => showDialog<int>(
        context: context,
        builder: (dialogContext) => SimpleDialog(
          title: Text(s.pickSourceBook),
          children: <Widget>[
            for (final book in others)
              SimpleDialogOption(
                onPressed: () => Navigator.of(dialogContext).pop(book.id),
                child: Text(book.name),
              ),
          ],
        ),
      ),
    );
    if (fromBookId == null || !mounted) return;
    final copier = widget.categoryCopier ?? _bridgeCategoryCopier;
    try {
      final result = await copier(fromBookId);
      if (!mounted) return;
      await _reloadSelectors();
      if (!mounted) return;
      final done = s.copyCategoriesDone(result.groups, result.categories);
      _toast(
        result.skipped > 0
            ? '$done，${s.copyCategoriesSkipped(result.skipped)}'
            : done,
      );
    } catch (e) {
      // 只记错误摘要排查，不打印来源/目标分类树（分类名可能是用户敏感数据）。
      debugPrint(diagErrorSummary(e));
      if (!mounted) return;
      _toast(s.copyCategoriesFailed(_effectiveBookName));
    }
  }

  /// 常用分类：数量由设置页配置（4..12，稳定四列；标题右侧「全部分类」始终可见）。
  ///
  /// 顺序来自分类树的稳定顺序（`common_sort, sort, id`），跨组取前 N 个。
  Widget _commonCategoryGrid(RstarStrings s) {
    final cats = _commonCategories;
    const perRow = 4;
    final rows = (cats.length / perRow).ceil();
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(Tokens.s12, 0, Tokens.s12, Tokens.s12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: <Widget>[
              Expanded(
                child: Text(
                  s.commonCategories,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: Tokens.fontLabel,
                    fontWeight: FontWeight.w500,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
              // 窄屏大字号下按钮文案会撑出标题行；与左侧标题共享弹性宽度并
              // 缩放，避免越界裁切。
              Flexible(
                child: TextButton(
                  key: const ValueKey<String>('create.allCategories'),
                  onPressed: _pickCategory,
                  style: TextButton.styleFrom(
                    minimumSize: const Size(
                      Tokens.touchTarget,
                      Tokens.touchTarget,
                    ),
                    padding: const EdgeInsets.symmetric(horizontal: Tokens.s8),
                    textStyle: const TextStyle(fontSize: Tokens.fontLabel),
                  ),
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(s.allCategories),
                  ),
                ),
              ),
            ],
          ),
          for (var row = 0; row < rows; row++) ...<Widget>[
            if (row > 0) const SizedBox(height: Tokens.s8),
            Row(
              children: <Widget>[
                for (var col = 0; col < perRow; col++) ...<Widget>[
                  if (col > 0) const SizedBox(width: Tokens.s8),
                  Expanded(
                    child: row * perRow + col < cats.length
                        ? _gridChip(cats[row * perRow + col])
                        : ConstrainedBox(
                            constraints: const BoxConstraints(
                              minHeight: Tokens.chipHeight,
                            ),
                            child: const SizedBox.shrink(),
                          ),
                  ),
                ],
              ],
            ),
          ],
        ],
      ),
    );
  }

  /// 常用分类的前 N 个（分类树顺序稳定；不改变当前组选择器数据）。
  List<CategoryDto> get _commonCategories {
    final list = <CategoryDto>[];
    for (final g in _tree) {
      for (final c in g.categories) {
        list.add(c);
        if (list.length >= _commonCategoryCount) return list;
      }
    }
    return list;
  }

  /// 网格里的单个分类 chip（选中 = 主色底白字；跨组时同步一级组）。
  Widget _gridChip(CategoryDto c) {
    final scheme = Theme.of(context).colorScheme;
    final selected = c.id == _selectedCategory;
    return Material(
      type: MaterialType.transparency,
      child: InkWell(
        onTap: () => _selectCommonCategory(c),
        customBorder: const StadiumBorder(),
        // 透明命中区扩到 48×48，视觉胶囊仍按 chipHeight 随字号增高。
        child: ConstrainedBox(
          constraints: const BoxConstraints(
            minWidth: Tokens.touchTarget,
            minHeight: Tokens.touchTarget,
          ),
          child: Align(
            // 高度按胶囊收缩、在命中区内居中；Align 会放宽宽度约束，
            // 视觉胶囊须用满网格单元宽，不能按文字收缩。
            heightFactor: 1,
            child: SizedBox(
              width: double.infinity,
              child: LayoutBuilder(
                builder: (BuildContext context, BoxConstraints constraints) {
                  // 窄单元叠加大字号时，固定水平内边距会把标签压到连一个字
                  // 和省略号都放不下而只剩空白；按可用宽度收窄、让胶囊仍填满
                  // 单元，文字至少能显示首字与省略号。
                  final dense = constraints.maxWidth < 72;
                  return AnimatedContainer(
                    duration: Tokens.chipDuration,
                    curve: Tokens.chipCurve,
                    constraints: const BoxConstraints(
                      minHeight: Tokens.chipHeight,
                    ),
                    alignment: Alignment.center,
                    padding: EdgeInsets.symmetric(
                      horizontal: dense ? Tokens.s4 : Tokens.s8,
                      vertical: Tokens.s4,
                    ),
                    decoration: BoxDecoration(
                      color: selected
                          ? scheme.primary
                          : scheme.surfaceContainerHighest,
                      borderRadius: Tokens.brFull,
                    ),
                    child: Text(
                      c.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: Tokens.fontLabel,
                        fontWeight: selected
                            ? FontWeight.w600
                            : FontWeight.w500,
                        color: selected
                            ? scheme.onPrimary
                            : scheme.onSurfaceVariant,
                      ),
                    ),
                  );
                },
              ),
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

    /// 主账户显示：组合模式下显示「组合 · 账户A + 账户B」。
    Widget accountValueOrCombo(int? id) {
      final parts = _comboParts;
      if (parts == null || parts.length < 2) return accountValue(id);
      final names = <String>[];
      for (final p in parts) {
        final a = _accountById(p.accountId.toInt());
        names.add(a?.name ?? '');
      }
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Icon(
            Icons.account_balance_wallet_outlined,
            size: Tokens.iconMd,
            color: scheme.primary,
          ),
          const SizedBox(width: Tokens.s8),
          Flexible(
            child: Text(
              '${s.comboAccount} · ${names.where((n) => n.isNotEmpty).join(' + ')}',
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

    final isExistingCombo = _isEditing && _comboGroupId > 0;
    Widget wrapComboHint(Widget child) {
      if (!isExistingCombo) return child;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          child,
          Padding(
            padding: const EdgeInsets.fromLTRB(
              Tokens.s16,
              0,
              Tokens.s16,
              Tokens.s8,
            ),
            child: Text(
              s.createSingleLockedForCombo,
              key: const ValueKey<String>('create.singleLockedForComboHint'),
              style: TextStyle(
                fontSize: Tokens.fontCaption,
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
        ],
      );
    }

    switch (_kind) {
      case EntryKind.expense:
        return wrapComboHint(
          Material(
            type: MaterialType.transparency,
            child: InkWell(
              onTap: () async {
                if (_comboParts != null) {
                  await _editCombo();
                  return;
                }
                final a = await _pickAccount(s.payAccount, allowCombo: true);
                final picked = a?.account;
                if (picked != null && mounted) {
                  setState(() {
                    _selectedAccount = picked.id;
                    _comboParts = null;
                    _comboGroupId = 0;
                    _accountError = null;
                  });
                }
              },
              child: row(
                Row(
                  children: <Widget>[
                    Flexible(child: label(s.payAccount)),
                    const SizedBox(width: Tokens.s8),
                    Expanded(
                      child: Align(
                        alignment: Alignment.centerRight,
                        child: accountValueOrCombo(_selectedAccount),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      case EntryKind.income:
        return wrapComboHint(
          Material(
            type: MaterialType.transparency,
            child: InkWell(
              onTap: () async {
                if (_comboParts != null) {
                  await _editCombo();
                  return;
                }
                final a = await _pickAccount(
                  s.receiveAccount,
                  allowCombo: true,
                );
                final picked = a?.account;
                if (picked != null && mounted) {
                  setState(() {
                    _selectedAccount = picked.id;
                    _comboParts = null;
                    _comboGroupId = 0;
                    _accountError = null;
                  });
                }
              },
              child: row(
                Row(
                  children: <Widget>[
                    Flexible(child: label(s.receiveAccount)),
                    const SizedBox(width: Tokens.s8),
                    Expanded(
                      child: Align(
                        alignment: Alignment.centerRight,
                        child: accountValueOrCombo(_selectedAccount),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      case EntryKind.transfer:
        return wrapComboHint(
          row(
            Row(
              children: <Widget>[
                Expanded(
                  child: InkWell(
                    onTap: () async {
                      if (_comboParts != null) {
                        await _editCombo();
                        return;
                      }
                      final a = await _pickAccount(
                        s.fromAccount,
                        allowCombo: true,
                      );
                      final picked = a?.account;
                      if (picked != null && mounted) {
                        setState(() {
                          _selectedAccount = picked.id;
                          _comboParts = null;
                          _comboGroupId = 0;
                          _accountError = null;
                        });
                      }
                    },
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: accountValueOrCombo(_selectedAccount),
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
                      final picked = a?.account;
                      if (picked != null && mounted) {
                        setState(() {
                          _selectedTarget = picked.id;
                          _targetError = null;
                        });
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
          ),
        );
      case EntryKind.loan:
        return Material(
          type: MaterialType.transparency,
          child: InkWell(
            onTap: () async {
              if (_comboParts != null) {
                await _editCombo();
                return;
              }
              final a = await _pickAccount(
                s.accountLabel,
                comboDisabledHint: s.comboLoanNotAllowed,
              );
              final picked = a?.account;
              if (picked != null && mounted) {
                setState(() {
                  _selectedAccount = picked.id;
                  _comboParts = null;
                  _comboGroupId = 0;
                  _accountError = null;
                });
              }
            },
            child: row(
              Row(
                children: <Widget>[
                  Flexible(child: label(s.accountLabel)),
                  const SizedBox(width: Tokens.s8),
                  Expanded(
                    child: Align(
                      alignment: Alignment.centerRight,
                      child: accountValueOrCombo(_selectedAccount),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
    }
  }

  /// 借贷「对方」表单行（成员选择器为单选，仅绑定对方成员引用）。
  Widget _memberRow(RstarStrings s) {
    final scheme = Theme.of(context).colorScheme;
    final hasMember = _selectedMemberId != null;
    return Material(
      type: MaterialType.transparency,
      child: InkWell(
        onTap: _pickMember,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: Tokens.rowHeight),
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: Tokens.s16,
              vertical: Tokens.s8,
            ),
            child: Row(
              children: <Widget>[
                Flexible(
                  child: Text(
                    s.counterparty,
                    style: TextStyle(
                      fontSize: Tokens.fontBody,
                      color: scheme.onSurface,
                    ),
                  ),
                ),
                const SizedBox(width: Tokens.s8),
                Expanded(
                  child: Align(
                    alignment: Alignment.centerRight,
                    child: Text(
                      _memberName(s),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: Tokens.fontBody,
                        color: hasMember
                            ? scheme.onSurface
                            : scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                ),
                Icon(
                  Icons.chevron_right,
                  size: Tokens.iconMd,
                  color: scheme.onSurfaceVariant,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 借贷「还款日」表单行（真实修改 occurred 之外的 due_date_ms，支持一键清除）。
  Widget _dueDateRow(RstarStrings s) {
    final scheme = Theme.of(context).colorScheme;
    final due = _dueDateMs;
    return Material(
      type: MaterialType.transparency,
      child: InkWell(
        onTap: () => _withSheet(_pickDueDate),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: Tokens.rowHeight),
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: Tokens.s16,
              vertical: Tokens.s8,
            ),
            child: Row(
              children: <Widget>[
                Flexible(
                  child: Text(
                    s.dueDate,
                    style: TextStyle(
                      fontSize: Tokens.fontBody,
                      color: scheme.onSurface,
                    ),
                  ),
                ),
                const SizedBox(width: Tokens.s8),
                Expanded(
                  child: Align(
                    alignment: Alignment.centerRight,
                    child: Text(
                      due == null ? s.unselected : _fullDate(due),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: Tokens.fontBody,
                        color: due == null
                            ? scheme.onSurfaceVariant
                            : scheme.onSurface,
                      ),
                    ),
                  ),
                ),
                if (due != null)
                  IconButton(
                    key: const ValueKey<String>('create.clearDueDate'),
                    icon: const Icon(Icons.close, size: Tokens.iconMd),
                    tooltip: s.loanDueDateClear,
                    onPressed: () => setState(() => _dueDateMs = null),
                  ),
                Icon(
                  Icons.chevron_right,
                  size: Tokens.iconMd,
                  color: scheme.onSurfaceVariant,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 借贷对方名称（未选时「未选择」；旧引用已软删成员显示已删除）。
  String _memberName(RstarStrings s) {
    final selected = _selectedMemberId;
    if (selected == null) return s.unselected;
    for (final m in _members) {
      if (m.id == selected) return m.name;
    }
    final name = _counterpartyDeleted || _counterpartyName.isNotEmpty
        ? _counterpartyName
        : '';
    return s.memberDeletedLabel(name);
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
          // 照片与地址在独立行（_mediaSection），备注行只负责备注。
        ],
      ),
    );
  }

  /// 照片 + 地址行（v6）：点地址可编辑，点相机添加照片，缩略图可删除。
  Widget _mediaSection(RstarStrings s) {
    final scheme = Theme.of(context).colorScheme;
    final hasAddress = _address.trim().isNotEmpty;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        _divider(),
        Material(
          type: MaterialType.transparency,
          child: InkWell(
            onTap: _openAddress,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: Tokens.rowHeight),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: Tokens.s16),
                child: Row(
                  children: <Widget>[
                    Icon(
                      Icons.place_outlined,
                      size: Tokens.iconMd,
                      color: scheme.onSurfaceVariant,
                    ),
                    const SizedBox(width: Tokens.s8),
                    Expanded(
                      child: Text(
                        hasAddress ? _address : s.detailAddress,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: Tokens.fontBody,
                          color: hasAddress
                              ? scheme.onSurface
                              : scheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                    IconButton(
                      key: const ValueKey<String>('create.locateButton'),
                      tooltip: s.locateTooltip,
                      icon: _locating
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.my_location, size: Tokens.iconMd),
                      onPressed: _locating ? null : _fillLocation,
                    ),
                    IconButton(
                      tooltip: s.addPhoto,
                      icon: const Icon(
                        Icons.add_a_photo_outlined,
                        size: Tokens.iconMd,
                      ),
                      onPressed: _choosePhotoSource,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        if (_photos.isNotEmpty)
          SizedBox(
            height: 84,
            child: ListView.separated(
              padding: const EdgeInsets.symmetric(horizontal: Tokens.s16),
              scrollDirection: Axis.horizontal,
              itemCount: _photos.length,
              separatorBuilder: (_, _) => const SizedBox(width: Tokens.s8),
              itemBuilder: (context, index) {
                final path = _photos[index];
                final syncPath = photoAbsolutePathSync(path);
                if (syncPath != null) {
                  return _buildPhotoThumb(
                    s: s,
                    scheme: scheme,
                    relative: path,
                    file: syncPath,
                    index: index,
                  );
                }
                final future = _photoFutures.putIfAbsent(
                  path,
                  () => absolutePhotoPath(path),
                );
                return FutureBuilder<String>(
                  future: future,
                  builder: (context, snapshot) => _buildPhotoThumb(
                    s: s,
                    scheme: scheme,
                    relative: path,
                    file: snapshot.data,
                    index: index,
                  ),
                );
              },
            ),
          ),
      ],
    );
  }

  /// 单个 72×72 缩略图（同步路径优先 + 固定 72dp 缺失占位，避免闪烁塌陷）。
  Widget _buildPhotoThumb({
    required RstarStrings s,
    required ColorScheme scheme,
    required String relative,
    required String? file,
    required int index,
  }) {
    Widget placeholder() => Container(
      width: 72,
      height: 72,
      color: scheme.surfaceContainerHigh,
      alignment: Alignment.center,
      child: Tooltip(
        message: s.photoMissingPlaceholder,
        child: const Icon(Icons.broken_image_outlined),
      ),
    );
    return Stack(
      children: <Widget>[
        GestureDetector(
          onTap: file == null
              ? null
              : () => _previewPhoto(relative, file, index),
          onLongPress: () => _photoActions(index),
          child: ClipRRect(
            borderRadius: Tokens.br8,
            child: file == null
                ? placeholder()
                : Image.file(
                    File(file),
                    width: 72,
                    height: 72,
                    fit: BoxFit.cover,
                    errorBuilder: (_, _, _) => placeholder(),
                  ),
          ),
        ),
        Positioned(
          top: 0,
          right: 0,
          child: SizedBox(
            width: Tokens.touchTarget,
            height: Tokens.touchTarget,
            child: Tooltip(
              message: s.delete,
              child: InkWell(
                borderRadius: Tokens.brFull,
                onTap: () => setState(() => _photos.removeAt(index)),
                child: Align(
                  alignment: Alignment.topRight,
                  child: Container(
                    decoration: BoxDecoration(
                      color: scheme.scrim.withValues(alpha: 0.6),
                      shape: BoxShape.circle,
                    ),
                    padding: const EdgeInsets.all(2),
                    child: const Icon(
                      Icons.close,
                      size: 14,
                      color: Colors.white,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  /// 选择照片来源（相册 / 相机）。
  Future<void> _choosePhotoSource() async {
    final camera = await _withSheet(() => showPhotoSourceSheet(context));
    if (camera == null || !mounted) return;
    await _addPhoto(camera: camera);
  }

  Future<void> _addPhoto({required bool camera}) async {
    final info = _info;
    if (info == null) return;
    try {
      final path = await pickAndStorePhoto(
        bookId: _effectiveBookId,
        camera: camera,
      );
      if (path != null && mounted) setState(() => _photos.add(path));
    } catch (e) {
      if (mounted) _toast(userError(e, stringsOf(context)));
    }
  }

  /// 全屏预览照片，可分享。
  /// 照片长按操作：左移 / 右移 / 删除（顺序即保存进 `img_json` 的顺序）。
  Future<void> _photoActions(int index) async {
    final s = stringsOf(context);
    final action = await _withSheet(
      () => showModalBottomSheet<String>(
        context: context,
        showDragHandle: true,
        builder: (sheetContext) => SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              ListTile(
                enabled: index > 0,
                leading: const Icon(Icons.arrow_back),
                title: Text(s.moveUp),
                onTap: () => Navigator.of(sheetContext).pop('left'),
              ),
              ListTile(
                enabled: index < _photos.length - 1,
                leading: const Icon(Icons.arrow_forward),
                title: Text(s.moveDown),
                onTap: () => Navigator.of(sheetContext).pop('right'),
              ),
              ListTile(
                leading: const Icon(Icons.delete_outline),
                title: Text(s.delete),
                onTap: () => Navigator.of(sheetContext).pop('delete'),
              ),
            ],
          ),
        ),
      ),
    );
    if (!mounted || action == null) return;
    setState(() {
      if (action == 'delete') {
        _photos.removeAt(index);
      } else if (action == 'left' && index > 0) {
        final item = _photos.removeAt(index);
        _photos.insert(index - 1, item);
      } else if (action == 'right' && index < _photos.length - 1) {
        final item = _photos.removeAt(index);
        _photos.insert(index + 1, item);
      }
    });
  }

  /// 预览照片：缩放、系统分享、按 1:1 / 4:3 / 16:9 居中裁剪。
  Future<void> _previewPhoto(String relative, String path, int index) async {
    final s = stringsOf(context);
    final overlayStyle = TextButton.styleFrom(foregroundColor: Colors.white);
    await _withSheet(
      () => showDialog<void>(
        context: context,
        builder: (dialogContext) => Dialog(
          backgroundColor: Colors.black,
          insetPadding: const EdgeInsets.all(Tokens.s16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Flexible(
                child: InteractiveViewer(
                  maxScale: 5,
                  child: Image.file(
                    File(path),
                    fit: BoxFit.contain,
                    errorBuilder: (_, _, _) => const Padding(
                      padding: EdgeInsets.all(Tokens.s24),
                      child: Icon(
                        Icons.broken_image_outlined,
                        color: Colors.white,
                        size: Tokens.iconLg,
                      ),
                    ),
                  ),
                ),
              ),
              Wrap(
                alignment: WrapAlignment.end,
                children: <Widget>[
                  for (final (label, aspect) in <(String, double)>[
                    ('1:1', 1),
                    ('4:3', 4 / 3),
                    ('16:9', 16 / 9),
                  ])
                    TextButton(
                      style: overlayStyle,
                      onPressed: () async {
                        final cropped = await cropStoredPhoto(relative, aspect);
                        if (!dialogContext.mounted) return;
                        if (cropped == null) {
                          ScaffoldMessenger.of(dialogContext)
                            ..hideCurrentSnackBar()
                            ..showSnackBar(
                              SnackBar(content: Text(s.msgSaveFailed)),
                            );
                          return;
                        }
                        if (mounted) {
                          setState(() => _photos[index] = cropped);
                        }
                        Navigator.of(dialogContext).pop();
                      },
                      child: Text('${s.cropPhoto} $label'),
                    ),
                  TextButton.icon(
                    style: overlayStyle,
                    onPressed: () async {
                      final ok = await PlatformChannel.shareFile(
                        path,
                        mime: _photoMimeOf(path),
                      );
                      if (!ok && dialogContext.mounted) {
                        ScaffoldMessenger.of(dialogContext)
                          ..hideCurrentSnackBar()
                          ..showSnackBar(
                            SnackBar(content: Text(s.msgShareFailed)),
                          );
                      }
                    },
                    icon: const Icon(Icons.share_outlined),
                    label: Text(s.sharePhoto),
                  ),
                  TextButton(
                    style: overlayStyle,
                    onPressed: () => Navigator.of(dialogContext).pop(),
                    child: Text(s.close),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 编辑地址文本（使用自持控制器的 StatefulWidget 弹窗，避免退场动画期间误 dispose）。
  Future<void> _openAddress() async {
    final text = await _withSheet(
      () => _AddressDialog.show(context: context, initial: _address),
    );
    if (text == null || !mounted) return;
    setState(() => _address = text.trim());
  }

  /// 取当前位置（经纬度文本）；无权限/服务关闭或系统异常时明确提示，不吞错不伪造。
  Future<void> _fillLocation() async {
    final s = stringsOf(context);
    setState(() => _locating = true);
    try {
      if (!await Geolocator.isLocationServiceEnabled()) {
        if (!mounted) return;
        setState(() => _locating = false);
        _toast(s.msgLocationDisabled);
        return;
      }
      var permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission();
      }
      if (permission == LocationPermission.denied ||
          permission == LocationPermission.deniedForever) {
        if (!mounted) return;
        setState(() => _locating = false);
        _toast(s.msgLocationDenied);
        return;
      }
      final pos = await Geolocator.getCurrentPosition();
      if (!mounted) return;
      setState(() {
        _address =
            '${pos.latitude.toStringAsFixed(5)}, ${pos.longitude.toStringAsFixed(5)}';
        _locating = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _locating = false);
      _toast(userError(e, s, fallback: s.locationFailed));
    }
  }

  /// 退款行（编辑态支出/收入）：显示已退累计，点开管理多个退款子单。
  Widget _refundRow(RstarStrings s) {
    final scheme = Theme.of(context).colorScheme;
    final hasRefund = _refundCents > 0;
    return Material(
      type: MaterialType.transparency,
      child: InkWell(
        onTap: _openRefunds,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: Tokens.rowHeight),
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: Tokens.s16,
              vertical: Tokens.s8,
            ),
            child: Row(
              children: <Widget>[
                Text(
                  s.refundTitle,
                  style: TextStyle(
                    fontSize: Tokens.fontBody,
                    color: scheme.onSurface,
                  ),
                ),
                const SizedBox(width: Tokens.s8),
                Expanded(
                  child: Align(
                    alignment: Alignment.centerRight,
                    child: Text(
                      hasRefund
                          ? moneyTextOf(
                              _refundCents,
                              currency: _selectedCurrency,
                            )
                          : s.noRefund,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: Tokens.fontBody,
                        color: hasRefund
                            ? scheme.onSurface
                            : scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                ),
                Icon(
                  Icons.chevron_right,
                  size: Tokens.iconMd,
                  color: scheme.onSurfaceVariant,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 时间行：合并显示原日期与时间值；点开日期/时间二选一菜单。
  ///
  /// 值用 FittedBox 缩放兜底，窄屏/大字体下也不省略时间。
  Widget _timeRow(RstarStrings s) {
    final scheme = Theme.of(context).colorScheme;
    return Material(
      type: MaterialType.transparency,
      child: Builder(
        builder: (BuildContext rowContext) => InkWell(
          key: const ValueKey<String>('create.timeRow'),
          onTap: () => _withSheet(() => _pickOccurred(rowContext)),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: Tokens.rowHeight),
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: Tokens.s16,
                vertical: Tokens.s8,
              ),
              child: Row(
                children: <Widget>[
                  Text(
                    s.timeLabel,
                    style: TextStyle(
                      fontSize: Tokens.fontBody,
                      color: scheme.onSurface,
                    ),
                  ),
                  const SizedBox(width: Tokens.s8),
                  Expanded(
                    child: Align(
                      alignment: Alignment.centerRight,
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerRight,
                        child: Text(
                          _occurredLabel(s),
                          maxLines: 1,
                          style: TextStyle(
                            fontSize: Tokens.fontBody,
                            color: scheme.onSurface,
                          ),
                        ),
                      ),
                    ),
                  ),
                  Icon(
                    Icons.chevron_right,
                    size: Tokens.iconMd,
                    color: scheme.onSurfaceVariant,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 时间行显示值：今天/跨年 yyyy-MM-dd/当年 MM-dd + 星期 + 补零时间。
  String _occurredLabel(RstarStrings s) {
    final t = DateTime.fromMillisecondsSinceEpoch(_occurredMs);
    final now = DateTime.now();
    final isToday =
        t.year == now.year && t.month == now.month && t.day == now.day;
    final weekday = s.weekday(t.weekday - 1);
    final dateLabel = isToday
        ? '${s.todayMarker} $weekday'
        : t.year != now.year
        ? '${t.year}-${two(t.month)}-${two(t.day)} $weekday'
        : '${two(t.month)}-${two(t.day)} $weekday';
    return '$dateLabel ${two(t.hour)}:${two(t.minute)}';
  }

  /// 优惠/手续费金额行：单个 Text 承载完整可读串（如「优惠 1,234.56」）。
  Widget _amountFieldRow({required String text, required VoidCallback onTap}) {
    final scheme = Theme.of(context).colorScheme;
    return Material(
      type: MaterialType.transparency,
      child: InkWell(
        onTap: onTap,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: Tokens.rowHeight),
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: Tokens.s16,
              vertical: Tokens.s8,
            ),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    text,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: Tokens.fontBody,
                      color: scheme.onSurface,
                    ),
                  ),
                ),
                Icon(
                  Icons.chevron_right,
                  size: Tokens.iconMd,
                  color: scheme.onSurfaceVariant,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 「更多」行：展开未设置的优惠/手续费行；只在有这两项的档位出现。
  Widget _moreRow(RstarStrings s) {
    final scheme = Theme.of(context).colorScheme;
    return Material(
      type: MaterialType.transparency,
      child: InkWell(
        key: const ValueKey<String>('create.moreActions'),
        onTap: () => setState(() => _showMoreFields = true),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: Tokens.rowHeight),
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: Tokens.s16,
              vertical: Tokens.s8,
            ),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    s.moreActions,
                    style: TextStyle(
                      fontSize: Tokens.fontBody,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
                Icon(
                  Icons.expand_more,
                  size: Tokens.iconMd,
                  color: scheme.onSurfaceVariant,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 布尔/枚举属性胶囊行：付款态（支出/收入/借贷）+ 报销态（仅支出）+ 计入收支（支出/收入）。
  ///
  /// 优惠/手续费改由独立金额行承载；转账档没有布尔胶囊；
  /// 非支出档（收入/转账/借贷）隐藏报销胶囊（历史带报销收入由只读提示条单独处理）。
  Widget _attrChipRow2(RstarStrings s) {
    if (_kind == EntryKind.transfer) return const SizedBox.shrink();
    final paidLabel = switch (_kind) {
      EntryKind.loan => (_paid ? s.paid : s.unpaid),
      EntryKind.income => (_paid ? s.received : s.notReceived),
      _ => (_paid ? s.paid : s.unpaid),
    };
    return AttrChipRow(
      children: <Widget>[
        AttrChip(label: paidLabel, onTap: () => setState(() => _paid = !_paid)),
        if (_kind == EntryKind.expense)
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
        if (_kind == EntryKind.expense || _kind == EntryKind.income)
          AttrChip(
            label: _includeInBudget
                ? s.includeInBudgetLabel
                : s.excludeFromBudget,
            onTap: () => setState(() => _includeInBudget = !_includeInBudget),
          ),
      ],
    );
  }

  /// 毫秒 → 本地 `yyyy-MM-dd`（还款日表单行）。
  String _fullDate(int ms) {
    final t = DateTime.fromMillisecondsSinceEpoch(ms);
    return '${t.year}-${two(t.month)}-${two(t.day)}';
  }
}

/// 地址编辑对话框（UI-09：自持控制器，route 退场后再 dispose）。
class _AddressDialog extends StatefulWidget {
  const _AddressDialog({required this.initial});

  final String initial;

  static Future<String?> show({
    required BuildContext context,
    required String initial,
  }) => showDialog<String>(
    context: context,
    builder: (_) => _AddressDialog(initial: initial),
  );

  @override
  State<_AddressDialog> createState() => _AddressDialogState();
}

class _AddressDialogState extends State<_AddressDialog> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.initial,
  );

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    return AlertDialog(
      title: Text(s.detailAddress),
      content: TextField(
        controller: _controller,
        autofocus: true,
        maxLength: 200,
        decoration: InputDecoration(labelText: s.detailAddress),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(s.cancel),
        ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(_controller.text),
          child: Text(s.save),
        ),
      ],
    );
  }
}

/// 金额输入对话框（优惠/手续费；返回分，null = 取消；非法/负数保留输入并报红）。
class _AmountDialog extends StatefulWidget {
  const _AmountDialog({
    required this.title,
    required this.initialCents,
    this.currency,
  });

  final String title;
  final int initialCents;
  final CurrencyInfo? currency;

  static Future<int?> show({
    required BuildContext context,
    required String title,
    required int initialCents,
    CurrencyInfo? currency,
  }) => showDialog<int>(
    context: context,
    builder: (_) => _AmountDialog(
      title: title,
      initialCents: initialCents,
      currency: currency,
    ),
  );

  @override
  State<_AmountDialog> createState() => _AmountDialogState();
}

class _AmountDialogState extends State<_AmountDialog> {
  final TextEditingController _controller = TextEditingController();
  bool _prefilled = false;
  String? _error;

  CurrencyInfo? get _effectiveCurrency =>
      widget.currency ?? CurrencyScope.maybeCurrencyOf(context);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_prefilled) return;
    _prefilled = true;
    if (widget.initialCents > 0) {
      _controller.text = moneyInputTextOf(
        widget.initialCents,
        currency: _effectiveCurrency,
      );
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final s = stringsOf(context);
    final raw = _controller.text.trim();
    if (raw.isEmpty) {
      Navigator.of(context).pop(0);
      return;
    }
    if (raw.startsWith('-')) {
      setState(() => _error = s.amountMustBePositive);
      return;
    }
    final parsed = tryParseAmountText(
      raw,
      decimals: _effectiveCurrency?.decimals ?? 2,
    );
    if (parsed == null) {
      setState(() => _error = s.amountInputInvalid);
      return;
    }
    if (parsed < 0) {
      setState(() => _error = s.amountMustBePositive);
      return;
    }
    Navigator.of(context).pop(parsed);
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final decimals = _effectiveCurrency?.decimals ?? 2;
    return AlertDialog(
      title: Text(widget.title),
      content: TextField(
        controller: _controller,
        autofocus: true,
        keyboardType: TextInputType.numberWithOptions(decimal: decimals == 2),
        onChanged: (_) {
          if (_error != null) setState(() => _error = null);
        },
        onSubmitted: (_) => _submit(),
        decoration: InputDecoration(errorText: _error),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(s.cancel),
        ),
        TextButton(onPressed: _submit, child: Text(s.save)),
      ],
    );
  }
}

/// 按扩展名推断分享 MIME：系统分享面板据此筛选可接收的应用。
///
/// 裁剪产物固定为 PNG；相机/相册原图可能无扩展名或为少见格式，交给 `image/*`。
String _photoMimeOf(String path) {
  final dot = path.lastIndexOf('.');
  final ext = dot >= 0 ? path.substring(dot + 1).toLowerCase() : '';
  return switch (ext) {
    'jpg' || 'jpeg' => 'image/jpeg',
    'png' => 'image/png',
    _ => 'image/*',
  };
}
