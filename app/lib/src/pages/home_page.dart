// 首页（v5.2 UI-03）：本月结余 Hero + 条件提示 + 今日卡 + 最近记录 + 预算卡 + 快捷入口。
//
// 口径：
// - 数据全部来自 bridge；日历窗口由 Dart `calendar.dart` 按设备本地时区算好，
//   Rust 只按显式 [start, end) 聚合；
// - 金额一律 int 分；结余 = 本月收入 − 本月支出（允许在 Dart 侧计算）；
// - 最近记录同时受「日分组数」和「明细条数」限制（首页设置可调，默认 3 天 / 6 条）；
// - 视觉只用 design/ 的令牌与组件（页面内无颜色/圆角/字号字面量）。
//
// 账本切换：外壳把当前账本 id 经 [HomePage.bookId] 传入；id 变化时本页重新加载
// （[HomePageState.reload] 带 generation 丢弃过期响应），普通 Tab 切换不会因此重建页面。
library;

import 'dart:convert';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show Int64List;
import 'package:material_ui/material_ui.dart';

import '../calendar.dart';
import '../category_style.dart';
import '../currency.dart';
import '../db.dart';
import '../design/components/app_card.dart';
import '../design/components/budget_progress.dart';
import '../design/components/category_avatar.dart';
import '../design/components/currency_pill.dart';
import '../design/components/day_group_card.dart';
import '../design/components/detail_row.dart';
import '../design/components/empty_state.dart';
import '../design/components/money_text.dart';
import '../design/components/section_header.dart';
import '../design/components/trailing_amount_column.dart';
import '../design/tokens.dart';
import '../format.dart';
import '../home_prefs.dart';
import '../home_quick.dart';
import '../l10n.dart';
import '../photo/photo_viewer_page.dart';
import '../photo_store.dart';
import '../rust/api.dart';
import '../design/components/responsive_body.dart';

/// 今日卡高 60dp（规格 §2 ③）。
const double _todayCardHeight = 60;

/// 流水空态高 298dp（规格 §2 ④ / 原版实测 819px）。
const double _emptyFlowHeight = 298;

/// 快捷入口项高 56dp（规格 §2 ⑥）。
const double _quickEntryHeight = 56;

/// 自动备份开关的配置键（空 = 未开启 → 首页提示条）。
const String _autoBackupKey = 'auto_backup';

/// 本月结余 Hero 卡 Key（测试定位）。
const Key homeHeroKey = ValueKey<String>('home-hero');

/// 首页空态卡 Key（测试定位）。
const Key homeEmptyStateKey = ValueKey<String>('home-empty-state');

/// 「全部明细」链接行 Key（测试定位）。
const Key homeAllDetailsKey = ValueKey<String>('home-all-details');

/// B07 快捷入口迁移提示卡 Key（测试定位）。
const Key homeQuickMigratedHintKey = ValueKey<String>(
  'home-quick-migrated-hint',
);

/// 回收站全部 6 个 UI 页签（对应后端 8 个内部 tab）总条目数。
int recycleTotalCount(RecycleDto d) =>
    d.details.length +
    d.accounts.length +
    d.groups.length +
    d.categories.length +
    d.books.length +
    d.budgetGroups.length +
    d.budgets.length +
    d.cycles.length;

/// B07 首次加载检测与持久化（生产与测试共用同一实现）。
///
/// 不可向 `searchDetailsPage` 传 `bookId: 0`（SQL 精确匹配 `WHERE d.book_id = ?`，
/// 不会翻译为全部账本）；必须遍历真实账本 id 探测跨账本/全历史流水。
@visibleForTesting
Future<bool> checkHomeQuickMigrationV2({
  required HomeSummary summary,
  required MonthDetailDto month,
  required Future<String> Function(String key) readConfig,
  required Future<void> Function(String key, String value) writeConfig,
  required Future<List<int>> Function() listBookIds,
  required Future<bool> Function(int bookId) hasAnyHistoryDetail,
}) async {
  try {
    final migratedState = await readConfig(kHomeQuickMigratedV2Key);
    if (migratedState == '1') return false;
    if (migratedState == 'pending') return true;
    final rawQuick = await readConfig(kHomeQuickEntriesKey);
    final customized = await readConfig(kHomeQuickCustomizedKey);
    final String? rawOrNull = rawQuick.isNotEmpty
        ? rawQuick
        : (customized == '1' ? '' : null);
    var isLegacyDb =
        rawQuick.isNotEmpty ||
        customized == '1' ||
        month.days.isNotEmpty ||
        summary.monthExpenseCents != 0 ||
        summary.monthIncomeCents != 0 ||
        summary.monthTransferCents != 0;
    if (!isLegacyDb && rawOrNull == null) {
      var probeFailed = false;
      try {
        final bookIds = await listBookIds();
        for (final bookId in bookIds) {
          if (bookId <= 0) continue;
          if (await hasAnyHistoryDetail(bookId)) {
            isLegacyDb = true;
            break;
          }
        }
      } catch (_) {
        // 探测失败不永久置位 migrated_v2=1，留待下次进入重判。
        probeFailed = true;
      }
      if (!isLegacyDb && probeFailed) return false;
    }
    final action = evaluateHomeQuickMigrationV2(
      rawQuickEntries: rawOrNull,
      isLegacyDb: isLegacyDb,
      migratedState: migratedState,
    );
    switch (action) {
      case HomeQuickMigrationAction.freshInstallSilent:
        await writeConfig(kHomeQuickMigratedV2Key, '1');
        return false;
      case HomeQuickMigrationAction.migrateAndHint:
        await writeConfig(
          kHomeQuickEntriesKey,
          jsonEncode(kHomeDefaultQuickEntries),
        );
        await writeConfig(kHomeQuickMigratedV2Key, 'pending');
        return true;
      case HomeQuickMigrationAction.keepHintPending:
        return true;
      case HomeQuickMigrationAction.none:
        return false;
    }
  } catch (_) {
    return false;
  }
}

/// 删除首页单条记录（生产走 bridge `softDeleteDetails` 单事务；测试注入记录调用）。
typedef HomeDetailDelete = Future<void> Function(int id);

/// 首页一次加载的真实快照（展示层与数据加载解耦，测试可注入合成数据）。
class HomeSnapshot {
  /// 创建快照。
  const HomeSnapshot({
    required this.summary,
    required this.month,
    required this.budgets,
    this.autoBackup = false,
    this.recycleCount = 0,
    this.showQuickMigratedHint = false,
  });

  /// 今日 / 本月汇总（bridge 口径，原样展示）。
  final HomeSummary summary;

  /// 本月完整日分组（`dayGroupsWindow`）。
  final MonthDetailDto month;

  /// 本月预算（与预算页同一账单月窗口）。
  final BudgetsPageDto budgets;

  /// 自动备份是否已开启。
  final bool autoBackup;

  /// 回收站条目数（> 0 显示条件提示卡；全 6 UI 页签总和）。
  final int recycleCount;

  /// 是否展示 B07 首页快捷入口升级一次性提示。
  final bool showQuickMigratedHint;
}

/// 首页。
class HomePage extends StatefulWidget {
  /// 创建首页。
  ///
  /// [bookId] 为外壳当前账本 id：变化时重新加载；普通 Tab 切换不会改变它。
  /// [loadSnapshot] 为测试注入的快照加载器（null = 走 bridge）。
  const HomePage({
    super.key,
    this.bookId = 0,
    this.loadSnapshot,
    this.loadStyles,
    this.loadPrefs,
    this.deleteDetail,
    this.onSwitchTab,
    this.dismissQuickMigratedHint,
  });

  /// 当前账本 id（外壳传入；0 = 尚未加载）。
  final int bookId;

  /// 快照加载器（null = 走 bridge；测试注入合成数据）。
  final Future<HomeSnapshot> Function()? loadSnapshot;

  /// 分类样式加载器（null = 生产走 bridge；测试不注入时按空样式处理）。
  final CategoryStyleLoader? loadStyles;

  /// 首页展示偏好加载器（null = 生产走 bridge；注入快照时默认不碰库）。
  final Future<HomePrefs> Function()? loadPrefs;

  /// 首页记录长按删除（null = 调用 bridge `softDeleteDetails` 单事务）。
  final HomeDetailDelete? deleteDetail;

  /// 切换外壳 Tab（参数为快捷入口路由）；null = 直接 push 子页。
  ///
  /// 账户 / 报表已有常驻底部 Tab，快捷入口切 Tab 才不会再叠一层独立页面。
  final ValueChanged<String>? onSwitchTab;

  /// 关闭 B07 快捷入口迁移提示后的持久化回调（null = 写 `home_quick_migrated_v2 = 1`）。
  final Future<void> Function()? dismissQuickMigratedHint;

  @override
  State<HomePage> createState() => HomePageState();
}

/// 首页状态（公开：外壳经 GlobalKey 调用 [reload] 刷新）。
class HomePageState extends State<HomePage> {
  HomeSnapshot? _snapshot;

  /// 分类图标/颜色（F3-04；未设置走名称/id 兜底）。
  Map<int, CategoryStyle> _catStyles = const <int, CategoryStyle>{};

  /// 首页展示偏好（F3-03；默认与旧版一致）。
  HomePrefs _prefs = const HomePrefs();

  /// 最近一次 bridge 加载到的账本 id（widget.bookId 可能尚未由外壳回填）。
  int _bookId = 0;

  /// 条件提示卡本次会话内是否被手动关闭（备份/回收站不持久化；B07 迁移提示持久化）。
  bool _backupHintDismissed = false;
  bool _recycleHintDismissed = false;
  bool _quickMigratedHintDismissed = false;

  String? _error;
  bool _loading = true;

  /// 删除请求进行中（避免重复提交）。
  bool _deleting = false;

  /// 加载代次：快速切账本/刷新时丢弃过期响应。
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    reload();
  }

  @override
  void didUpdateWidget(covariant HomePage oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 只响应真实账本变化；普通 Tab 切换/父级重建不重置页面。
    // oldWidget.bookId == 0 表示外壳还没读到当前账本，首屏加载已覆盖，无需重复。
    if (oldWidget.bookId != 0 && oldWidget.bookId != widget.bookId) {
      reload(clear: true);
    }
  }

  /// 全量刷新：账本 → 汇总 → 本月日分组 → 预算 → 回收站计数 → 备份开关。
  ///
  /// 记一笔保存/编辑/删除后由调用方（外壳 FAB 或本页 push）重新调用，保证
  /// 今日/本月/结余/流水/预算同时刷新。
  ///
  /// [clear] 为 true 时先清空旧数据并显示加载态（切换账本用），避免旧账本数字
  /// 短暂冒充新账本；普通刷新保留当前内容，减少闪烁。
  Future<void> reload({bool clear = false}) async {
    final generation = ++_generation;
    if (clear && mounted) {
      setState(() {
        _loading = true;
        _snapshot = null;
        _error = null;
      });
    }
    try {
      final snapshot = await (widget.loadSnapshot ?? _loadFromBridge)();
      final styles = await _loadStyleList(
        widget.bookId > 0 ? widget.bookId : _bookId,
      );
      final prefs = await _loadPrefs();
      if (!mounted || generation != _generation) return;
      setState(() {
        _snapshot = snapshot;
        _catStyles = parseCategoryStyles(styles);
        _prefs = prefs;
        _error = null;
        _loading = false;
      });
    } catch (e) {
      if (!mounted || generation != _generation) return;
      setState(() {
        _error = userError(e, stringsOf(context));
        _snapshot = null;
        _loading = false;
      });
    }
  }

  /// 生产环境加载器：bridge 取数（接口与口径保持原样）。
  Future<HomeSnapshot> _loadFromBridge() async {
    final info = await ensureDb();
    _bookId = info.bookId;
    final now = DateTime.now();
    final windows = LocalWindows(now, info.monthStart);
    final summary = await homeSummaryWindow(
      bookId: info.bookId,
      dayStartMs: windows.day.startMs,
      dayEndMs: windows.day.endMs,
      monthStartMs: windows.month.startMs,
      monthEndMs: windows.month.endMs,
    );
    final monthLocal = windows.month.startLocal;
    final month = await dayGroupsWindow(
      bookId: info.bookId,
      startMs: windows.month.startMs,
      endMs: windows.month.endMs,
      year: monthLocal.year,
      month: monthLocal.month,
      utcOffsetMs: now.timeZoneOffset.inMilliseconds,
    );
    final budgets = await listBudgetsWindow(
      bookId: info.bookId,
      monthStartMs: windows.month.startMs,
      monthEndMs: windows.month.endMs,
      monthText: CalendarWindows.monthLabel(windows.month),
    );
    final recycle = await listRecycle(bookId: info.bookId);
    final backup = await getConfig(key: _autoBackupKey);
    final showQuickMigratedHint = await _checkQuickMigrationV2(
      summary: summary,
      month: month,
    );
    return HomeSnapshot(
      summary: summary,
      month: month,
      budgets: budgets,
      autoBackup: backup == '1',
      recycleCount: recycleTotalCount(recycle),
      showQuickMigratedHint: showQuickMigratedHint,
    );
  }

  /// B07 首次加载检测：老库缺键或恰等于旧默认时切新默认并展示一次性提示；
  /// 全新安装静默标记完成且不弹提示；已自定义（含空串/空数组）绝不动。
  Future<bool> _checkQuickMigrationV2({
    required HomeSummary summary,
    required MonthDetailDto month,
  }) => checkHomeQuickMigrationV2(
    summary: summary,
    month: month,
    readConfig: (key) => getConfig(key: key),
    writeConfig: (key, value) => setConfig(key: key, value: value),
    listBookIds: () async {
      final books = await listBooks();
      return <int>[for (final b in books) b.id.toInt()];
    },
    hasAnyHistoryDetail: (bookId) async {
      final page = await searchDetailsPage(
        bookId: bookId,
        keyword: '',
        filter: const SearchFilterDto(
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
        ),
        limit: 1,
        offset: 0,
      );
      return page.totalCount.toInt() > 0;
    },
  );

  Future<void> _dismissQuickMigratedHint() async {
    setState(() => _quickMigratedHintDismissed = true);
    try {
      final dismiss = widget.dismissQuickMigratedHint;
      if (dismiss != null) {
        await dismiss();
      } else {
        await setConfig(key: kHomeQuickMigratedV2Key, value: '1');
      }
    } catch (_) {
      // 持久化失败不回弹遮挡当前会话。
    }
  }

  /// 分类样式：注入优先；纯快照测试不触碰 bridge。
  Future<List<CategoryStyleDto>> _loadStyleList(int bookId) {
    final loader = widget.loadStyles;
    if (loader != null) return loader(bookId);
    if (widget.loadSnapshot != null) {
      return Future<List<CategoryStyleDto>>.value(const <CategoryStyleDto>[]);
    }
    return listCategoryStyles(bookId: bookId);
  }

  /// 首页偏好：测试注入优先；纯快照测试使用默认值；生产读 configs。
  Future<HomePrefs> _loadPrefs() async {
    final loader = widget.loadPrefs;
    if (loader != null) return normalizeHomePrefs(await loader());
    if (widget.loadSnapshot != null) return const HomePrefs();
    try {
      return await loadHomePrefs();
    } catch (_) {
      // 偏好读取失败不阻塞首页，回退默认布局。
      return const HomePrefs();
    }
  }

  /// 进记一笔（新建 / 编辑）：返回 true（保存或删除过）则刷新本页。
  Future<void> _openCreate([int? editId]) async {
    final saved = await Navigator.of(context)
        .pushNamed('/create', arguments: editId);
    if (saved == true && mounted) await reload();
  }

  /// 打开快捷入口：账户 / 报表切外壳 Tab，其余 push 子页并刷新。
  Future<void> _open(String route) async {
    final switchTab = widget.onSwitchTab;
    if (switchTab != null && (route == '/accounts' || route == '/charts')) {
      switchTab(route);
      return;
    }
    await Navigator.of(context).pushNamed(route);
    if (mounted) await reload();
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final snapshot = _snapshot;
    if (_error != null) return _errorView(s);
    if (_loading || snapshot == null) {
      return const Center(child: CircularProgressIndicator());
    }
    return ResponsiveBody(
      child: RefreshIndicator(
        onRefresh: reload,
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.fromLTRB(
            Tokens.s16,
            Tokens.s12,
            Tokens.s16,
            Tokens.s32,
          ),
          children: <Widget>[
            // ① 本月结余 Hero
            _heroBlock(s, snapshot.summary),
            const SizedBox(height: Tokens.s12),
            // ② 条件提示卡
            ..._hintBlocks(s, snapshot),
            // ③ 今日卡
            //    今天有流水时日期头由日分组卡承担，今天没流水时才单独显示一条。
            if (!_hasTodayGroup(snapshot.month))
              _todayCard(s, snapshot.summary),
            const SizedBox(height: Tokens.s12),
            // ④⑤⑥ 最近记录 / 预算 / 快捷入口：顺序与开关来自首页设置。
            ..._homeBlocks(s, snapshot),
            // 底部留白：避免「记一笔」FAB 压住快捷入口（56 + 16）
            const SizedBox(height: Tokens.fabSize + Tokens.s16),
          ],
        ),
      ),
    );
  }

  /// 加载失败 / 数据库异常视图（不显示 0.00 冒充真实空账）。
  Widget _errorView(RstarStrings s) => Center(
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Text('${s.loadFailed}: $_error', textAlign: TextAlign.center),
        const SizedBox(height: Tokens.s12),
        FilledButton(onPressed: reload, child: Text(s.retry)),
      ],
    ),
  );

  // ==========================================================================
  // ① 本月结余 Hero（平坦卡片：结余 Hero + 收入 / 支出两列）
  // ==========================================================================

  Widget _heroBlock(RstarStrings s, HomeSummary summary) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final currency = CurrencyScope.currencyOf(context);
    // 本月结余 = 收入 − 支出（bridge 未提供该字段，Dart 侧整型相减）
    final balance = summary.monthIncomeCents - summary.monthExpenseCents;
    return AppCard(
      key: homeHeroKey,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          // dart format off
          CardCurrencyHeader( // currency-display-allow: Hero 唯一胶囊
            label: s.monthBalance,
            code: currency.code, // currency-display-allow: Hero 显示有效币种代码
            tier: CurrencyPillTier.balance,
            labelStyle: TextStyle(
              fontSize: Tokens.fontLabel,
              color: scheme.onSurfaceVariant,
            ),
          ),
          // dart format on
          const SizedBox(height: Tokens.s4),
          MoneyText(
            balance,
            size: MoneySize.display,
            kind: balance < 0 ? MoneyKind.expense : MoneyKind.neutral,
          ),
          const SizedBox(height: Tokens.s16),
          Row(
            children: <Widget>[
              Expanded(
                child: _HeroStat(
                  label: s.monthIncome,
                  cents: summary.monthIncomeCents,
                  kind: MoneyKind.income,
                ),
              ),
              const SizedBox(width: Tokens.s16),
              Expanded(
                child: _HeroStat(
                  label: s.monthExpense,
                  cents: summary.monthExpenseCents,
                  kind: MoneyKind.expense,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  // ==========================================================================
  // ② 条件提示卡（B07 快捷入口迁移 / 回收站有内容 / 未开启自动备份；出现即整宽一行）
  //
  // 「按需出现」：B07 迁移提示仅老库缺键或旧默认触发一次（关闭即持久化）；
  // 空账本不提示备份（空态位置保持简洁），有流水后才提醒；回收站非空才提示。
  // ==========================================================================

  List<Widget> _hintBlocks(RstarStrings s, HomeSnapshot snapshot) {
    final hasBills = snapshot.month.days.isNotEmpty;
    final blocks = <Widget>[];
    if (snapshot.showQuickMigratedHint && !_quickMigratedHintDismissed) {
      blocks
        ..add(
          _HintCard(
            key: homeQuickMigratedHintKey,
            icon: Icons.auto_awesome_outlined,
            message: s.homeQuickMigratedHint,
            onTap: () => _open('/home-settings'),
            onClose: _dismissQuickMigratedHint,
          ),
        )
        ..add(const SizedBox(height: Tokens.s12));
    }
    if (snapshot.recycleCount > 0 && !_recycleHintDismissed) {
      blocks
        ..add(
          _HintCard(
            icon: Icons.delete_outline,
            message: s.recycleHasItems(snapshot.recycleCount),
            onTap: () => _open('/recycle'),
            onClose: () => setState(() => _recycleHintDismissed = true),
          ),
        )
        ..add(const SizedBox(height: Tokens.s12));
    }
    if (hasBills && !snapshot.autoBackup && !_backupHintDismissed) {
      blocks
        ..add(
          _HintCard(
            icon: Icons.cloud_off_outlined,
            message: s.backupNotEnabled,
            onTap: () => _open('/backup'),
            onClose: () => setState(() => _backupHintDismissed = true),
          ),
        )
        ..add(const SizedBox(height: Tokens.s12));
    }
    return blocks;
  }

  // ==========================================================================
  // ③ 今日卡
  // ==========================================================================

  Widget _todayCard(RstarStrings s, HomeSummary summary) {
    final now = DateTime.now();
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dateLabel =
        '${dayHeaderText(now.month, now.day)} ${s.weekday(now.weekday - 1)}';
    // 大字号下整行右侧收支即使缩放也仍贴近卡片右缘，滚到 FAB 下方会被压住；
    // 改为预留 FAB 列、日期与收支分行，保证摘要完整可读。
    final compact =
        MediaQuery.textScalerOf(context).scale(Tokens.fontLabel) >=
        Tokens.fontLabel * 1.75;
    return AppCard(
      padding: const EdgeInsets.symmetric(horizontal: Tokens.s16),
      onTap: () => _open('/list'),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: _todayCardHeight),
        child: LayoutBuilder(
          builder: (BuildContext context, BoxConstraints constraints) {
            if (compact) {
              final safeWidth = (constraints.maxWidth - Tokens.fabSize).clamp(
                0.0,
                constraints.maxWidth,
              );
              Widget total(Widget child) => ConstrainedBox(
                constraints: BoxConstraints(maxWidth: safeWidth),
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: child,
                ),
              );
              return Align(
                alignment: Alignment.centerLeft,
                child: SizedBox(
                  width: safeWidth,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Row(
                        children: <Widget>[
                          Icon(
                            Icons.calendar_month_outlined,
                            size: Tokens.iconMd,
                            color: scheme.onSurfaceVariant,
                          ),
                          const SizedBox(width: Tokens.s8),
                          Expanded(
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              alignment: Alignment.centerLeft,
                              child: Text(
                                dateLabel,
                                maxLines: 1,
                                softWrap: false,
                                style: theme.textTheme.titleMedium,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: Tokens.s8),
                      Wrap(
                        spacing: Tokens.s12,
                        runSpacing: Tokens.s4,
                        children: <Widget>[
                          total(
                            _TodayTotal(
                              label: s.incomeShort,
                              cents: summary.todayIncomeCents,
                              kind: MoneyKind.income,
                            ),
                          ),
                          total(
                            _TodayTotal(
                              label: s.expenseShort,
                              cents: summary.todayExpenseCents,
                              kind: MoneyKind.expense,
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              );
            }
            // 右侧组非弹性且封顶，日期是唯一 Expanded；短金额时右组收缩贴右，
            // 长金额时只缩放收支数字。
            final maxRight = constraints.maxWidth * 0.6;
            return Row(
              children: <Widget>[
                // 功能图标中性色（v5.2）
                Icon(
                  Icons.calendar_month_outlined,
                  size: Tokens.iconMd,
                  color: scheme.onSurfaceVariant,
                ),
                const SizedBox(width: Tokens.s8),
                Expanded(
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerLeft,
                      child: Text(
                        dateLabel,
                        maxLines: 1,
                        softWrap: false,
                        style: theme.textTheme.titleMedium,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: Tokens.s8),
                ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: maxRight),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Flexible(
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          alignment: Alignment.centerRight,
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: <Widget>[
                              _TodayTotal(
                                label: s.incomeShort,
                                cents: summary.todayIncomeCents,
                                kind: MoneyKind.income,
                              ),
                              const SizedBox(width: Tokens.s8),
                              _TodayTotal(
                                label: s.expenseShort,
                                cents: summary.todayExpenseCents,
                                kind: MoneyKind.expense,
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  // ==========================================================================
  // ④ 最近记录
  // ==========================================================================

  /// 今天是否已有日分组：有则今日日期头由该分组卡承担（原版只有一个「今天」头）。
  bool _hasTodayGroup(MonthDetailDto month) {
    final days = month.days;
    if (days.isEmpty) return false;
    final first = days.first;
    final now = DateTime.now();
    return first.year.toInt() == now.year &&
        first.month.toInt() == now.month &&
        first.day.toInt() == now.day;
  }

  /// 按偏好拼装首页区块（最近记录 / 预算 / 快捷入口）。
  List<Widget> _homeBlocks(RstarStrings s, HomeSnapshot snapshot) {
    final blocks = <Widget>[];
    for (final key in _prefs.cardOrder) {
      switch (key) {
        case kHomeBlockRecent:
          blocks.addAll(<Widget>[
            SectionHeader(
              s.homeRecent,
              padding: const EdgeInsets.fromLTRB(
                Tokens.s4,
                0,
                Tokens.s4,
                Tokens.s8,
              ),
            ),
            ..._flowBlocks(s, snapshot.month),
          ]);
        case kHomeBlockBudget:
          if (_prefs.showBudget) {
            blocks.addAll(_budgetBlocks(s, snapshot.budgets));
          }
        case kHomeBlockQuick:
          if (_prefs.quickEntries.isNotEmpty) {
            blocks.add(_quickEntryBar(s));
          }
      }
    }
    return blocks;
  }

  List<Widget> _flowBlocks(RstarStrings s, MonthDetailDto month) {
    final days = month.days;
    if (days.isEmpty) {
      return <Widget>[
        AppCard(
          key: homeEmptyStateKey,
          padding: EdgeInsets.zero,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: _emptyFlowHeight),
            child: EmptyState(
              message: s.emptyMonthDetails,
              action: FilledButton(
                onPressed: _openCreate,
                child: Text(s.fabAdd),
              ),
            ),
          ),
        ),
        const SizedBox(height: Tokens.s12),
        _footerLink(
          s.homeAllDetails,
          () => _open('/list'),
          key: homeAllDetailsKey,
        ),
        const SizedBox(height: Tokens.s12),
      ];
    }
    // 两个上限同时生效：最多 N 个日分组 + 最多 M 条明细（默认 6）。
    // 最后一天放不下时截断，保留 Rust 计算的全日合计并记录被截断的剩余笔数。
    final shown = <(DayGroupDto, int)>[];
    var remaining = _prefs.recentLimit;
    for (final group in days.take(_prefs.recentDays)) {
      if (remaining <= 0) break;
      if (group.rows.length <= remaining) {
        shown.add((group, 0));
        remaining -= group.rows.length;
        continue;
      }
      final rows = group.rows.take(remaining).toList(growable: false);
      final hiddenCount = group.rows.length - rows.length;
      shown.add((
        DayGroupDto(
          year: group.year,
          month: group.month,
          day: group.day,
          weekdayIndex: group.weekdayIndex,
          expenseCents: group.expenseCents,
          incomeCents: group.incomeCents,
          rows: rows,
        ),
        hiddenCount,
      ));
      remaining = 0;
    }
    return <Widget>[
      for (final (group, hiddenCount) in shown) ...<Widget>[
        _dayCard(group, s, hiddenCount: hiddenCount),
        const SizedBox(height: Tokens.s12),
      ],
      // 明确的链接行，不藏在只能长按的手势里
      _footerLink(
        s.homeAllDetails,
        () => _open('/list'),
        key: homeAllDetailsKey,
      ),
      const SizedBox(height: Tokens.s12),
    ];
  }

  /// 单个日分组卡（日期头 + 明细行；日期头点击进本月明细）。
  ///
  /// 本组最近明细行共用一次算出的固定金额槽宽 `A`（只下传，不重构 Hero/今日卡/日头）。
  Widget _dayCard(DayGroupDto group, RstarStrings s, {int hiddenCount = 0}) {
    final currency = CurrencyScope.currencyOf(context);
    return AmountColumnLayout(
      horizontalPadding: Tokens.s16 * 2,
      leadingFixed: Tokens.avatarMd + Tokens.s12,
      trailingSlotWidth: 0,
      amountStrings: <String>[
        for (final detail in group.rows) _detailAmountSample(detail, currency),
      ],
      currency: currency,
      amountStyle: amountColumnBodyStyle(context),
      builder: (BuildContext context, double amountColumnWidth, double _) {
        return DayGroupCard(
          dateLabel:
              '${dayHeaderText(group.month, group.day)} '
              '${s.weekday(group.weekdayIndex)}',
          incomeCents: group.incomeCents,
          expenseCents: group.expenseCents,
          onHeaderTap: () => _open('/list'),
          children: <Widget>[
            for (final detail in group.rows)
              _detailRow(detail, s, amountColumnWidth: amountColumnWidth),
            if (hiddenCount > 0)
              InkWell(
                key: ValueKey<String>(
                  'home-day-more-${group.year}-${group.month}-${group.day}',
                ),
                onTap: () => _open('/list'),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: Tokens.s16,
                    vertical: Tokens.s12,
                  ),
                  child: Text(
                    s.homeDayMoreEntries(hiddenCount),
                    textAlign: TextAlign.center,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }

  /// 明细行金额采样文本：与 [DetailRow] 内 [MoneyText] 同口径。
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

  /// 明细行：圆标 + 分类名 + 金额；副行「时间 · 备注 · 账户」。
  Widget _detailRow(
    DetailDto detail,
    RstarStrings s, {
    required double amountColumnWidth,
  }) {
    final kind = switch (detail.sign) {
      '-' => MoneyKind.expense,
      '+' => MoneyKind.income,
      _ => MoneyKind.neutral,
    };
    final meta = <String>[localHhmm(detail.timeMs)];
    if (detail.remark.isNotEmpty) meta.add(detail.remark);
    if (detail.accountName.isNotEmpty) meta.add(accountText(detail));
    final marks = <String>[
      if (detail.bxState == 1) s.bxPending,
      if (detail.bxState == 2) s.bxDone,
      if (detail.detailType != 0 && detail.detailType != 1)
        detailTypeName(detail.detailType, s, fromSrc: detail.fromSrc.toInt()),
    ];
    final colorId = detail.categoryId != 0 ? detail.categoryId : detail.groupId;
    final style = _catStyles[detail.categoryId.toInt()];
    final photos = parsePhotoPaths(detail.imgJson);
    return DetailRow(
      avatar: CategoryAvatar(
        icon: categoryIconOf(style, detail.categoryName),
        color: style?.color ?? Tokens.categoryColor(colorId),
        size: Tokens.avatarMd,
      ),
      title: detail.categoryName.isEmpty
          ? s.uncategorized
          : detail.categoryName,
      subtitle: meta.join(' · '),
      marks: marks,
      amountCents: detail.amountCents,
      amountKind: kind,
      signed: kind != MoneyKind.neutral,
      detail: detail,
      amountColumnWidth: amountColumnWidth,
      photos: photos,
      onPhotoTap: photos.isEmpty
          ? null
          : (index) => _openPhotoViewer(detail, photos, index),
      onTap: detailEditable(detail.detailType)
          ? () => _openCreate(detail.id)
          : null,
      onLongPress: () => _deleteDetail(detail),
    );
  }

  /// 长按记录后的删除流程：确认弹窗 → 单事务软删 → 刷新首页；取消不改数据。
  Future<void> _deleteDetail(DetailDto detail) async {
    if (_deleting) return;
    final s = stringsOf(context);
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
    setState(() => _deleting = true);
    try {
      final delete = widget.deleteDetail;
      if (delete != null) {
        await delete(detail.id.toInt());
      } else {
        await softDeleteDetails(
          ids: Int64List.fromList(<int>[detail.id.toInt()]),
        );
      }
      if (!mounted) return;
      setState(() => _deleting = false);
      await reload();
    } catch (e) {
      if (!mounted) return;
      setState(() => _deleting = false);
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(content: Text(userError(e, s, fallback: s.msgDeleteFailed))),
        );
      // 失败后仍刷新，避免本地列表与库内真实状态不一致。
      await reload();
    }
  }

  Future<void> _openPhotoViewer(
    DetailDto detail,
    List<String> photos,
    int index,
  ) async {
    final bookId = widget.bookId > 0 ? widget.bookId : _bookId;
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
    // 查看器可增删排序，返回后刷新缩略图与张数。
    if (mounted) await reload();
  }

  // ==========================================================================
  // ⑤ 预算卡组
  // ==========================================================================

  List<Widget> _budgetBlocks(RstarStrings s, BudgetsPageDto page) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final total = page.totalLimitCents.toInt();
    final spent = page.monthSpentCents.toInt();
    final hasTotal = page.hasTotalBudget;
    final remaining = total - spent;
    // 功能图标中性色（v5.2）
    final neutral = scheme.onSurfaceVariant;

    if (!hasTotal) {
      // 无总预算：只给真实的「设置本月预算」入口，不伪造 0.00 预算卡。
      return <Widget>[
        AppCard(
          onTap: () => _open('/budgets'),
          child: _BudgetEntryRow(title: s.monthBudget, action: s.homeSetBudget),
        ),
        const SizedBox(height: Tokens.s12),
      ];
    }

    // 「今天」刻度位置 = 本月已过时间占比（仅展示用浮点，金额仍是 int 分）。
    // 预算窗口与预算页同一账单月（由 Rust 按显式窗口返回）。
    final summary = _snapshot?.summary;
    final monthStartMs = summary?.monthStartMs ?? 0;
    final monthEndMs = summary?.monthEndMs ?? 0;
    final windowSpan = monthEndMs - monthStartMs;
    final elapsed = windowSpan <= 0
        ? 0.0
        : ((DateTime.now().millisecondsSinceEpoch - monthStartMs) / windowSpan)
              .clamp(0.0, 1.0);
    // 剩余日均 = 剩余 / 本账单月剩余天数（含今天；至少 1 天，整数除法）
    final endLocal = DateTime.fromMillisecondsSinceEpoch(monthEndMs);
    final now = DateTime.now();
    var daysLeft = endLocal
        .difference(DateTime(now.year, now.month, now.day))
        .inDays;
    if (daysLeft <= 0) daysLeft = 1;
    final perDay = remaining ~/ daysLeft;

    return <Widget>[
      AppCard(
        onTap: () => _open('/budgets'),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              children: <Widget>[
                CategoryAvatar(
                  icon: Icons.savings_outlined,
                  color: neutral,
                  size: Tokens.avatarMd,
                ),
                const SizedBox(width: Tokens.s12),
                Expanded(
                  child: Text(
                    s.monthBudget,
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
                Text(
                  s.budgetRemaining,
                  style: TextStyle(
                    fontSize: Tokens.fontCaption,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(width: Tokens.s4),
                // 窄屏/大字号下让金额缩放，而不是把「剩余」这一行撑溢出
                Expanded(
                  child: Align(
                    alignment: Alignment.centerRight,
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: MoneyText(
                        remaining,
                        size: MoneySize.title,
                        kind: remaining < 0
                            ? MoneyKind.expense
                            : MoneyKind.neutral,
                      ),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: Tokens.s12),
            BudgetProgressBar(
              usedCents: spent,
              totalCents: total,
              markerLabel: s.todayMarker,
              markerRatio: elapsed,
            ),
            const SizedBox(height: Tokens.s4),
            Row(
              children: <Widget>[
                // 已用 / 总额（与旧 UI `0.00 / 2,000.00` 同格式）
                Expanded(
                  child: Row(
                    children: <Widget>[
                      Flexible(
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          child: MoneyText(spent, size: MoneySize.label),
                        ),
                      ),
                      Text(
                        ' / ',
                        style: TextStyle(
                          fontSize: Tokens.fontCaption,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                      Flexible(
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          child: MoneyText(total, size: MoneySize.label),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: Tokens.s8),
                Expanded(
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: <Widget>[
                      Flexible(
                        child: Text(
                          '${s.budgetRemainingPerDay} ',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: Tokens.fontCaption,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                      const SizedBox(width: Tokens.s4),
                      Flexible(
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          child: MoneyText(perDay, size: MoneySize.label),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
      const SizedBox(height: Tokens.s12),
    ];
  }

  // ==========================================================================
  // ⑥ 快捷入口条
  // ==========================================================================

  Widget _quickEntryBar(RstarStrings s) {
    final scheme = Theme.of(context).colorScheme;
    final entries = <(IconData, String, String)>[
      for (final route in _prefs.quickEntries)
        (homeQuickIcon(route), homeQuickLabel(s, route), route),
    ];
    return AppCard(
      padding: const EdgeInsets.symmetric(vertical: Tokens.s8),
      child: Row(
        children: <Widget>[
          for (final (icon, label, route) in entries)
            Expanded(
              child: InkWell(
                onTap: () => _open(route),
                borderRadius: Tokens.br12,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(
                    minHeight: _quickEntryHeight,
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: <Widget>[
                      // 功能图标中性色（v5.2）
                      Icon(
                        icon,
                        size: Tokens.iconMd,
                        color: scheme.onSurfaceVariant,
                      ),
                      const SizedBox(height: Tokens.s4),
                      Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: Tokens.fontCaption,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  // ==========================================================================
  // 公共小件
  // ==========================================================================

  /// 区块末尾的整宽链接行（明确的点击行，不藏在长按手势里）。
  Widget _footerLink(String label, VoidCallback onTap, {Key? key}) {
    final scheme = Theme.of(context).colorScheme;
    return AppCard(
      key: key,
      padding: const EdgeInsets.symmetric(vertical: Tokens.s12),
      onTap: onTap,
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: <Widget>[
          Flexible(
            child: Text(
              label,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: Tokens.fontLabel,
                color: scheme.primary,
              ),
            ),
          ),
          const SizedBox(width: Tokens.s4),
          Icon(Icons.chevron_right, size: Tokens.iconSm, color: scheme.primary),
        ],
      ),
    );
  }
}

/// Hero 卡内的「收入 / 支出」单列（标签 + 金额）。
class _HeroStat extends StatelessWidget {
  const _HeroStat({
    required this.label,
    required this.cents,
    required this.kind,
  });

  final String label;
  final int cents;
  final MoneyKind kind;

  @override
  Widget build(BuildContext context) {
    final color = kind == MoneyKind.income
        ? Tokens.incomeOf(context)
        : Tokens.expenseOf(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          label,
          style: TextStyle(fontSize: Tokens.fontCaption, color: color),
        ),
        const SizedBox(height: Tokens.s4),
        // 两列等分，窄屏（320dp）下长金额按比例缩小
        FittedBox(
          fit: BoxFit.scaleDown,
          child: MoneyText(cents, kind: kind, size: MoneySize.title),
        ),
      ],
    );
  }
}

/// 条件提示卡（图标 + 文案 + 关闭 ✕；整行可点进入对应页）。
class _HintCard extends StatelessWidget {
  const _HintCard({
    super.key,
    required this.icon,
    required this.message,
    required this.onTap,
    required this.onClose,
  });

  final IconData icon;
  final String message;
  final VoidCallback onTap;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final s = stringsOf(context);
    return AppCard(
      variant: AppCardVariant.outlined,
      padding: const EdgeInsets.only(left: Tokens.s16, top: Tokens.s4),
      onTap: onTap,
      child: Row(
        children: <Widget>[
          Icon(icon, size: Tokens.iconMd, color: scheme.primary),
          const SizedBox(width: Tokens.s12),
          Expanded(
            child: Text(
              message,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
          IconButton(
            onPressed: onClose,
            tooltip: s.close,
            constraints: const BoxConstraints(
              minWidth: Tokens.touchTarget,
              minHeight: Tokens.touchTarget,
            ),
            icon: const Icon(Icons.close),
            iconSize: Tokens.iconSm,
          ),
        ],
      ),
    );
  }
}

/// 今日卡内的「收 / 支」合计小件（标签与金额同语义色）。
class _TodayTotal extends StatelessWidget {
  const _TodayTotal({
    required this.label,
    required this.cents,
    required this.kind,
  });

  final String label;
  final int cents;
  final MoneyKind kind;

  @override
  Widget build(BuildContext context) {
    final color = kind == MoneyKind.income
        ? Tokens.incomeOf(context)
        : Tokens.expenseOf(context);
    // 缩放由外层收支组统一负责（FittedBox 只包数字）。
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Text(
          label,
          style: TextStyle(
            fontSize: Tokens.fontCaption,
            color: color,
            fontWeight: FontWeight.w500,
          ),
        ),
        const SizedBox(width: Tokens.s4),
        MoneyText(cents, kind: kind, size: MoneySize.label),
      ],
    );
  }
}

/// 无总预算入口行：标题不省略，行尾入口贴右。
///
/// 标题允许换行，但拉丁词不能从中间断开；只有当最长不可断片段在同行剩余宽度里
/// 放不下时（窄屏 + 大字号），才把入口折到下一行并继续右对齐，避免标题被裁切。
class _BudgetEntryRow extends StatelessWidget {
  const _BudgetEntryRow({required this.title, required this.action});

  final String title;
  final String action;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final scaler = MediaQuery.textScalerOf(context);
    final defaultStyle = DefaultTextStyle.of(context).style;
    final titleStyle = defaultStyle.merge(theme.textTheme.titleMedium);
    final actionStyle = defaultStyle.merge(
      TextStyle(fontSize: Tokens.fontLabel, color: scheme.primary),
    );
    final leading = CategoryAvatar(
      icon: Icons.savings_outlined,
      color: scheme.onSurfaceVariant,
      size: Tokens.avatarMd,
    );
    final trailingIcon = Icon(
      Icons.chevron_right,
      size: Tokens.iconSm,
      color: scheme.onSurfaceVariant,
    );
    final titleText = Text(title, style: theme.textTheme.titleMedium);
    final actionText = Text(
      action,
      textAlign: TextAlign.end,
      style: TextStyle(fontSize: Tokens.fontLabel, color: scheme.primary),
    );
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final maxTrailing = kTrailingAmountMaxWidth(context);
        final actionNatural = _measureText(
          context,
          action,
          actionStyle,
          scaler,
        );
        final actionWidth = actionNatural < maxTrailing
            ? actionNatural
            : maxTrailing;
        final titleAvailable =
            constraints.maxWidth -
            Tokens.avatarMd -
            Tokens.s12 -
            Tokens.s4 -
            Tokens.iconSm -
            actionWidth;
        final longest = _longestUnbreakableWidth(
          context,
          title,
          titleStyle,
          scaler,
        );
        if (titleAvailable > 0 && longest <= titleAvailable) {
          return Row(
            children: <Widget>[
              leading,
              const SizedBox(width: Tokens.s12),
              Expanded(child: titleText),
              ConstrainedBox(
                constraints: BoxConstraints(maxWidth: maxTrailing),
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerRight,
                  child: actionText,
                ),
              ),
              const SizedBox(width: Tokens.s4),
              trailingIcon,
            ],
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              children: <Widget>[
                leading,
                const SizedBox(width: Tokens.s12),
                Expanded(child: titleText),
              ],
            ),
            const SizedBox(height: Tokens.s4),
            Row(
              children: <Widget>[
                Expanded(
                  child: Align(
                    alignment: Alignment.centerRight,
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerRight,
                      child: actionText,
                    ),
                  ),
                ),
                const SizedBox(width: Tokens.s4),
                trailingIcon,
              ],
            ),
          ],
        );
      },
    );
  }
}

double _measureText(
  BuildContext context,
  String text,
  TextStyle style,
  TextScaler scaler,
) {
  final painter = TextPainter(
    text: TextSpan(text: text, style: style),
    textDirection: Directionality.of(context),
    textScaler: scaler,
    maxLines: 1,
  )..layout();
  final width = painter.width;
  painter.dispose();
  return width;
}

/// 最长不可断片段宽度：拉丁词只在空白处可断，CJK 可在字间断行。
double _longestUnbreakableWidth(
  BuildContext context,
  String text,
  TextStyle style,
  TextScaler scaler,
) {
  final buffer = StringBuffer();
  var longest = 0.0;

  void flush() {
    if (buffer.isEmpty) return;
    final width = _measureText(context, buffer.toString(), style, scaler);
    if (width > longest) longest = width;
    buffer.clear();
  }

  for (final rune in text.runes) {
    final ch = String.fromCharCode(rune);
    final isCjk = rune >= 0x4E00 && rune <= 0x9FFF;
    if (ch.trim().isEmpty) {
      flush();
    } else if (isCjk) {
      flush();
      final width = _measureText(context, ch, style, scaler);
      if (width > longest) longest = width;
    } else {
      buffer.write(ch);
    }
  }
  flush();
  return longest;
}
