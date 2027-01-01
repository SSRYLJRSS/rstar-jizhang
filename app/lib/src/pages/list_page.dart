// 明细列表页（WP-19 重写；WP-11a 升级账户即流水、全量扁平金额排序与批量 UX）：
// 规格：历史列表与搜索规格（内部文档已清理）。
//
// 结构：
//   AppBar      ← 明细（账户流水模式显示「明细 · 账户名」）…… 🔍（/search）
//                 🗓（按月时显示月份选择）  ☑（批量管理直接入口）
//                 ⋮（仅账户流水模式：按此账户记一笔/编辑/对账/撤销对账/核对/年费）；
//                 批量态换成「全选 / 取消」
//   期间条      账户流水非显式窗口态显示「本月 / 全部」切换；
//               按月时显示 ‹ 2026-11 ›（点月份标题弹选择器），显式窗口钻取时改为窗口条
//   Header 卡   收入 / 支出 / 结余 三列 StatTile + 「明细 … 排序：时间/金额」
//   列表主体    时间档为日分组卡 DayGroupCard（日期头 + 收/支合计）+ DetailRow 行；
//               金额档为当前窗口全量扁平卡（大额降序，行内显示 MM-dd HH:mm）
//   空态        EmptyState「本月还没有记录」/ 钻取态「当前条件下没有记录」
//
// 钻取（v5 迁移期数据契约，内部文档已清理）：路由参数 bookId/startMs/endMs/title/detailType/
// groupId/categoryId/accountId/emptyDimension 为纯 Dart 参数；显式
// startMs/endMs 必须原样进 `dayGroupsWindow`，不按账单月反推（ADR-0081 后仅三维）；
// `accountId` 同时匹配来源腿与转账转入目标腿（目标腿标注「转入」方向，A04）。
//
// 纪律：
// - 窗口由 Dart `calendar.dart` 按本地时区算好，bridge 只按显式区间分组/合计；
// - 金额一律 int 分，支出红 / 收入绿（Tokens）；时间一律毫秒 UTC（ADR-8）；
// - 排序只在 Dart 侧做（不动 Rust）；
// - 视觉只用 design/tokens.dart 与 design/components/（页面内无颜色/圆角/字号字面量）。
library;

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show Int64List;
import 'package:material_ui/material_ui.dart';

import '../amount.dart' show splitEvenlyCents, tryParseAmountText;
import '../calendar.dart';
import '../currency.dart';
import '../category_style.dart';
import '../db.dart';
import '../design/components/app_card.dart';
import '../design/components/category_avatar.dart';
import '../design/components/day_group_card.dart';
import '../design/components/detail_row.dart';
import '../design/components/empty_state.dart';
import '../design/components/grouped_list_tile.dart';
import '../design/components/money_text.dart';
import '../design/components/picker_sheet.dart';
import '../design/components/section_header.dart';
import '../design/components/stat_tile.dart';
import '../design/components/trailing_amount_column.dart';
import '../design/tokens.dart';
import '../format.dart';
import '../l10n.dart';
import '../photo/photo_viewer_page.dart';
import '../photo_store.dart';
import '../rust/api.dart';
import '../theme_controller.dart';
import '../design/components/responsive_body.dart';
import 'accounts_page.dart'
    show
        AccountFormSheet,
        kCreditCardKind,
        showAccountReconcileDialog,
        showCreditFeeSheet;

/// 排序档（Dart 侧排序，默认时间倒序；金额档为当前窗口全量扁平大额降序）。
enum DetailSort {
  /// 时间倒序（默认，与原版一致）。
  time,

  /// 金额从大到小（当前窗口全量扁平排序，行内显示 MM-dd HH:mm，B06）。
  amount,
}

/// 窗口明细查询（生产走 bridge `dayGroupsWindow`；测试注入记录调用参数）。
typedef MonthDetailLoader = Future<MonthDetailDto> Function({
  required int bookId,
  required int startMs,
  required int endMs,
  required int year,
  required int month,
  required int utcOffsetMs,
});

/// 批量软删（生产走 bridge `softDeleteDetails` 单事务；测试注入故障）。
typedef DetailDeleteLoader = Future<void> Function(List<int> ids);

/// 批量设置备注（生产走 bridge `setDetailsRemarkBatch`；测试注入）。
typedef BatchRemarkLoader = Future<void> Function(List<int> ids, String remark);

/// 批量改分类时读取一级组（生产走 bridge `listGroups`；测试注入）。
typedef BatchGroupLoader = Future<List<CategoryGroupDto>> Function(
  int bookId,
  int detailType,
);

/// 读取某组下的二级分类（生产走 bridge `listCategoriesByGroup`；测试注入）。
typedef BatchCategoryLoader = Future<List<CategoryDto>> Function(int groupId);

/// 批量改账户时读取账户（生产走 bridge `listAccounts`；测试注入）。
typedef BatchAccountLoader = Future<List<AccountDto>> Function(int bookId);

/// 批量提交（生产走 bridge `updateDetailsBatch`；测试注入）。
typedef BatchUpdateLoader = Future<void> Function(BatchUpdateInput input);

/// 账本列表（生产走 bridge `listBooks`；测试注入合成账本）。
typedef BookListLoader = Future<List<BookDto>> Function();

/// 跨账本转移提交（生产走 bridge `copyDetailsToBook` / `moveDetailsToBook`；
/// 测试注入记录参数或故障）。
typedef BookTransferLoader = Future<void> Function(
  BookTransferInput input,
  bool move,
);

/// 组合展开预览（生产走 bridge `expandTransferCombos`；测试注入）。
typedef TransferComboExpandLoader = Future<TransferComboExpansionDto> Function(
  List<int> ids,
);

/// 组合分片查询（生产走 bridge `listComboParts`；测试注入）。
typedef ComboPartsLoader = Future<List<DetailDto>> Function(int id);

/// 账本成员列表（转移借贷无对方时检查目标账本是否有 live 成员；测试注入）。
typedef BookMemberLoader = Future<List<MemberDto>> Function(int bookId);

/// 批量加入关联时读取已有分组（生产走 bridge `listDetailLinks`；测试注入）。
typedef BatchLinkLoader = Future<List<DetailLinkDto>> Function(int bookId);

/// 批量设置核对状态（生产走 bridge `setDetailsChecked`；测试注入）。
typedef BatchCheckLoader = Future<void> Function(List<int> ids, bool checked);

/// 账户全量读取（账户即流水页顶栏动作；生产走 bridge `listAccountsFull`）。
typedef AccountRowsLoader = Future<List<AccountRowDto>> Function(int bookId);

/// `/list` 的结构化钻取参数（纯 Dart 路由参数，不属于 bridge DTO）。
///
/// 与 v5 迁移期数据契约一致（内部文档已清理）：
/// - [startMs]/[endMs] 同时 >0 时为显式窗口，必须原样交给 `dayGroupsWindow`，
///   不得从起点反推账单月（年/日钻取会因此丢窗口）；
/// - [bookId] 缺省（<=0）才回退当前 `ensureDb().bookId`；
/// - 单值维度用 0 表示「不指定」；
/// - 空值桶（未设置分类/未设置账户）只能用 [emptyDimension] 表达，
///   0 不能冒充「只看空值」。
class ListDrillFilter {
  /// 创建钻取参数（默认全不限制）。
  const ListDrillFilter({
    this.bookId = 0,
    this.startMs = 0,
    this.endMs = 0,
    this.title = '',
    this.detailType,
    this.groupId = 0,
    this.categoryId = 0,
    this.accountId = 0,
    this.emptyDimension = '',
  });

  /// 从路由 arguments 解析（后端可能给 List 或逗号串，均做健壮解析）。
  factory ListDrillFilter.fromArguments(Object? arguments) {
    if (arguments is! Map) return const ListDrillFilter();
    final rawTitle = arguments['title'];
    return ListDrillFilter(
      bookId: _parseId(arguments['bookId']),
      startMs: _parseId(arguments['startMs']),
      endMs: _parseId(arguments['endMs']),
      title: rawTitle is String ? rawTitle.trim() : '',
      detailType: _parseDetailType(arguments['detailType']),
      groupId: _parseId(arguments['groupId']),
      categoryId: _parseId(arguments['categoryId']),
      accountId: _parseId(arguments['accountId']),
      emptyDimension: _parseDimension(arguments['emptyDimension']),
    );
  }

  /// 从 RouteSettings 解析：优先读 `arguments` Map，缺省再兼容 `/list?accountId=...` 查询串。
  factory ListDrillFilter.fromRoute(RouteSettings? settings) {
    final fromArgs = ListDrillFilter.fromArguments(settings?.arguments);
    final name = settings?.name;
    if (name == null || !name.contains('?')) return fromArgs;
    final uri = Uri.tryParse(name);
    if (uri == null || uri.queryParameters.isEmpty) return fromArgs;
    final q = uri.queryParameters;
    return ListDrillFilter(
      bookId: fromArgs.bookId > 0 ? fromArgs.bookId : _parseId(q['bookId']),
      startMs: fromArgs.startMs > 0 ? fromArgs.startMs : _parseId(q['startMs']),
      endMs: fromArgs.endMs > 0 ? fromArgs.endMs : _parseId(q['endMs']),
      title: fromArgs.title.isNotEmpty
          ? fromArgs.title
          : (q['title']?.trim() ?? ''),
      detailType: fromArgs.detailType ?? _parseDetailType(q['detailType']),
      groupId: fromArgs.groupId > 0 ? fromArgs.groupId : _parseId(q['groupId']),
      categoryId: fromArgs.categoryId > 0
          ? fromArgs.categoryId
          : _parseId(q['categoryId']),
      accountId: fromArgs.accountId > 0
          ? fromArgs.accountId
          : _parseId(q['accountId']),
      emptyDimension: fromArgs.emptyDimension.isNotEmpty
          ? fromArgs.emptyDimension
          : _parseDimension(q['emptyDimension']),
    );
  }

  /// 账本 id（0 = 用当前账本）。
  final int bookId;

  /// 显式窗口起点（毫秒；与 [endMs] 同时 >0 才生效）。
  final int startMs;

  /// 显式窗口终点（毫秒，左闭右开）。
  final int endMs;

  /// 用户可读条件（作为明细页标题后缀）。
  final String title;

  /// 收支类型（0 支出 / 1 收入；null = 不限制）。
  final int? detailType;

  /// 一级分类 id（0 = 不指定）。
  final int groupId;

  /// 二级分类 id（0 = 不指定）。
  final int categoryId;

  /// 账户 id（0 = 不指定）。
  final int accountId;

  /// 空值桶维度：`group/category/account`，空串 = 不筛空值。
  final String emptyDimension;

  /// 是否有显式窗口（两端都有效）。
  bool get hasWindow => startMs > 0 && endMs > 0;

  /// 是否带单值维度条件。
  bool get hasDimension => groupId > 0 || categoryId > 0 || accountId > 0;

  /// 是否带空值桶条件。
  bool get hasEmptyDimension => emptyDimension.isNotEmpty;

  /// 是否处于钻取态（有任一条件时列表按过滤后的记录重算合计）。
  bool get isActive => detailType != null || hasDimension || hasEmptyDimension;

  /// 单条记录是否命中当前条件（空值桶优先，不与普通 id 混用）。
  bool matches(DetailDto row) {
    final type = detailType;
    if (type != null && row.detailType != type) return false;
    switch (emptyDimension) {
      case 'group':
        return row.groupId == 0;
      case 'category':
        return row.categoryId == 0;
      case 'account':
        return row.accountId == 0;
    }
    // 分类钻取以二级 id 为准，只有未指定二级时才用一级 id（保持旧行为）。
    if (categoryId > 0) {
      if (row.categoryId != categoryId) return false;
    } else if (groupId > 0 && row.groupId != groupId) {
      return false;
    }
    // 账户钻取统一包含来源腿与转账转入目标腿（A04 / B01）。
    if (accountId > 0 &&
        row.accountId != accountId &&
        row.targetAccountId != accountId) {
      return false;
    }
    return true;
  }
}

/// 0 / 空 → 0（0 只表示「未指定」，不参与维度比较）。
int _parseId(Object? value) {
  if (value == null) return 0;
  if (value is int) return value;
  if (value is BigInt) return value.toInt();
  if (value is num) return value.toInt();
  if (value is Iterable) {
    for (final item in value) {
      final id = _parseId(item);
      if (id != 0) return id;
    }
    return 0;
  }
  return int.tryParse('$value'.trim()) ?? 0;
}

/// 收支类型：缺省 / 空串 → null（不限制）；0 支出 / 1 收入；其它值不限制。
int? _parseDetailType(Object? value) {
  if (value == null) return null;
  if (value is String && value.trim().isEmpty) return null;
  final type = _parseId(value);
  return type == 0 || type == 1 ? type : null;
}

/// 空值桶维度白名单，其它值视为不筛空值。
String _parseDimension(Object? value) {
  final dimension = value is String ? value.trim() : '';
  return const <String>{'group', 'category', 'account'}.contains(dimension)
      ? dimension
      : '';
}

/// 在完整窗口记录上应用钻取谓词，并用过滤后的记录重算日/月合计。
///
/// 口径（v5 迁移期数据契约 §3 / §4.4 / §5，内部文档已清理）：
/// - 过滤顺序：`detailType` → 维度 / 空值桶；
/// - 汇总只累计 `countsInRegularStats == true` 的记录（0 支出 / 1 收入；转账单列不算收支），
///   金额取「原额 − 退款」净贡献，与后端月合计/报表同一口径；
/// - 钻取态下不计入收支的记录同时从列表移除，保证「列表里的金额 = 汇总口径」；
///   普通按月浏览仍保留这些行（置灰 + 「不计入收支」标记），不丢真实入口。
MonthDetailDto filterMonthDetails(
  MonthDetailDto month,
  ListDrillFilter filter,
) {
  var expense = 0;
  var income = 0;
  var transfer = 0;
  final days = <DayGroupDto>[];
  for (final group in month.days) {
    final rows = <DetailDto>[];
    var dayExpense = 0;
    var dayIncome = 0;
    for (final row in group.rows) {
      if (!filter.matches(row)) continue;
      if (filter.isActive && !row.includeInBudget) continue;
      rows.add(row);
      // 与后端 regular_stat_delta 同口径：待报销/未结算预记不计，退款按净额。
      if (!row.countsInRegularStats) continue;
      switch (row.detailType) {
        case 0:
          dayExpense += row.amountCents - row.refundCents;
        case 1:
          dayIncome += row.amountCents - row.refundCents;
        case 2:
          transfer += row.amountCents;
      }
    }
    if (rows.isEmpty) continue;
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

/// 明细列表页。
class ListPage extends StatefulWidget {
  /// 创建明细列表页。
  const ListPage({
    super.key,
    this.loadMonth,
    this.loadStyles,
    this.deleteDetails,
    this.setRemark,
    this.loadGroups,
    this.loadCategories,
    this.loadAccounts,
    this.updateBatch,
    this.loadBooks,
    this.transferToBook,
    this.expandTransferCombos,
    this.loadComboParts,
    this.loadMembers,
    this.loadLinks,
    this.setChecked,
    this.loadAccountRows,
    this.initialInfo,
  });

  /// 窗口明细查询（null = 调用 bridge `dayGroupsWindow`）。
  final MonthDetailLoader? loadMonth;

  /// 分类样式查询（null = 调用 bridge `listCategoryStyles`）。
  final CategoryStyleLoader? loadStyles;

  /// 批量软删（null = 调用 bridge `softDeleteDetails` 单事务）。
  final DetailDeleteLoader? deleteDetails;

  /// 批量设置备注（null = 调用 bridge `setDetailsRemarkBatch`）。
  final BatchRemarkLoader? setRemark;

  /// 批量改分类的一级组查询（null = 调用 bridge `listGroups`）。
  final BatchGroupLoader? loadGroups;

  /// 批量改分类的二级分类查询（null = 调用 bridge `listCategoriesByGroup`）。
  final BatchCategoryLoader? loadCategories;

  /// 批量改账户的账户查询（null = 调用 bridge `listAccounts`）。
  final BatchAccountLoader? loadAccounts;

  /// 批量改分类/账户的提交（null = 调用 bridge `updateDetailsBatch`）。
  final BatchUpdateLoader? updateBatch;

  /// 跨账本转移的目标账本候选（null = 调用 bridge `listBooks`）。
  final BookListLoader? loadBooks;

  /// 跨账本转移提交（null = 调用 bridge `copyDetailsToBook` / `moveDetailsToBook`）。
  final BookTransferLoader? transferToBook;

  /// 组合展开预览（null = 调用 bridge `expandTransferCombos`）。
  final TransferComboExpandLoader? expandTransferCombos;

  /// 组合分片查询（null = 调用 bridge `listComboParts`）。
  final ComboPartsLoader? loadComboParts;

  /// 目标账本成员查询（null = 调用 bridge `listMembers`）。
  final BookMemberLoader? loadMembers;

  /// 批量加入关联的分组查询（null = 调用 bridge `listDetailLinks`）。
  final BatchLinkLoader? loadLinks;

  /// 批量设置核对状态（null = 调用 bridge `setDetailsChecked`）。
  final BatchCheckLoader? setChecked;

  /// 账户全量读取（账户即流水页顶栏动作；null = 调用 bridge `listAccountsFull`）。
  final AccountRowsLoader? loadAccountRows;

  /// 预置账本信息（测试用；null = 启动时 `ensureDb()`）。
  final AppInfo? initialInfo;

  @override
  State<ListPage> createState() => _ListPageState();
}

class _ListPageState extends State<ListPage> {
  /// 当前浏览账单月的锚点（null = 含今天的账单月）。
  int? _anchorMs;

  /// 月视图数据（bridge `day_groups` 一次取全）。
  MonthDetailDto? _month;

  /// 分类图标/颜色（F3-04；未设置走名称/id 兜底）。
  Map<int, CategoryStyle> _catStyles = const <int, CategoryStyle>{};

  /// 排序档。
  DetailSort _sort = DetailSort.time;

  /// 当前账本 id（批量关联等 bridge 调用用）。
  int _bookId = 1;

  /// 当前账本主币种 id（0 = 人民币；来自 `AppInfo.currencyId`）。
  int _bookCurrencyId = 0;

  /// 钻进其他账本时目标账本的有效显示币种（`displayCurrencyForBook` 结果）。
  CurrencyInfo? _overrideCurrency;

  /// 钻进其他账本时目标账本是否旧非 RMB 待审计只读。
  bool _overrideLegacyAuditReadOnly = false;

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

  /// 结构化钻取条件（路由带入；0 / 空列表 = 不限制）。
  ListDrillFilter _drill = const ListDrillFilter();

  /// 账户即流水模式下的当前账户元数据（用于顶栏编辑/对账/年费菜单）。
  AccountRowDto? _drillAccount;

  /// 账户即流水模式下是否浏览「全部」窗口（默认 false = 本月）。
  bool _accountAllTime = false;

  /// 路由 arguments 只读一次（didChangeDependencies 可能多次触发）。
  bool _argsApplied = false;

  /// 加载代次（快速切换期间/账本时丢弃过期响应）。
  int _generation = 0;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_argsApplied) return;
    _argsApplied = true;
    _drill = ListDrillFilter.fromRoute(ModalRoute.of(context)?.settings);
    _reload();
  }

  /// 查询一页窗口明细（测试可注入 [ListPage.loadMonth]）。
  Future<MonthDetailDto> _queryMonth({
    required int bookId,
    required int startMs,
    required int endMs,
    required int year,
    required int month,
    required int utcOffsetMs,
  }) {
    final loader = widget.loadMonth;
    if (loader != null) {
      return loader(
        bookId: bookId,
        startMs: startMs,
        endMs: endMs,
        year: year,
        month: month,
        utcOffsetMs: utcOffsetMs,
      );
    }
    return dayGroupsWindow(
      bookId: bookId,
      startMs: startMs,
      endMs: endMs,
      year: year,
      month: month,
      utcOffsetMs: utcOffsetMs,
    );
  }

  /// 读取分类样式（测试注入或预置账本时跳过 bridge）。
  Future<List<CategoryStyleDto>> _loadCategoryStyleList(int bookId) {
    final loader = widget.loadStyles;
    if (loader != null) return loader(bookId);
    if (widget.initialInfo != null) {
      return Future<List<CategoryStyleDto>>.value(const <CategoryStyleDto>[]);
    }
    return listCategoryStyles(bookId: bookId);
  }

  /// 对完整窗口记录应用当前钻取条件并重算日/月合计（03 §5 的 `_filterMonth`）。
  MonthDetailDto _filterMonth(MonthDetailDto month) =>
      filterMonthDetails(month, _drill);

  // ==========================================================================
  // 数据
  // ==========================================================================

  /// 加载窗口数据。
  ///
  /// - 有显式 `startMs/endMs` 时原样查询（年/日钻取不反推账单月）；
  /// - 否则按当前锚点所在账单月查询（首页 / 常规明细入口）；
  /// - 汇总与日小计一律由过滤后的完整记录重算，不用未过滤的月总计。
  Future<void> _reload() async {
    final generation = ++_generation;
    if (_month == null && !_loading) setState(() => _loading = true);
    try {
      final info = widget.initialInfo ?? await ensureDb();
      final bookId = _drill.bookId > 0 ? _drill.bookId : info.bookId;
      BookDto? targetBook;
      if (bookId != info.bookId.toInt()) {
        final canLoadBooks =
            widget.loadBooks != null || widget.initialInfo == null;
        if (canLoadBooks) {
          try {
            final books = await _queryBooks();
            for (final b in books) {
              if (b.id.toInt() == bookId) {
                targetBook = b;
                break;
              }
            }
          } catch (_) {
            // 目标账本信息取不到时不阻断明细加载；沿用当前作用域币种。
          }
        }
      }
      final overrideCurrency = targetBook == null
          ? null
          : displayCurrencyForBookDto(targetBook);
      final overrideLegacyAuditReadOnly = targetBook == null
          ? false
          : legacyAuditReadOnlyForBookDto(targetBook);
      final now = DateTime.now();
      final offset = now.timeZoneOffset.inMilliseconds;
      AccountRowDto? drillAccount;
      if (_drill.accountId > 0) {
        final canLoadAccounts =
            widget.loadAccountRows != null || widget.initialInfo == null;
        if (canLoadAccounts) {
          try {
            final rows = widget.loadAccountRows != null
                ? await widget.loadAccountRows!(bookId)
                : (await listAccountsFull(bookId: bookId)).accounts;
            for (final a in rows) {
              if (a.id == _drill.accountId) {
                drillAccount = a;
                break;
              }
            }
          } catch (_) {
            // 账户元数据取不到时不阻断流水展示。
          }
        }
      }
      final MonthDetailDto raw;
      if (_drill.hasWindow) {
        final startLocal = DateTime.fromMillisecondsSinceEpoch(_drill.startMs);
        raw = await _queryMonth(
          bookId: bookId,
          startMs: _drill.startMs,
          endMs: _drill.endMs,
          year: startLocal.year,
          month: startLocal.month,
          utcOffsetMs: offset,
        );
      } else if (_drill.accountId > 0 && _accountAllTime) {
        raw = await _queryMonth(
          bookId: bookId,
          startMs: 0,
          endMs: DateTime.utc(2100, 1, 1).millisecondsSinceEpoch,
          year: now.year,
          month: now.month,
          utcOffsetMs: offset,
        );
      } else {
        final anchor = _anchorMs ?? now.millisecondsSinceEpoch;
        final window = CalendarWindows.billingMonthAt(anchor, info.monthStart);
        final monthLocal = window.startLocal;
        raw = await _queryMonth(
          bookId: bookId,
          startMs: window.startMs,
          endMs: window.endMs,
          year: monthLocal.year,
          month: monthLocal.month,
          utcOffsetMs: offset,
        );
      }
      final styles = await _loadCategoryStyleList(bookId);
      final filtered = _filterMonth(raw);
      if (!mounted || generation != _generation) return;
      final alive = <int>{
        for (final group in filtered.days)
          for (final row in group.rows) row.id,
      };
      setState(() {
        _month = filtered;
        _drillAccount = drillAccount;
        _bookId = bookId;
        _bookCurrencyId =
            targetBook?.currencyId.toInt() ?? info.currencyId.toInt();
        _overrideCurrency = overrideCurrency;
        _overrideLegacyAuditReadOnly = overrideLegacyAuditReadOnly;
        _monthStartDay = info.monthStart;
        _catStyles = parseCategoryStyles(styles);
        _selected.retainWhere(alive.contains);
        _loading = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted || generation != _generation) return;
      final s = stringsOf(context);
      setState(() {
        _error = userError(e, s, fallback: s.loadFailed);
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
  Future<void> _openCreate([int? editId]) => _openCreateWith(editId: editId);

  /// 进记一笔页（支持按账户预选 `initialAccountId`；普通入口保持传 int/null）。
  Future<void> _openCreateWith({int? editId, int? initialAccountId}) async {
    final Object? args = initialAccountId != null
        ? <String, Object?>{
            'editId': ?editId,
            'initialAccountId': initialAccountId,
          }
        : editId;
    final saved = await Navigator.of(context)
        .pushNamed('/create', arguments: args);
    if (saved == true && mounted) await _reload();
  }

  /// 组合组详情：列出各分片、逐片跳转、整组编辑/删除。
  Future<void> _openComboGroup(DetailDto detail) async {
    final s = stringsOf(context);
    final displayCurrency = _effectiveCurrency ?? CurrencyInfo.cny;
    List<DetailDto> parts;
    try {
      final loader = widget.loadComboParts;
      parts = loader != null
          ? await loader(detail.id)
          : await listComboParts(id: detail.id);
    } catch (e) {
      if (!mounted) return;
      _snack(userError(e, s));
      return;
    }
    if (!mounted) return;
    final action = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (sheetContext) => SizedBox(
        height: MediaQuery.sizeOf(sheetContext).height * 0.6,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(
                Tokens.s16,
                0,
                Tokens.s16,
                Tokens.s8,
              ),
              child: Text(
                detail.comboName.isEmpty
                    ? s.comboAccountTitle
                    : detail.comboName,
                style: Theme.of(sheetContext).textTheme.titleLarge,
              ),
            ),
            if (detail.address.isNotEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: Tokens.s16),
                child: Text(
                  detail.address,
                  style: TextStyle(
                    fontSize: Tokens.fontCaption,
                    color: Theme.of(sheetContext).colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            const SizedBox(height: Tokens.s8),
            Expanded(
              child: ListView.separated(
                itemCount: parts.length,
                separatorBuilder: (_, _) => const Divider(height: 1),
                itemBuilder: (context, index) {
                  final part = parts[index];
                  final maxWidth = kTrailingAmountMaxWidth(sheetContext);
                  final trailing = ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: maxWidth),
                    child: MoneyText(
                      part.amountCents.toInt(),
                      currency: displayCurrency,
                      kind: moneyKindForDetailType(part.detailType.toInt()),
                      explicitSign: explicitSignForDetailType(part.sign),
                      textAlign: TextAlign.end,
                    ),
                  );
                  return ListTile(
                    title: Text(
                      '${part.accountName} · ${part.categoryName.isEmpty ? s.uncategorized : part.categoryName}',
                    ),
                    subtitle: part.remark.isEmpty ? null : Text(part.remark),
                    trailing: trailing,
                    onTap: () =>
                        Navigator.of(sheetContext).pop('edit:${part.id}'),
                  );
                },
              ),
            ),
            SafeArea(
              top: false,
              child: Padding(
                padding: const EdgeInsets.all(Tokens.s12),
                child: Row(
                  children: <Widget>[
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: () =>
                            Navigator.of(sheetContext)
                                .pop('edit:${parts.first.id}'),
                        icon: const Icon(Icons.edit_outlined),
                        label: Text(s.edit),
                      ),
                    ),
                    const SizedBox(width: Tokens.s8),
                    Expanded(
                      child: FilledButton.icon(
                        style: FilledButton.styleFrom(
                          backgroundColor: Theme.of(sheetContext)
                              .colorScheme
                              .error,
                        ),
                        onPressed: () =>
                            Navigator.of(sheetContext).pop('delete'),
                        icon: const Icon(Icons.delete_outline),
                        label: Text(s.delete),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
    if (!mounted || action == null) return;
    if (action == 'delete') {
      final ok = await _confirmDeleteCombo(s);
      if (!ok || !mounted) return;
      try {
        await softDeleteCombo(groupId: detail.comboGroupId);
        await _reload();
      } catch (e) {
        if (!mounted) return;
        _snack(userError(e, s));
      }
      return;
    }
    if (action.startsWith('edit:')) {
      final id = int.tryParse(action.substring(5));
      if (id != null) await _openCreate(id);
    }
  }

  Future<bool> _confirmDeleteCombo(RstarStrings s) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(s.delete),
        content: Text(s.comboDeleteHint),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(s.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(s.delete),
          ),
        ],
      ),
    );
    return ok == true;
  }

  /// 顶栏 🔍：进全局搜索，返回后重载（搜索页里也能进编辑）。
  Future<void> _openSearch() async {
    await Navigator.of(context).pushNamed('/search');
    if (mounted) await _reload();
  }

  /// 清除钻取条件，回到当前账单月的普通明细。
  Future<void> _clearDrill() async {
    _exitBatch();
    setState(() {
      _drill = const ListDrillFilter();
      _drillAccount = null;
      _accountAllTime = false;
      _anchorMs = null;
    });
    await _reload();
  }

  /// 账户即流水顶栏动作：编辑 / 对账 / 撤销对账 / 核对 / 年费规则。
  Future<bool> _accountReconcile(AccountRowDto account) async {
    final s = stringsOf(context);
    final currency = _effectiveCurrency;
    final actual = await showAccountReconcileDialog(context, account: account);
    if (!mounted || actual == null) return false;
    try {
      final diff = await reconcileAccountV2(
        accountId: account.id,
        actualBalanceCents: actual,
        nowMs: DateTime.now().millisecondsSinceEpoch,
      );
      if (!mounted) return true;
      await _reload();
      if (!mounted) return false;
      final sign = diff >= 0 ? '+' : '-';
      _snack(
        '${s.reconcileDone} · ${s.reconcileDiff} '
        '$sign${moneyTextOf(diff.abs(), currency: currency)}',
      );
      return true;
    } catch (e) {
      if (mounted) _snack(userError(e, s));
      return false;
    }
  }

  Future<bool> _accountUndoReconcile(AccountRowDto account) async {
    final s = stringsOf(context);
    try {
      await undoReconcile(accountId: account.id);
      if (!mounted) return true;
      await _reload();
      if (mounted) _snack(s.undoReconcileDone);
      return true;
    } catch (e) {
      if (mounted) _snack(userError(e, s));
      return false;
    }
  }

  Future<bool> _accountSetChecked(AccountRowDto account, bool checked) async {
    final s = stringsOf(context);
    try {
      await setAccountChecked(accountId: account.id, checked: checked);
      if (!mounted) return true;
      await _reload();
      return true;
    } catch (e) {
      if (mounted) _snack(userError(e, s));
      return false;
    }
  }

  Future<bool> _accountAnnualFee(AccountRowDto account) async {
    final saved = await showCreditFeeSheet(context, account);
    if (saved && mounted) {
      await _reload();
      return true;
    }
    return false;
  }

  Future<void> _accountEdit(AccountRowDto account) async {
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
      builder: (_) => AccountFormSheet(
        bookId: _bookId,
        edit: account,
        onReconcile: () => _accountReconcile(account),
        onUndoReconcile: () => _accountUndoReconcile(account),
        onSetChecked: (checked) => _accountSetChecked(account, checked),
        onAnnualFee: () => _accountAnnualFee(account),
      ),
    );
    if (saved == true && mounted) {
      await _reload();
    }
  }

  // ==========================================================================
  // 批量态
  // ==========================================================================

  /// 受退款删除守卫保护的行：退款子单（`from_src=5`）与含退款的父单。
  bool _isProtectedRefundRow(DetailDto row) =>
      row.fromSrc == 5 || row.refundCents > 0;

  /// 受退款删除守卫保护的行 → 具体提示；null = 普通可删行。
  ///
  /// 与 Rust `ensure_deletable_details` 同口径：`from_src=5`（退款子单/差额行）
  /// 与含退款的父单不能普通删除；bridge 仍是权威兜底。全选跳过这些行，避免
  /// 一次全选后批量删除被守卫拦下；单行仍可点选做备注/分类等操作，删除前
  /// 给出具体原因并拦下。
  String? _deleteBlockedReason(DetailDto row, RstarStrings s) {
    if (!_isProtectedRefundRow(row)) return null;
    if (row.fromSrc == 5) return s.deleteRefundChildBlocked;
    return s.deleteRefundedParentBlocked;
  }

  /// 批量态可选中的行 id：跳过受退款删除守卫保护的行。
  List<int> _selectableIds() => <int>[
    for (final group in _month?.days ?? const <DayGroupDto>[])
      for (final row in group.rows)
        if (!_isProtectedRefundRow(row)) row.id,
  ];

  /// 进入批量态并选中一笔（长按入口）。
  void _enterBatch(DetailDto detail) {
    setState(() {
      _batch = true;
      _selected
        ..clear()
        ..add(detail.id);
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
    final ids = _selectableIds();
    if (ids.isEmpty) return;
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

  /// 批量删除：弹窗确认（「删除后可在回收站找回」）→ 单事务软删 → 重载。
  ///
  /// F1-04：bridge `softDeleteDetails` 在同一事务内删除全部选中行并重算余额；
  /// 任一笔失败整体回滚，重载后列表仍是删除前的真实数据。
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
      await _reload();
    } catch (e) {
      if (!mounted) return;
      setState(() => _busy = false);
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(content: Text(userError(e, s, fallback: s.msgDeleteFailed))),
        );
      // 可能已删掉其中若干笔：重载以对齐真实数据（选择集在 _reload 里按存活行收敛）
      await _reload();
    }
  }

  /// 批量操作统一收尾：忙碌态 → 执行 → 退出批量并重载；失败提示并重载对齐。
  Future<void> _runBatch(
    Future<void> Function() action, {
    String? successMessage,
  }) async {
    final s = stringsOf(context);
    if (_busy) return;
    final count = _selected.length;
    setState(() => _busy = true);
    try {
      await action();
      if (!mounted) return;
      setState(() {
        _busy = false;
        _batch = false;
        _selected.clear();
      });
      _snack(successMessage ?? s.batchOperationDone(count));
      await _reload();
    } catch (e) {
      if (!mounted) return;
      setState(() => _busy = false);
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(content: Text(userError(e, s, fallback: s.msgSaveFailed))),
        );
      await _reload();
    }
  }

  /// 批量合并（2..N 条同账户/同币种/同类型）。
  Future<void> _batchMerge() async {
    final s = stringsOf(context);
    final ids = _selected.toList();
    if (ids.length < 2 || _busy) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(s.batchMerge),
        content: Text(s.batchMergeHint),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(s.cancel),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(s.batchMerge),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await _runBatch(
      () => mergeDetails(
        input: MergeDetailsInput(ids: Int64List.fromList(ids), remark: ''),
      ),
    );
  }

  /// 批量复制（同账本、新时间 = 当前时刻）。
  Future<void> _batchCopy() async {
    final ids = _selected.toList();
    if (ids.isEmpty || _busy) return;
    await _runBatch(
      () => copyDetails(
        ids: Int64List.fromList(ids),
        nowMs: DateTime.now().millisecondsSinceEpoch,
      ),
    );
  }

  Future<List<BookDto>> _queryBooks() {
    final loader = widget.loadBooks;
    if (loader != null) return loader();
    return listBooks();
  }

  Future<TransferComboExpansionDto> _queryExpandTransferCombos(List<int> ids) {
    final loader = widget.expandTransferCombos;
    if (loader != null) return loader(ids);
    return expandTransferCombos(ids: Int64List.fromList(ids));
  }

  Future<List<MemberDto>> _queryMembers(int bookId) {
    final loader = widget.loadMembers;
    if (loader != null) return loader(bookId);
    return listMembers(bookId: bookId);
  }

  Future<void> _submitBookTransfer(BookTransferInput input, bool move) async {
    final loader = widget.transferToBook;
    if (loader != null) {
      await loader(input, move);
      return;
    }
    if (move) {
      await moveDetailsToBook(input: input);
    } else {
      await copyDetailsToBook(input: input);
    }
  }

  /// 跨账本转移的本地结构预检（基于已加载的 DTO，先挡下必然被拒的行）。
  ///
  /// bridge 仍按 ADR-0075 §6 做权威校验；ADR-0081 后借贷对方按
  /// `counterpartyMemberId` 判断（带对方含已删旧引用即拒），
  /// 无对方且目标账本有 live 成员的情况在选定目标后另行拦截。
  String? _transferPrecheckError(List<DetailDto> rows, RstarStrings s) {
    for (final row in rows) {
      if (row.fromSrc == 5) return s.transferRefund;
      if (row.detailType == 4) return s.transferSystem;
      if (row.refundCents != 0) {
        return row.comboGroupId > 0 ? s.transferComboRefund : s.transferRefund;
      }
      if (row.splitParentId != 0 || row.mergedIntoId != 0) {
        return s.transferSplitMerge;
      }
      if (row.counterpartyMemberId != 0) return s.transferMember;
    }
    return null;
  }

  /// 目标账本选择器行：非人民币目标置灰、不可点，并显示原因。
  Widget _transferTargetTile(
    BuildContext sheetContext,
    BookDto book,
    RstarStrings s,
  ) {
    final enabled = book.currencyId == 0;
    final base = '${s.monthStartDay} ${book.monthStart}';
    final tile = GroupedListTile(
      key: Key('targetBook_${book.id}'),
      icon: Icons.menu_book_outlined,
      title: book.name,
      subtitle: enabled ? base : '$base · ${s.transferTargetNonRmb}',
      onTap: enabled
          ? () => Navigator.of(sheetContext).pop<BookDto>(book)
          : null,
    );
    return enabled ? tile : Opacity(opacity: Tokens.alphaDisabled, child: tile);
  }

  /// 批量复制/迁移到其他账本（ADR-0075：自动建字典、组合整组随迁、照片复制）。
  ///
  /// 只勾选组合部分成员时先调只读 `expand_transfer_combos` 取得准确笔数并确认，
  /// 提交时仍传原始选中 id（bridge 权威展开）。
  Future<void> _batchTransferToBook({required bool move}) async {
    final s = stringsOf(context);
    final ids = _selected.toList();
    if (ids.isEmpty || _busy) return;
    final precheck = _transferPrecheckError(_selectedRows(), s);
    if (precheck != null) {
      _snack(precheck);
      return;
    }
    List<BookDto> allBooks;
    try {
      allBooks = await _queryBooks();
    } catch (e) {
      debugPrint('[list] load books for transfer failed: ${errorText(e)}');
      if (!mounted) return;
      _snack(s.booksLoadFailed);
      return;
    }
    if (!mounted) return;
    final sourceMatches = allBooks.where((b) => b.id == _bookId);
    final sourceCurrencyId = sourceMatches.isEmpty
        ? _bookCurrencyId
        : sourceMatches.first.currencyId;
    if (sourceCurrencyId != 0) {
      _snack(s.transferRmbOnly);
      return;
    }
    // 钻取态可能浏览非当前账本，候选按源账本 id 排除而不是 isCurrent。
    final books = allBooks.where((b) => b.id != _bookId).toList();
    if (books.isEmpty) {
      _snack(s.noOtherBook);
      return;
    }
    final target = await PickerSheet.show<BookDto>(
      context: context,
      title: move ? s.moveToBook : s.copyToBook,
      child: Builder(
        builder: (sheetContext) => ListView(
          shrinkWrap: true,
          children: <Widget>[
            for (final b in books) _transferTargetTile(sheetContext, b, s),
          ],
        ),
      ),
    );
    if (target == null || !mounted) return;
    final selectedRows = _selectedRows();
    // 无对方的借贷迁到有 live 成员的账本会被 Rust 拒（ADR-0081）：先提示。
    final needsCounterparty = selectedRows.any(
      (row) => row.detailType == 3 && row.counterpartyMemberId == 0,
    );
    if (needsCounterparty) {
      List<MemberDto> targetMembers;
      try {
        targetMembers = await _queryMembers(target.id.toInt());
      } catch (e) {
        debugPrint('[list] load target members failed: ${errorText(e)}');
        if (!mounted) return;
        _snack(s.transferFailed);
        return;
      }
      if (!mounted) return;
      if (targetMembers.any((m) => !m.deleted)) {
        _snack(s.transferCounterpartyRequired);
        return;
      }
    }
    final hasCombo = selectedRows.any((row) => row.comboGroupId > 0);
    TransferComboExpansionDto? expansion;
    if (hasCombo) {
      try {
        expansion = await _queryExpandTransferCombos(ids);
      } catch (e) {
        debugPrint('[list] expand transfer combos failed: ${errorText(e)}');
        if (!mounted) return;
        _snack(userError(e, s, fallback: s.transferFailed));
        return;
      }
      if (!mounted) return;
    }
    final total = expansion?.totalCount.toInt() ?? ids.length;
    final groups = expansion?.groups ?? const <TransferComboGroupDto>[];
    var comboMembers = 0;
    for (final group in groups) {
      comboMembers += group.memberCount.toInt();
    }
    final summary = groups.isEmpty
        ? s.transferCountSummary(total)
        : s.transferComboCountSummary(total, groups.length, comboMembers);
    final hint = move
        ? s.moveToBookHint(target.name)
        : s.copyToBookHint(target.name);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(move ? s.moveToBook : s.copyToBook),
        content: Text('$hint\n\n$summary'),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(s.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(move ? s.moveToBook : s.copyToBook),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _busy = true);
    try {
      await _submitBookTransfer(
        BookTransferInput(
          ids: Int64List.fromList(ids),
          targetBookId: target.id,
          nowMs: 0,
        ),
        move,
      );
      if (!mounted) return;
      setState(() {
        _busy = false;
        _batch = false;
        _selected.clear();
      });
      await _reload();
    } catch (e) {
      debugPrint('[list] transfer to book failed: ${errorText(e)}');
      if (!mounted) return;
      setState(() => _busy = false);
      _snack(userError(e, s, fallback: s.transferFailed));
    }
  }

  /// 单笔拆分（弹窗输入两片金额，合计必须等于原单）。
  Future<void> _batchSplit() async {
    final s = stringsOf(context);
    final ids = _selected.toList();
    if (ids.length != 1 || _busy) return;
    DetailDto? source;
    for (final group in _month?.days ?? const <DayGroupDto>[]) {
      for (final row in group.rows) {
        if (row.id == ids.first) source = row;
      }
    }
    if (source == null) return;
    final amounts = await showDialog<List<int>>(
      context: context,
      builder: (_) => _SplitDialog(
        title: s.batchSplit,
        originalCents: source!.amountCents,
        currency: _effectiveCurrency,
        partLabel: s.splitPartAmount,
        cancel: s.cancel,
        save: s.save,
        invalid: s.msgEnterAmount,
      ),
    );
    if (amounts == null || !mounted) return;
    await _runBatch(
      () => splitDetail(
        input: SplitDetailInput(
          detailId: ids.first,
          parts: <SplitPartInput>[
            for (final cents in amounts)
              SplitPartInput(
                amountCents: cents,
                groupId: 0,
                categoryId: 0,
                remark: '',
              ),
          ],
        ),
      ),
    );
  }

  /// 批量改日期（保留每笔原有时分秒；走单事务 `timesMs` 数组契约，B10）。
  Future<void> _batchChangeDate() async {
    final s = stringsOf(context);
    final ids = _selected.toList();
    if (ids.isEmpty || _busy) return;
    final picked = await showDatePicker(
      context: context,
      initialDate: DateTime.now(),
      firstDate: DateTime(2000),
      lastDate: DateTime(2100),
      helpText: s.batchChangeDateKeepTimeHint,
    );
    if (picked == null || !mounted) return;
    final rowById = <int, DetailDto>{
      for (final row in _selectedRows()) row.id: row,
    };
    final times = <int>[
      for (final id in ids)
        _replaceDateKeepLocalTime(picked, rowById[id]?.timeMs ?? 0),
    ];
    await _runBatch(
      () => _submitBatchUpdate(
        BatchUpdateInput(
          ids: Int64List.fromList(ids),
          groupId: 0,
          categoryId: 0,
          accountId: 0,
          timeMs: 0,
          timesMs: Int64List.fromList(times),
        ),
      ),
      successMessage: s.batchChangeDateDone(ids.length),
    );
  }

  /// 替换本地年月日并保留原有本地时分秒（原时间缺失时退回中午 12:00）。
  static int _replaceDateKeepLocalTime(DateTime picked, int oldMs) {
    if (oldMs <= 0) {
      return DateTime(
        picked.year,
        picked.month,
        picked.day,
        12,
      ).millisecondsSinceEpoch;
    }
    final oldLocal = DateTime.fromMillisecondsSinceEpoch(oldMs);
    return DateTime(
      picked.year,
      picked.month,
      picked.day,
      oldLocal.hour,
      oldLocal.minute,
      oldLocal.second,
      oldLocal.millisecond,
    ).millisecondsSinceEpoch;
  }

  /// 当前选中的明细行（来自已过滤的月视图数据）。
  List<DetailDto> _selectedRows() => <DetailDto>[
    for (final group in _month?.days ?? const <DayGroupDto>[])
      for (final row in group.rows)
        if (_selected.contains(row.id)) row,
  ];

  /// 批量改分类/账户前的本地预检：只支持收支，且一批必须同类型。
  ///
  /// 同账本由列表本身（当前账本窗口）与后端 `ensure_detail_refs_in_book` 双重保证；
  /// 这里挡的是转账/借贷（分类决定方向）和收支混选（分类类型会冲突）。
  int? _batchSimpleKind(List<DetailDto> rows) {
    final s = stringsOf(context);
    final types = <int>{for (final row in rows) row.detailType};
    if (types.any((t) => t != 0 && t != 1)) {
      _snack(s.batchSimpleKindsOnly);
      return null;
    }
    if (types.length != 1) {
      _snack(s.batchSameTypeRequired);
      return null;
    }
    return types.first;
  }

  void _snack(String text) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  Future<List<CategoryGroupDto>> _queryGroups(int bookId, int detailType) {
    final loader = widget.loadGroups;
    if (loader != null) return loader(bookId, detailType);
    return listGroups(bookId: bookId, detailType: detailType);
  }

  Future<List<CategoryDto>> _queryCategories(int groupId) {
    final loader = widget.loadCategories;
    if (loader != null) return loader(groupId);
    return listCategoriesByGroup(groupId: groupId);
  }

  Future<List<AccountDto>> _queryAccounts(int bookId) {
    final loader = widget.loadAccounts;
    if (loader != null) return loader(bookId);
    return listAccounts(bookId: bookId);
  }

  Future<void> _submitBatchUpdate(BatchUpdateInput input) {
    final update = widget.updateBatch;
    if (update != null) return update(input);
    return updateDetailsBatch(input: input);
  }

  /// 批量改分类（组 + 二级分类一起改；只能套用与明细同类型的分类）。
  Future<void> _batchChangeCategory() async {
    final s = stringsOf(context);
    final ids = _selected.toList();
    if (ids.isEmpty || _busy) return;
    final kind = _batchSimpleKind(_selectedRows());
    if (kind == null) return;
    List<CategoryGroupDto> groups;
    try {
      groups = await _queryGroups(_bookId, kind);
    } catch (e) {
      if (!mounted) return;
      _snack(userError(e, s, fallback: s.listQueryFailed));
      return;
    }
    if (!mounted) return;
    if (groups.isEmpty) return; // 账本缺分类：由记账页空态入口补齐
    final picked = await showDialog<int>(
      context: context,
      builder: (_) => _BatchCategoryDialog(
        groups: groups,
        loadCategories: _queryCategories,
        strings: s,
      ),
    );
    if (picked == null || !mounted) return;
    await _runBatch(
      () => _submitBatchUpdate(
        BatchUpdateInput(
          ids: Int64List.fromList(ids),
          groupId: 0,
          categoryId: picked,
          accountId: 0,
          timeMs: 0,
        ),
      ),
    );
  }

  /// 批量改账户（只支持收支；转账/借贷有两端，需逐笔改）。
  Future<void> _batchChangeAccount() async {
    final s = stringsOf(context);
    final ids = _selected.toList();
    if (ids.isEmpty || _busy) return;
    if (_batchSimpleKind(_selectedRows()) == null) return;
    List<AccountDto> accounts;
    try {
      accounts = await _queryAccounts(_bookId);
    } catch (e) {
      if (!mounted) return;
      _snack(userError(e, s, fallback: s.listQueryFailed));
      return;
    }
    if (!mounted) return;
    if (accounts.isEmpty) return;
    final picked = await showDialog<int>(
      context: context,
      builder: (dialogContext) => SimpleDialog(
        title: Text(s.batchChangeAccount),
        children: <Widget>[
          for (final account in accounts)
            SimpleDialogOption(
              onPressed: () => Navigator.of(dialogContext).pop(account.id),
              child: Text(account.name),
            ),
        ],
      ),
    );
    if (picked == null || !mounted) return;
    await _runBatch(
      () => _submitBatchUpdate(
        BatchUpdateInput(
          ids: Int64List.fromList(ids),
          groupId: 0,
          categoryId: 0,
          accountId: picked,
          timeMs: 0,
        ),
      ),
    );
  }

  /// 批量覆盖备注（空串清空）。
  Future<void> _batchSetRemark() async {
    final s = stringsOf(context);
    final ids = _selected.toList();
    if (ids.isEmpty || _busy) return;
    final remark = await showDialog<String>(
      context: context,
      builder: (_) => _BatchRemarkDialog(
        title: s.remarkTitle,
        hint: s.remarkHint,
        cancel: s.cancel,
        save: s.save,
      ),
    );
    if (remark == null || !mounted) return;
    await _runBatch(() async {
      final set = widget.setRemark;
      if (set != null) {
        await set(ids, remark);
      } else {
        await setDetailsRemarkBatch(
          ids: Int64List.fromList(ids),
          remark: remark,
        );
      }
    });
  }

  /// 批量加入关联（选择已有分组或新建；弹窗自持控制器避免退场动画崩溃）。
  Future<void> _batchAddToLink() async {
    final s = stringsOf(context);
    final ids = _selected.toList();
    if (ids.isEmpty || _busy) return;
    List<DetailLinkDto> links;
    try {
      links = widget.loadLinks != null
          ? await widget.loadLinks!(_bookId)
          : await listDetailLinks(bookId: _bookId);
    } catch (e) {
      if (mounted) {
        _snack(userError(e, s, fallback: s.batchLinkUpdateFailed));
      }
      return;
    }
    if (!mounted) return;
    final result = await showDialog<({int? selectedId, String newName})>(
      context: context,
      builder: (_) => _BatchAddToLinkDialog(
        links: links,
        selectedCount: ids.length,
        strings: s,
      ),
    );
    if (result == null || !mounted) return;
    if (result.newName.isEmpty && result.selectedId == null) return;
    await _runBatch(() async {
      final linkId = result.newName.isNotEmpty
          ? await createDetailLink(bookId: _bookId, name: result.newName)
          : result.selectedId!;
      await addDetailsToLink(
        linkId: linkId,
        detailIds: Int64List.fromList(ids),
      );
    });
  }

  /// 批量标记 / 取消已核对（只改标记，不影响金额；受 WP-02 写门保护）。
  Future<void> _batchSetChecked(bool checked) async {
    final s = stringsOf(context);
    final ids = _selected.toList();
    if (ids.isEmpty || _busy) return;
    if (!checked) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(s.batchUncheck),
          content: Text(s.batchUncheckConfirm(ids.length)),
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
      );
      if (confirmed != true || !mounted) return;
    }
    await _runBatch(() async {
      final setter = widget.setChecked;
      if (setter != null) {
        await setter(ids, checked);
      } else {
        await setDetailsChecked(
          detailIds: Int64List.fromList(ids),
          checked: checked,
        );
      }
    }, successMessage: checked ? null : s.batchUncheckDone(ids.length));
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
        final override = _overrideCurrency;
        final rootScope = CurrencyScope.maybeOf(context);
        final screen = PopScope(
          canPop: !_batch,
          onPopInvokedWithResult: (didPop, _) {
            if (didPop) return;
            if (_batch) _exitBatch();
          },
          child: Scaffold(
            appBar: AppBar(
              title: Text(_title(s)),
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
            body: ResponsiveBody(child: _body(s, compact: compact)),
          ),
        );
        if (override == null) return screen;
        return CurrencyScope(
          currency: override,
          legacyAuditReadOnly: _overrideLegacyAuditReadOnly,
          currencies: rootScope?.currencies ?? const <int, CurrencyInfo>{},
          catalogReady: rootScope?.catalogReady ?? true,
          catalogFailed: rootScope?.catalogFailed ?? false,
          child: screen,
        );
      },
    );
  }

  /// 顶栏标题：钻取态显示 `明细 · 条件`，普通态只显示「明细」。
  String _title(RstarStrings s) => _drill.title.isEmpty
      ? s.detailsTitle
      : '${s.detailsTitle} · ${_drill.title}';

  /// 常规态顶栏动作：🔍 搜索 + 🗓 月份选择 + 批量管理 IconButton（提权，B10）
  /// + 账户即流水模式下的账户完整动作菜单（B01）。
  List<Widget> _normalActions(RstarStrings s) {
    final account = _drillAccount;
    return <Widget>[
      IconButton(
        icon: const Icon(Icons.search),
        tooltip: s.globalSearch,
        onPressed: _openSearch,
      ),
      if (!_accountAllTime)
        IconButton(
          icon: const Icon(Icons.calendar_month_outlined),
          tooltip: s.monthPickerTitle,
          onPressed: _pickMonth,
        ),
      IconButton(
        key: const Key('listBatchToggle'),
        icon: const Icon(Icons.checklist),
        tooltip: s.batchManage,
        onPressed: () {
          setState(() {
            _batch = true;
            _selected.clear();
          });
        },
      ),
      if (_drill.accountId > 0)
        PopupMenuButton<String>(
          key: const Key('listAccountMenu'),
          tooltip: s.moreActions,
          onSelected: _onAccountMenuSelected,
          itemBuilder: (context) => <PopupMenuEntry<String>>[
            PopupMenuItem<String>(
              value: _accMenuAddEntry,
              child: Text(s.accountAddEntryHere),
            ),
            if (account != null) ...<PopupMenuEntry<String>>[
              PopupMenuItem<String>(
                value: _accMenuEdit,
                child: Text(s.editAccount),
              ),
              PopupMenuItem<String>(
                value: _accMenuReconcile,
                child: Text(s.accountReconcile),
              ),
              if (account.checked)
                PopupMenuItem<String>(
                  value: _accMenuUndoReconcile,
                  child: Text(s.undoReconcile),
                ),
              PopupMenuItem<String>(
                value: _accMenuToggleChecked,
                child: Text(
                  account.checked
                      ? s.accountMarkUnchecked
                      : s.accountMarkChecked,
                ),
              ),
              if (account.kind == kCreditCardKind)
                PopupMenuItem<String>(
                  value: _accMenuAnnualFee,
                  child: Text(s.annualFee),
                ),
            ],
          ],
        ),
    ];
  }

  static const String _accMenuAddEntry = 'addEntry';
  static const String _accMenuEdit = 'edit';
  static const String _accMenuReconcile = 'reconcile';
  static const String _accMenuUndoReconcile = 'undoReconcile';
  static const String _accMenuToggleChecked = 'toggleChecked';
  static const String _accMenuAnnualFee = 'annualFee';

  Future<void> _onAccountMenuSelected(String value) async {
    final account = _drillAccount;
    switch (value) {
      case _accMenuAddEntry:
        await _openCreateWith(
          initialAccountId: account?.id ?? _drill.accountId,
        );
      case _accMenuEdit:
        if (account != null) await _accountEdit(account);
      case _accMenuReconcile:
        if (account != null) await _accountReconcile(account);
      case _accMenuUndoReconcile:
        if (account != null) await _accountUndoReconcile(account);
      case _accMenuToggleChecked:
        if (account != null) {
          await _accountSetChecked(account, !account.checked);
        }
      case _accMenuAnnualFee:
        if (account != null) await _accountAnnualFee(account);
    }
  }

  /// 批量态顶栏动作：全选 / 取消。
  List<Widget> _batchActions(RstarStrings s) {
    final ids = _selectableIds();
    final allSelected = ids.isNotEmpty && ids.every(_selected.contains);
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
          Tokens.s16,
          Tokens.s8,
          Tokens.s16,
          Tokens.s32,
        ),
        children: <Widget>[
          if (_drill.accountId > 0 && !_drill.hasWindow) ...<Widget>[
            _accountWindowToggle(s),
            const SizedBox(height: Tokens.s8),
          ],
          if (_drill.hasWindow)
            _drillBar(s)
          else if (!_accountAllTime)
            _monthBar(s, month),
          const SizedBox(height: Tokens.s12),
          if (_overrideLegacyAuditReadOnly ||
              CurrencyScope.legacyAuditReadOnlyOf(context))
            Padding(
              padding: const EdgeInsets.only(bottom: Tokens.s12),
              child: Text(
                s.currencyNonRmbReadOnly,
                style: TextStyle(
                  fontSize: Tokens.fontCaption,
                  color: Theme.of(context).colorScheme.error,
                ),
              ),
            ),
          _headerCard(s, month),
          const SizedBox(height: Tokens.s12),
          if (month.days.isEmpty)
            AppCard(
              padding: const EdgeInsets.symmetric(vertical: Tokens.s32),
              child: EmptyState(
                message: _drill.isActive
                    ? s.emptyFilteredDetails
                    : s.emptyMonthDetails,
                action: _drill.isActive
                    ? TextButton(
                        onPressed: _clearDrill,
                        child: Text(s.clearConditions),
                      )
                    : null,
              ),
            )
          else if (_sort == DetailSort.amount) ...<Widget>[
            Padding(
              padding: const EdgeInsets.only(bottom: Tokens.s8),
              child: Text(
                s.detailSortAmountFlatHint,
                style: TextStyle(
                  fontSize: Tokens.fontCaption,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ),
            _flatAmountCard(month, compact: compact),
          ] else
            for (final group in month.days) ...<Widget>[
              _dayCard(group, s, compact: compact),
              // 紧凑样式组间距也收一档（12 → 8）。
              SizedBox(height: compact ? Tokens.s8 : Tokens.s12),
            ],
          // 底部留白：正常态避开 FAB（56）+ 边距；批量态无 FAB，只留边距。
          SizedBox(height: _batch ? Tokens.s16 : Tokens.fabSize + Tokens.s16),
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
        Flexible(
          child: InkWell(
            onTap: _pickMonth,
            borderRadius: Tokens.br8,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: Tokens.touchTarget),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: Tokens.s8,
                  vertical: Tokens.s4,
                ),
                child: FittedBox(
                  fit: BoxFit.scaleDown,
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

  /// 钻取态期间条：显式窗口范围 + 「清除条件」（窗口由来源固定，不按月切换）。
  Widget _drillBar(RstarStrings s) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Row(
      children: <Widget>[
        const SizedBox(width: Tokens.s8),
        Icon(
          Icons.filter_alt_outlined,
          size: Tokens.iconSm,
          color: scheme.primary,
        ),
        const SizedBox(width: Tokens.s8),
        Expanded(
          child: Text(
            '${_ymd(_drill.startMs)} – ${_ymd(_drill.endMs - 1)}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.titleMedium,
          ),
        ),
        TextButton(
          onPressed: _clearDrill,
          style: TextButton.styleFrom(
            minimumSize: const Size(0, Tokens.touchTarget),
            padding: const EdgeInsets.symmetric(horizontal: Tokens.s12),
          ),
          child: Text(s.clearConditions),
        ),
      ],
    );
  }

  /// 毫秒 UTC → 本地 `YYYY-MM-DD`。
  String _ymd(int ms) {
    final t = DateTime.fromMillisecondsSinceEpoch(ms);
    return '${t.year}-${two(t.month)}-${two(t.day)}';
  }

  /// Header 卡：三列统计（收入 / 支出 / 结余，按过滤后的完整窗口记录重算）。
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
                  label: s.summaryIncome,
                  valueCents: month.incomeCents,
                  kind: MoneyKind.income,
                ),
              ),
              Expanded(
                child: StatTile(
                  label: s.summaryExpense,
                  valueCents: month.expenseCents,
                  kind: MoneyKind.expense,
                ),
              ),
              Expanded(
                child: StatTile(
                  label: s.summaryBalance,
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
        minimumSize: const Size(Tokens.touchTarget, Tokens.touchTarget),
        padding: const EdgeInsets.symmetric(horizontal: Tokens.s8),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
      child: FittedBox(
        fit: BoxFit.scaleDown,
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
      ),
    );
  }

  /// 当前查看账本的有效显示币种（钻取目标书覆盖优先，否则读根作用域）。
  CurrencyInfo? get _effectiveCurrency =>
      _overrideCurrency ?? CurrencyScope.maybeCurrencyOf(context);

  /// 单个日分组卡（日期头 + 当日明细行；日期头点击回到本月顶部不做跳转）。
  ///
  /// [compact] 为 true 时交给 [DayGroupCard] 的紧凑样式（无卡片、无当日合计、行高降一档），
  /// 行本身仍复用 [DetailListRow]（与全局搜索页同一套渲染）。
  ///
  /// 金额槽宽按本组全部行一次算出后，组内所有明细行共用同一个 `A`。
  Widget _dayCard(DayGroupDto group, RstarStrings s, {required bool compact}) {
    final rows = _sortedRows(group);
    final currency = _effectiveCurrency ?? CurrencyInfo.cny;
    return AmountColumnLayout(
      horizontalPadding: Tokens.s16 * 2,
      leadingFixed: _batch
          ? Tokens.touchTarget + Tokens.s12
          : Tokens.avatarMd + Tokens.s12,
      trailingSlotWidth: 0,
      amountStrings: <String>[
        for (final detail in rows) _detailAmountSample(detail, currency),
      ],
      currency: currency,
      amountStyle: amountColumnBodyStyle(context),
      builder:
          (
            BuildContext context,
            double amountColumnWidth,
            double rowContentWidth,
          ) => DayGroupCard(
            dateLabel:
                '${dayHeaderText(group.month, group.day)} '
                '${s.weekday(group.weekdayIndex)}',
            incomeCents: group.incomeCents,
            expenseCents: group.expenseCents,
            compact: compact,
            children: <Widget>[
              for (final detail in rows)
                _detailListRow(
                  detail,
                  compact,
                  amountColumnWidth: amountColumnWidth,
                ),
            ],
          ),
    );
  }

  /// 单行金额采样文本：与 [DetailListRow] 内 [DetailRow]/[MoneyText] 同口径。
  String _detailAmountSample(DetailDto detail, CurrencyInfo currency) {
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

  /// 账户即流水窗口切换：本月（默认） / 全部。
  Widget _accountWindowToggle(RstarStrings s) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: <Widget>[
        ChoiceChip(
          key: const Key('accountScopeMonth'),
          label: Text(s.dateThisMonth),
          selected: !_accountAllTime,
          showCheckmark: false,
          onSelected: (selected) {
            if (!selected || !_accountAllTime) return;
            _exitBatch();
            setState(() => _accountAllTime = false);
            _reload();
          },
        ),
        const SizedBox(width: Tokens.s8),
        ChoiceChip(
          key: const Key('accountScopeAll'),
          label: Text(s.exportRangeAll),
          selected: _accountAllTime,
          showCheckmark: false,
          onSelected: (selected) {
            if (!selected || _accountAllTime) return;
            _exitBatch();
            setState(() => _accountAllTime = true);
            _reload();
          },
        ),
      ],
    );
  }

  /// 当前窗口全量扁平大额降序卡片（B06；行内显示 MM-dd HH:mm）。
  ///
  /// 全量行共用同一个金额槽宽 `A`（按本卡片全部行一次算出）。
  Widget _flatAmountCard(MonthDetailDto month, {required bool compact}) {
    final rows = _flatAmountRows(month);
    final currency = _effectiveCurrency ?? CurrencyInfo.cny;
    return AmountColumnLayout(
      horizontalPadding: Tokens.s16 * 2,
      leadingFixed: _batch
          ? Tokens.touchTarget + Tokens.s12
          : Tokens.avatarMd + Tokens.s12,
      trailingSlotWidth: 0,
      amountStrings: <String>[
        for (final detail in rows) _detailAmountSample(detail, currency),
      ],
      currency: currency,
      amountStyle: amountColumnBodyStyle(context),
      builder:
          (
            BuildContext context,
            double amountColumnWidth,
            double rowContentWidth,
          ) {
            final children = <Widget>[
              for (var i = 0; i < rows.length; i++) ...<Widget>[
                if (i > 0)
                  Divider(
                    height: Tokens.dividerThickness,
                    thickness: Tokens.dividerThickness,
                    indent: Tokens.s16,
                    endIndent: Tokens.s16,
                    color: Tokens.hairlineOf(context),
                  ),
                _detailListRow(
                  rows[i],
                  compact,
                  showDateInTime: true,
                  amountColumnWidth: amountColumnWidth,
                ),
              ],
            ];
            if (compact) {
              return Column(children: children);
            }
            return AppCard(
              padding: EdgeInsets.zero,
              child: Column(children: children),
            );
          },
    );
  }

  List<DetailDto> _flatAmountRows(MonthDetailDto month) {
    final rows = <DetailDto>[for (final group in month.days) ...group.rows];
    rows.sort((a, b) {
      final byAmount = b.amountCents.compareTo(a.amountCents);
      if (byAmount != 0) return byAmount;
      final byTime = b.timeMs.compareTo(a.timeMs);
      return byTime != 0 ? byTime : b.id.compareTo(a.id);
    });
    return rows;
  }

  /// 单行明细：解析图片路径放在 build 函数体内，避免构造期整月同步解析。
  Widget _detailListRow(
    DetailDto detail,
    bool compact, {
    required double amountColumnWidth,
    bool showDateInTime = false,
  }) {
    final photos = parsePhotoPaths(detail.imgJson);
    return DetailListRow(
      detail: detail,
      styles: _catStyles,
      selectable: _batch,
      selected: _selected.contains(detail.id),
      onSelectChanged: () => _toggleSelected(detail.id),
      onTap: _batch
          ? () => _toggleSelected(detail.id)
          : detailEditable(detail.detailType)
          ? () => _openCreate(detail.id)
          : null,
      onLongPress: _batch ? null : () => _enterBatch(detail),
      onComboTap: !_batch && detail.comboGroupId > 0
          ? () => _openComboGroup(detail)
          : null,
      photos: _batch ? null : photos,
      onPhotoTap: _batch || photos.isEmpty
          ? null
          : (index) => _openPhotoViewer(detail, photos, index),
      compact: compact,
      drillAccountId: _drill.accountId,
      showDateInTime: showDateInTime,
      amountColumnWidth: amountColumnWidth,
    );
  }

  Future<void> _openPhotoViewer(
    DetailDto detail,
    List<String> photos,
    int index,
  ) async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (context) => PhotoViewerPage(
          detailId: detail.id.toInt(),
          bookId: _bookId,
          photos: photos,
          initialIndex: index,
        ),
      ),
    );
    // 查看器可增删排序，返回后刷新缩略图与张数。
    if (mounted) await _reload();
  }

  /// 分组内行排序（时间倒序 / 金额从大到小；同值按 id 倒序，翻页/重绘稳定）。
  List<DetailDto> _sortedRows(DayGroupDto group) {
    final rows = List<DetailDto>.of(group.rows);
    switch (_sort) {
      case DetailSort.time:
        rows.sort((a, b) {
          final byTime = b.timeMs.compareTo(a.timeMs);
          return byTime != 0 ? byTime : b.id.compareTo(a.id);
        });
      case DetailSort.amount:
        rows.sort((a, b) {
          final byAmount = b.amountCents.compareTo(a.amountCents);
          if (byAmount != 0) return byAmount;
          final byTime = b.timeMs.compareTo(a.timeMs);
          return byTime != 0 ? byTime : b.id.compareTo(a.id);
        });
    }
    return rows;
  }

  /// 批量摘要：只统计计入收支的行（支出/收入按扣除退款后的净额），转账不混入。
  ({int income, int expense, int net}) _batchSummary() {
    var income = 0;
    var expense = 0;
    for (final row in _selectedRows()) {
      if (!row.countsInRegularStats) continue;
      final contribution = row.amountCents - row.refundCents;
      if (row.detailType == 0) {
        expense += contribution;
      } else if (row.detailType == 1) {
        income += contribution;
      }
    }
    return (income: income, expense: expense, net: income - expense);
  }

  /// 带正负号的金额纯数值（0 保持零值，与 [MoneyText] 的显示约定一致）。
  String _formatSignedMoney(int cents, CurrencyInfo? currency) =>
      moneyNumberTextOf(cents, currency: currency, signed: true);

  /// 净额金额数值（负数带 `-`，非负不带 `+`）。
  String _formatNetMoney(int cents, CurrencyInfo? currency) =>
      moneyNumberTextOf(cents, currency: currency);

  /// 底栏摘要：`已选 N 笔 · 收入 +x.xx · 支出 -y.yy · 净额 z.zz`；空选只显示笔数。
  Widget _batchSummaryText(RstarStrings s) {
    final scheme = Theme.of(context).colorScheme;
    final currency = _effectiveCurrency;
    final base = TextStyle(
      fontSize: Tokens.fontLabel,
      color: scheme.onSurfaceVariant,
    );
    final List<InlineSpan> spans;
    if (_selected.isEmpty) {
      spans = <InlineSpan>[TextSpan(text: s.selectedSummary(0))];
    } else {
      final summary = _batchSummary();
      spans = <InlineSpan>[
        TextSpan(text: '${s.selectedSummary(_selected.length)} · '),
        TextSpan(text: '${s.summaryIncome} '),
        TextSpan(
          text: _formatSignedMoney(summary.income, currency),
          style: TextStyle(
            color: Tokens.incomeOf(context),
            fontWeight: FontWeight.w600,
          ),
        ),
        const TextSpan(text: ' · '),
        TextSpan(text: '${s.summaryExpense} '),
        TextSpan(
          text: _formatSignedMoney(-summary.expense, currency),
          style: TextStyle(
            color: Tokens.expenseOf(context),
            fontWeight: FontWeight.w600,
          ),
        ),
        const TextSpan(text: ' · '),
        TextSpan(text: '${s.summaryNet} '),
        TextSpan(
          text: _formatNetMoney(summary.net, currency),
          style: const TextStyle(fontWeight: FontWeight.w600),
        ),
      ];
    }
    return Text.rich(
      key: const Key('batchSummary'),
      TextSpan(style: base, children: spans),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    );
  }

  /// 批量底栏：左侧摘要（已选 N 笔 · 收入 · 支出 · 净额）+ 删除 + 更多。
  ///
  /// 删除保留独立确认流程，不并进 `_runBatch`；其余批量动作都收进「更多」弹层，
  /// 避免窄屏底栏被一排图标挤爆。
  Widget _batchBar(RstarStrings s) {
    final scheme = Theme.of(context).colorScheme;
    return Material(
      key: const Key('batchBar'),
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
              Expanded(child: _batchSummaryText(s)),
              const SizedBox(width: Tokens.s8),
              IconButton(
                key: const Key('batchDelete'),
                tooltip: s.delete,
                style: IconButton.styleFrom(foregroundColor: scheme.error),
                icon: const Icon(Icons.delete_outline, size: Tokens.iconMd),
                onPressed: _selected.isEmpty || _busy ? null : _deleteSelected,
              ),
              IconButton(
                key: const Key('batchMore'),
                tooltip: s.batchMoreTooltip,
                icon: const Icon(Icons.more_horiz, size: Tokens.iconMd),
                onPressed: _selected.isEmpty || _busy ? null : _openBatchMore,
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 「更多」底部弹层：全部 12 个批量动作分组呈现，禁用项显示原因。
  Future<void> _openBatchMore() async {
    final s = stringsOf(context);
    if (_selected.isEmpty || _busy) return;
    final selectedCount = _selected.length;
    final action = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (sheetContext) {
        final theme = Theme.of(sheetContext);
        final scheme = theme.colorScheme;
        final media = MediaQuery.of(sheetContext);
        final baseEnabled = selectedCount > 0 && !_busy;
        final mergeEnabled = baseEnabled && selectedCount >= 2;
        final splitEnabled = baseEnabled && selectedCount == 1;
        Widget groupTitle(String title) => Padding(
          padding: const EdgeInsets.fromLTRB(
            Tokens.s16,
            Tokens.s16,
            Tokens.s16,
            Tokens.s8,
          ),
          child: Text(
            title,
            style: TextStyle(
              fontSize: Tokens.fontLabel,
              fontWeight: FontWeight.w600,
              color: scheme.onSurfaceVariant,
            ),
          ),
        );
        return ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: media.size.height * Tokens.sheetMaxHeightRatio,
          ),
          child: SingleChildScrollView(
            padding: const EdgeInsets.only(bottom: Tokens.s16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    Tokens.s16,
                    0,
                    Tokens.s16,
                    Tokens.s8,
                  ),
                  child: Text(
                    s.batchActionsTitle,
                    style: theme.textTheme.titleMedium,
                  ),
                ),
                groupTitle(s.batchGroupEdit),
                _batchSheetAction(
                  sheetContext,
                  action: 'setRemark',
                  icon: Icons.edit_note,
                  title: s.batchSetRemark,
                  enabled: baseEnabled,
                ),
                _batchSheetAction(
                  sheetContext,
                  action: 'addToLink',
                  icon: Icons.link,
                  title: s.batchLink,
                  enabled: baseEnabled,
                ),
                _batchSheetAction(
                  sheetContext,
                  action: 'check',
                  icon: Icons.check_circle_outline,
                  title: s.batchCheck,
                  enabled: baseEnabled,
                ),
                _batchSheetAction(
                  sheetContext,
                  action: 'uncheck',
                  icon: Icons.radio_button_unchecked,
                  title: s.batchUncheck,
                  enabled: baseEnabled,
                ),
                _batchSheetAction(
                  sheetContext,
                  action: 'date',
                  icon: Icons.event_outlined,
                  title: s.batchChangeDate,
                  enabled: baseEnabled,
                ),
                _batchSheetAction(
                  sheetContext,
                  action: 'category',
                  icon: Icons.category_outlined,
                  title: s.batchChangeCategory,
                  enabled: baseEnabled,
                ),
                _batchSheetAction(
                  sheetContext,
                  action: 'account',
                  icon: Icons.account_balance_wallet_outlined,
                  title: s.batchChangeAccount,
                  enabled: baseEnabled,
                ),
                groupTitle(s.batchGroupStructure),
                _batchSheetAction(
                  sheetContext,
                  action: 'merge',
                  icon: Icons.merge_type,
                  title: s.batchMerge,
                  enabled: mergeEnabled,
                  disabledReason: s.batchMergeNeedsTwo,
                ),
                _batchSheetAction(
                  sheetContext,
                  action: 'copy',
                  icon: Icons.copy_outlined,
                  title: s.batchCopy,
                  enabled: baseEnabled,
                ),
                _batchSheetAction(
                  sheetContext,
                  action: 'split',
                  icon: Icons.call_split,
                  title: s.batchSplit,
                  enabled: splitEnabled,
                  disabledReason: s.batchSplitNeedsOne,
                ),
                groupTitle(s.batchGroupBooks),
                _batchSheetAction(
                  sheetContext,
                  action: 'copyBook',
                  icon: Icons.copy_all_outlined,
                  title: s.copyToBook,
                  enabled: baseEnabled,
                ),
                _batchSheetAction(
                  sheetContext,
                  action: 'moveBook',
                  icon: Icons.drive_file_move_outline,
                  title: s.moveToBook,
                  enabled: baseEnabled,
                ),
              ],
            ),
          ),
        );
      },
    );
    if (!mounted || action == null) return;
    await _dispatchBatchAction(action);
  }

  /// 弹层关闭后在页面上下文分发到现有批量 handler（避免使用已卸载的 sheet context）。
  Future<void> _dispatchBatchAction(String action) async {
    switch (action) {
      case 'setRemark':
        await _batchSetRemark();
      case 'addToLink':
        await _batchAddToLink();
      case 'check':
        await _batchSetChecked(true);
      case 'uncheck':
        await _batchSetChecked(false);
      case 'date':
        await _batchChangeDate();
      case 'category':
        await _batchChangeCategory();
      case 'account':
        await _batchChangeAccount();
      case 'merge':
        await _batchMerge();
      case 'copy':
        await _batchCopy();
      case 'split':
        await _batchSplit();
      case 'copyBook':
        await _batchTransferToBook(move: false);
      case 'moveBook':
        await _batchTransferToBook(move: true);
    }
  }

  /// 弹层内单个动作行：禁用时降低透明度、去掉 onTap 并显示原因。
  Widget _batchSheetAction(
    BuildContext sheetContext, {
    required String action,
    required IconData icon,
    required String title,
    required bool enabled,
    String? disabledReason,
  }) {
    final tile = GroupedListTile(
      key: Key('batchAction_$action'),
      icon: icon,
      title: title,
      subtitle: enabled ? null : disabledReason,
      onTap: enabled ? () => Navigator.of(sheetContext).pop(action) : null,
    );
    return enabled ? tile : Opacity(opacity: Tokens.alphaDisabled, child: tile);
  }
}

/// 批量备注对话框：自持控制器，避免路由退出动画期间使用已 dispose 的控制器。
class _BatchRemarkDialog extends StatefulWidget {
  const _BatchRemarkDialog({
    required this.title,
    required this.hint,
    required this.cancel,
    required this.save,
  });

  final String title;
  final String hint;
  final String cancel;
  final String save;

  @override
  State<_BatchRemarkDialog> createState() => _BatchRemarkDialogState();
}

class _BatchRemarkDialogState extends State<_BatchRemarkDialog> {
  final TextEditingController _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.title),
      content: TextField(
        controller: _controller,
        autofocus: true,
        maxLines: 3,
        decoration: InputDecoration(hintText: widget.hint),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(widget.cancel),
        ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(_controller.text),
          child: Text(widget.save),
        ),
      ],
    );
  }
}

/// 批量改分类对话框：先选一级组，再选二级分类。
class _BatchCategoryDialog extends StatefulWidget {
  const _BatchCategoryDialog({
    required this.groups,
    required this.loadCategories,
    required this.strings,
  });

  final List<CategoryGroupDto> groups;
  final BatchCategoryLoader loadCategories;
  final RstarStrings strings;

  @override
  State<_BatchCategoryDialog> createState() => _BatchCategoryDialogState();
}

class _BatchCategoryDialogState extends State<_BatchCategoryDialog> {
  int? _groupId;
  int? _categoryId;
  List<CategoryDto> _categories = const <CategoryDto>[];
  bool _loading = false;

  Future<void> _selectGroup(CategoryGroupDto group) async {
    setState(() {
      _groupId = group.id;
      _categoryId = null;
      _categories = const <CategoryDto>[];
      _loading = true;
    });
    try {
      final cats = await widget.loadCategories(group.id);
      if (!mounted || _groupId != group.id) return;
      setState(() {
        _categories = cats;
        _loading = false;
        // 组内只有一个分类时直接选中，少一次点击。
        if (cats.length == 1) _categoryId = cats.first.id;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.strings;
    return AlertDialog(
      title: Text(s.batchChangeCategory),
      content: SizedBox(
        width: double.maxFinite,
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Wrap(
                spacing: Tokens.s8,
                runSpacing: Tokens.s8,
                children: <Widget>[
                  for (final group in widget.groups)
                    FilterChip(
                      label: Text(group.name),
                      showCheckmark: false,
                      selected: _groupId == group.id,
                      onSelected: (_) => _selectGroup(group),
                    ),
                ],
              ),
              if (_loading)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: Tokens.s12),
                  child: LinearProgressIndicator(),
                ),
              if (!_loading && _groupId != null && _categories.isEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: Tokens.s12),
                  child: Text(s.noCategoriesYet),
                ),
              if (_categories.isNotEmpty) ...<Widget>[
                const SizedBox(height: Tokens.s12),
                Wrap(
                  spacing: Tokens.s8,
                  runSpacing: Tokens.s8,
                  children: <Widget>[
                    for (final category in _categories)
                      ChoiceChip(
                        label: Text(category.name),
                        showCheckmark: false,
                        selected: _categoryId == category.id,
                        onSelected: (_) =>
                            setState(() => _categoryId = category.id),
                      ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(s.cancel),
        ),
        TextButton(
          onPressed: _categoryId == null
              ? null
              : () => Navigator.of(context).pop(_categoryId),
          child: Text(s.save),
        ),
      ],
    );
  }
}

class _SplitDialog extends StatefulWidget {
  const _SplitDialog({
    required this.title,
    required this.originalCents,
    this.currency,
    required this.partLabel,
    required this.cancel,
    required this.save,
    required this.invalid,
  });

  final String title;
  final int originalCents;
  final CurrencyInfo? currency;
  final String Function(int index) partLabel;
  final String cancel;
  final String save;
  final String invalid;

  @override
  State<_SplitDialog> createState() => _SplitDialogState();
}

class _SplitDialogState extends State<_SplitDialog> {
  final TextEditingController _a = TextEditingController();
  final TextEditingController _b = TextEditingController();
  String? _error;
  bool _prefilled = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_prefilled) return;
    _prefilled = true;
    final currency = _effectiveCurrency;
    final shares = splitEvenlyCents(
      widget.originalCents,
      2,
      decimals: currency?.decimals ?? 2,
    );
    _a.text = moneyInputTextOf(shares[0], currency: currency);
    _b.text = moneyInputTextOf(shares[1], currency: currency);
  }

  @override
  void dispose() {
    _a.dispose();
    _b.dispose();
    super.dispose();
  }

  CurrencyInfo? get _effectiveCurrency =>
      widget.currency ?? CurrencyScope.maybeCurrencyOf(context);

  int get _decimals => _effectiveCurrency?.decimals ?? 2;

  int? _cents(String raw) {
    final text = raw.trim();
    if (text.isEmpty) return null;
    return tryParseAmountText(text, decimals: _decimals);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.title),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          TextField(
            controller: _a,
            keyboardType: TextInputType.numberWithOptions(
              decimal: _decimals == 2,
            ),
            decoration: InputDecoration(labelText: widget.partLabel(1)),
            onChanged: (_) => setState(() => _error = null),
          ),
          TextField(
            controller: _b,
            keyboardType: TextInputType.numberWithOptions(
              decimal: _decimals == 2,
            ),
            decoration: InputDecoration(labelText: widget.partLabel(2)),
            onChanged: (_) => setState(() => _error = null),
          ),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.only(top: Tokens.s8),
              child: Text(
                _error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ),
        ],
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(widget.cancel),
        ),
        TextButton(
          onPressed: () {
            final a = _cents(_a.text);
            final b = _cents(_b.text);
            if (a == null ||
                b == null ||
                a <= 0 ||
                b <= 0 ||
                a + b != widget.originalCents) {
              setState(() => _error = widget.invalid);
              return;
            }
            Navigator.of(context).pop(<int>[a, b]);
          },
          child: Text(widget.save),
        ),
      ],
    );
  }
}

/// 批量加入关联对话框：自持控制器避免路由退出动画期间访问已释放对象。
class _BatchAddToLinkDialog extends StatefulWidget {
  const _BatchAddToLinkDialog({
    required this.links,
    required this.selectedCount,
    required this.strings,
  });

  final List<DetailLinkDto> links;
  final int selectedCount;
  final RstarStrings strings;

  @override
  State<_BatchAddToLinkDialog> createState() => _BatchAddToLinkDialogState();
}

class _BatchAddToLinkDialogState extends State<_BatchAddToLinkDialog> {
  final TextEditingController _name = TextEditingController();
  int? _selected;

  @override
  void initState() {
    super.initState();
    _selected = widget.links.isEmpty ? null : widget.links.first.id.toInt();
  }

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.strings;
    return AlertDialog(
      title: Text(s.linkTitle),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Align(
              alignment: Alignment.centerLeft,
              child: Text(
                s.batchLinkHint(widget.selectedCount),
                key: const Key('batchLinkHint'),
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ),
            const SizedBox(height: Tokens.s12),
            if (widget.links.isEmpty)
              Align(alignment: Alignment.centerLeft, child: Text(s.noLinks))
            else
              for (final link in widget.links)
                RadioListTile<int>(
                  dense: true,
                  value: link.id.toInt(),
                  // ignore: deprecated_member_use
                  groupValue: _selected,
                  // ignore: deprecated_member_use
                  onChanged: (value) => setState(() {
                    _selected = value;
                    _name.clear();
                  }),
                  title: Text(link.name),
                  subtitle: Text('${link.detailCount}'),
                ),
            const SizedBox(height: Tokens.s8),
            TextField(
              controller: _name,
              decoration: InputDecoration(labelText: s.newLink),
              onChanged: (value) {
                if (value.trim().isNotEmpty) {
                  setState(() => _selected = null);
                }
              },
            ),
          ],
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(s.cancel),
        ),
        TextButton(
          onPressed: () =>
              Navigator.of(context)
                  .pop((selectedId: _selected, newName: _name.text.trim())),
          child: Text(s.save),
        ),
      ],
    );
  }
}

/// 明细行（明细列表 / 全局搜索共用）：分类圆标 + 主副文本 + 固定金额槽 + 状态标记。
///
/// - 第一行：分类名；
/// - 第二行：`HH:mm · 账户 · 备注`（账户在备注之前；空项省略）；
/// - 右列：固定金额槽（只承载金额/掩码，右对齐；不再放账户名）；
/// - 副行动作 `metaActions`：组合入口（`onComboTap != null` 时 48×48dp 可点）与
///   周期生成图标（16dp、不可点）；
/// - 状态标记（待报销/已报销/退款/不计入收支）与只读组合标签 `s.comboAccount`
///   （仅在 `comboGroupId > 0 && onComboTap == null` 时保留，避免与可点组合按钮重复）；
/// - [selectable] 为 true 时行首只放 48×48 Checkbox（隐藏分类头像，前导 48+12=60dp）；
/// - [amountColumnWidth] 为 null 时走 [DetailRow] legacy 48% 兼容布局（仅直接构造/测试）；
///   生产调用必须传非空（由调用契约测试锁定）；
/// - [compact] 为 true 时行高降一档（明细页「紧凑」样式；搜索页默认卡片样式不变）。
class DetailListRow extends StatelessWidget {
  /// 创建明细行。
  const DetailListRow({
    super.key,
    required this.detail,
    this.styles = const <int, CategoryStyle>{},
    this.selectable = false,
    this.selected = false,
    this.onSelectChanged,
    this.onTap,
    this.onLongPress,
    this.onComboTap,
    this.photos,
    this.onPhotoTap,
    this.compact = false,
    this.drillAccountId = 0,
    this.showDateInTime = false,
    this.amountColumnWidth,
  });

  /// 明细数据（bridge DTO，金额为分、时间为毫秒 UTC）。
  final DetailDto detail;

  /// 分类样式（F3-04；空 = 按分类名/id 兜底）。
  final Map<int, CategoryStyle> styles;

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

  /// 组合标记点击（查看整组；null = 非组合或批量态）。
  final VoidCallback? onComboTap;

  /// 行下方外显的图片相对键；null = 由 [detail.imgJson] 解析，空列表 = 不占位。
  ///
  /// 批量态一律不渲染缩略条（勾选框占宽且点按语义是选中）。
  final List<String>? photos;

  /// 点按缩略图回调（下标对应 [photos]）。
  final ValueChanged<int>? onPhotoTap;

  /// 紧凑行（「明细列表样式 = 紧凑」时为 true；影响行高与缩略图尺寸）。
  final bool compact;

  /// 当前账户钻取 id（>0 且命中转账目标腿时标示转入方向，A04）。
  final int drillAccountId;

  /// 是否在行内时间列显示日期 `MM-dd HH:mm`（全量扁平金额排序模式，B06）。
  final bool showDateInTime;

  /// 金额列固定槽宽；null = legacy 48% 兼容布局（直接构造/测试），生产调用必传非空。
  final double? amountColumnWidth;

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final scheme = Theme.of(context).colorScheme;
    final kind = switch (detail.sign) {
      '-' => MoneyKind.expense,
      '+' => MoneyKind.income,
      _ => MoneyKind.neutral,
    };

    // 第二行：时间 · 账户 · 备注（账户在备注之前，长备注不挤掉账户名）。
    final meta = <String>[
      showDateInTime ? localMmddHhmm(detail.timeMs) : localHhmm(detail.timeMs),
    ];
    if (detail.accountName.isNotEmpty) meta.add(accountText(detail));
    if (detail.remark.isNotEmpty) meta.add(detail.remark);

    // 转账转入目标腿方向提示（A04 / B01）。
    final isIncomingTransferLeg =
        drillAccountId > 0 &&
        detail.detailType == 2 &&
        detail.targetAccountId == drillAccountId &&
        detail.accountId != drillAccountId;

    // 状态标记（原版 tv_bx / tv_refund / tv_include）；只读组合标签仅在
    // 没有可点组合按钮（批量态 / 搜索页 onComboTap==null）时保留。
    final marks = <String>[
      if (isIncomingTransferLeg) s.transferIncomingLeg,
      if (detail.bxState == 1) s.bxPending,
      if (detail.bxState == 2) s.bxDone,
      if (detail.refundCents > 0) s.markRefund,
      if (detail.comboGroupId > 0 && onComboTap == null) s.comboAccount,
      if (!detail.includeInBudget) s.markExcludeBudget,
    ];

    final colorId = detail.categoryId != 0 ? detail.categoryId : detail.groupId;
    final style = styles[detail.categoryId.toInt()];
    final Widget avatar;
    if (selectable) {
      // 批量态：行首只放 48×48 Checkbox，不显示分类头像（前导 48+12=60dp）。
      avatar = SizedBox(
        width: Tokens.touchTarget,
        height: Tokens.touchTarget,
        child: Checkbox(
          value: selected,
          onChanged: onSelectChanged == null ? null : (_) => onSelectChanged!(),
        ),
      );
    } else {
      avatar = CategoryAvatar(
        icon: categoryIconOf(style, detail.categoryName),
        color: style?.color ?? Tokens.categoryColor(colorId),
        size: Tokens.avatarMd,
      );
    }

    final photoPaths = selectable
        ? const <String>[]
        : (photos ?? parsePhotoPaths(detail.imgJson));

    Widget row = DetailRow(
      avatar: avatar,
      title: detail.categoryName.isEmpty
          ? s.uncategorized
          : detail.categoryName,
      subtitle: meta.join(' · '),
      tags: const <String>[],
      marks: marks,
      metaActions: _metaActions(s, scheme),
      amountCents: detail.amountCents,
      amountKind: kind,
      signed: kind != MoneyKind.neutral,
      detail: detail,
      amountColumnWidth: amountColumnWidth,
      trailingSlotWidth: 0,
      // 原版 img_mask：不计入收支的明细整行置灰（借贷/系统行只靠 onTap=null 不可点）
      enabled: detail.includeInBudget,
      dense: compact,
      photos: photoPaths,
      compact: compact,
      onPhotoTap: selectable ? null : onPhotoTap,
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

  /// 副行动作：组合入口（仅 [onComboTap] 非空时渲染，48×48dp 热区、语义标签
  /// `s.comboAccountTitle`）与周期生成图标（[detail.fromSrc] == 3，16dp 不可点）。
  List<Widget> _metaActions(RstarStrings s, ColorScheme scheme) {
    return <Widget>[
      if (onComboTap != null)
        Tooltip(
          message: s.comboAccountTitle,
          child: Semantics(
            button: true,
            label: s.comboAccountTitle,
            child: SizedBox(
              width: Tokens.touchTarget,
              height: Tokens.touchTarget,
              child: InkWell(
                onTap: onComboTap,
                borderRadius: Tokens.brFull,
                child: Center(
                  child: Icon(
                    Icons.account_tree_outlined,
                    size: Tokens.iconSm,
                    color: scheme.primary,
                  ),
                ),
              ),
            ),
          ),
        ),
      if (detail.fromSrc == 3)
        Tooltip(
          message: s.markCycle,
          child: Semantics(
            label: s.markCycle,
            child: SizedBox(
              width: Tokens.iconSm,
              child: Center(
                child: Icon(
                  Icons.autorenew,
                  size: Tokens.iconSm,
                  color: scheme.primary,
                ),
              ),
            ),
          ),
        ),
    ];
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
                tooltip: stringsOf(context).prevPeriod,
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
                tooltip: stringsOf(context).nextPeriod,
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
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(
                          minHeight: Tokens.touchTarget,
                        ),
                        child: _MonthCell(
                          label: two(m),
                          selected:
                              _year == widget.initialYear &&
                              m == widget.initialMonth,
                          onTap: () =>
                              Navigator.of(context).pop(_anchorOf(_year, m)),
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
    return Semantics(
      button: true,
      selected: selected,
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          onTap: onTap,
          borderRadius: Tokens.brFull,
          child: Container(
            alignment: Alignment.center,
            padding: const EdgeInsets.symmetric(vertical: Tokens.s8),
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
      ),
    );
  }
}
