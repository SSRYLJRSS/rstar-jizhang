// 应用外壳（WP-17 / ADR-0017 D1）：Scaffold + 左侧抽屉 + 顶栏 + IndexedStack 三 Tab
// + NavigationBar + 「记一笔」FAB。
//
// 结构 1:1 对照 `docs/ui-spec/03-spec-shell-home.md` §1：
//   Drawer(320dp) / AppBar(64dp) / body=IndexedStack(首页·账户·报表) / FAB(56dp) / NavigationBar(56dp)
//
// WP-21c：IndexedStack 与 NavigationBar 的排列顺序来自 `ThemeSettings.navOrder`
// （逻辑 Tab 固定 0 首页 / 1 账户 / 2 报表，展示位置由设置决定）；`bottomNavVisible`
// 为 false 时不渲染 NavigationBar，FAB 相应上移。
//
// 纪律（AGENTS §5 / ADR-0017 D4）：
// - 颜色 / 圆角 / 字号一律取 design/tokens.dart；本文件只保留**布局尺寸**私有常量
//   （抽屉 320dp、页头 152dp 等规格数值，tokens.dart 未登记，非颜色/圆角/字号）；
// - 业务文案全部经 l10n.dart（中英两套）；
// - 切 Tab 走 IndexedStack（保活 + 保留滚动位置），禁左右滑动（原版亦不可滑）。
library;

import 'package:material_ui/material_ui.dart';

import '../backup_service.dart';
import '../db.dart';
import '../design/components/section_header.dart';
import '../design/tokens.dart';
import '../feature_flags.dart';
import '../format.dart';
import '../l10n.dart';
import '../pages/accounts_page.dart';
import '../pages/charts_page.dart';
import '../pages/home_page.dart';
import '../rust/api.dart';
import '../theme_controller.dart';

/// 抽屉宽 320dp（规格 §1.2）。
const double _drawerWidth = 320;

/// 抽屉页头高 152dp（规格 §1）。
const double _drawerHeaderHeight = 152;

/// 抽屉菜单行高 48dp（原版实测 132px ≈ 48dp）。
const double _drawerItemHeight = 48;

/// 自动备份开关的配置键（WP-23 实装读写；此处只读，空 = 未开启 → 顶栏 ☁ 显示红点）。
const String _autoBackupKey = 'auto_backup';

/// 自动记账开关的配置键（WP-23 实装读写；空 = 未开启 → 抽屉「自动记账」显示提示点）。
const String _autoBookkeepingKey = 'auto_bookkeeping';

/// 首次使用时间戳的配置键（抽屉「已陪伴 N 天」基准；首次进入时写入）。
const String _firstUseKey = 'first_use_ms';

/// 应用外壳：三 Tab + 抽屉 + 顶栏 + FAB。
class AppShell extends StatefulWidget {
  const AppShell({super.key, this.initialIndex = 0});

  /// 初始 Tab（0 首页 / 1 账户 / 2 报表）。
  final int initialIndex;

  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell> with WidgetsBindingObserver {
  /// Tab：首页。
  static const int _tabHome = 0;

  /// Tab：账户。
  static const int _tabAccount = 1;

  /// Tab：报表。
  static const int _tabReport = 2;

  /// 三个 Tab 的保活 key（外壳经它们刷新当前 Tab）。
  final GlobalKey<HomePageState> _homeKey = GlobalKey<HomePageState>();
  final GlobalKey<AccountsPageState> _accountsKey =
      GlobalKey<AccountsPageState>();
  final GlobalKey<ChartsPageState> _chartsKey = GlobalKey<ChartsPageState>();
  final GlobalKey<ScaffoldState> _scaffoldKey = GlobalKey<ScaffoldState>();

  late int _index;

  /// 当前账本名（顶栏标题）。
  String _bookName = '';

  /// 自动备份是否已开启（☁ 红点）。
  bool _autoBackup = false;

  /// 自动记账是否已开启（抽屉「自动记账」提示点）。
  bool _autoBookkeeping = false;

  /// 回收站条目数（抽屉徽标）。
  int _recycleCount = 0;

  /// 已陪伴天数（抽屉页头）。
  int _daysTogether = 1;

  /// 报表顶栏标题（`2026-11` / `2026`，由图表页回调）。
  String _reportTitle = '';

  @override
  void initState() {
    super.initState();
    _index = widget.initialIndex.clamp(0, 2);
    _reportTitle = _monthTitleOf(DateTime.now());
    WidgetsBinding.instance.addObserver(this);
    _loadShellState();
    _autoBackupTick();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _autoBackupTick();
    }
  }

  /// 自动备份检查（WP-23b）：到期则后台静默备份，成功后刷新外壳红点。
  Future<void> _autoBackupTick() async {
    try {
      final ok = await BackupService.maybeAutoBackup();
      if (ok && mounted) await _loadShellState();
    } catch (_) {
      // 静默：失败原因留在备份页
    }
  }

  /// 外壳基础数据：账本名 / 备份开关 / 回收站计数 / 已陪伴天数。
  ///
  /// 从子页返回后也要再跑一次（可能切了账本、清空/新增了回收站内容、
  /// 或刚开启了自动备份）。
  Future<void> _loadShellState() async {
    try {
      final info = await ensureDb();
      final recycle = await listRecycle(bookId: info.bookId);
      final backup = await getConfig(key: _autoBackupKey);
      final autoBookkeeping = await getConfig(key: _autoBookkeepingKey);
      final days = await _daysTogetherSinceFirstUse();
      if (!mounted) return;
      setState(() {
        _bookName = info.bookName;
        _autoBackup = backup == '1';
        _autoBookkeeping = autoBookkeeping == '1';
        _recycleCount = recycle.details.length;
        _daysTogether = days;
      });
    } catch (_) {
      // 外壳信息失败不阻断首页/账户/报表本身；保持上一次值（首帧为默认值）。
    }
  }

  /// 「已陪伴 N 天」：以首次进入时间戳为基准，按本地自然日计（首日 = 1 天）。
  Future<int> _daysTogetherSinceFirstUse() async {
    final stored = await getConfig(key: _firstUseKey);
    final now = DateTime.now();
    var firstMs = int.tryParse(stored);
    if (firstMs == null || firstMs <= 0) {
      firstMs = now.millisecondsSinceEpoch;
      await setConfig(key: _firstUseKey, value: '$firstMs');
    }
    final first = DateTime.fromMillisecondsSinceEpoch(firstMs);
    final days =
        DateTime(
          now.year,
          now.month,
          now.day,
        ).difference(DateTime(first.year, first.month, first.day)).inDays +
        1;
    return days < 1 ? 1 : days;
  }

  /// 报表顶栏默认标题（真实标题由图表页 [ChartsPage.onTitleChanged] 覆盖）。
  String _monthTitleOf(DateTime t) => monthTitle(t.year, t.month);

  /// 切换 Tab：目标 Tab 重新拉一次数据（别的 Tab 里可能改过数据）。
  void _selectTab(int index) {
    setState(() => _index = index);
    if (index == _tabHome) {
      _homeKey.currentState?.reload();
    } else if (index == _tabAccount) {
      _accountsKey.currentState?.reload();
    } else {
      _chartsKey.currentState?.reload();
    }
  }

  /// push 子页并在返回后刷新当前 Tab 与外壳信息（沿用 WP-12 的 await + reload）。
  Future<void> _push(String route, {Object? arguments}) async {
    await Navigator.of(context).pushNamed(route, arguments: arguments);
    if (!mounted) return;
    await _refreshAll();
  }

  /// 子页返回后的统一刷新：外壳信息 + 首页 + 账户 + 报表
  /// （备份恢复会整库替换，三个常驻 Tab 都必须重新读取）。
  Future<void> _refreshAll() async {
    await _loadShellState();
    await _homeKey.currentState?.reload();
    await _accountsKey.currentState?.reload();
    await _chartsKey.currentState?.reload();
  }

  /// 抽屉项点击：先关抽屉再 push（原版：点击即进入并自动关闭抽屉）。
  void _onDrawerSelected(String route) {
    _scaffoldKey.currentState?.closeDrawer();
    _push(route);
  }

  @override
  Widget build(BuildContext context) {
    // 主题与显示设置（WP-21c）：导航顺序 / 底部导航显隐来自全局快照，改完立即生效。
    return ValueListenableBuilder<ThemeSettings>(
      valueListenable: ThemeController.instance.settings,
      builder: (BuildContext context, ThemeSettings settings, Widget? _) {
        final s = stringsOf(context);
        // 逻辑 Tab（_index：0 首页 / 1 账户 / 2 报表）→ 展示位置由 navOrder 决定：
        // IndexedStack 的 index 与 NavigationBar 的 selectedIndex 都是「位置」，不是逻辑 Tab。
        final navKeys = ThemeController.parseNavOrder(settings.navOrder);
        final position = navKeys.indexOf(_navKeyOf(_index));
        return Scaffold(
          key: _scaffoldKey,
          drawer: Drawer(
            width: _drawerWidth,
            child: _AppDrawer(
              daysTogether: _daysTogether,
              recycleCount: _recycleCount,
              autoBookkeepingEnabled: _autoBookkeeping,
              onSelected: _onDrawerSelected,
            ),
          ),
          appBar: _buildAppBar(s),
          body: IndexedStack(
            index: position < 0 ? 0 : position,
            children: <Widget>[for (final key in navKeys) _pageOf(key)],
          ),
          // 「记一笔」仅在首页 / 账户出现（规格 §1）。原版是 56dp 圆角方块 + 单个「＋」，
          // 不带文字（带两行文字会变高、压住流水，实测不符）。
          floatingActionButton: _index == _tabReport
              ? null
              : Padding(
                  // 底部导航隐藏时 FAB 上移 16dp：避免贴住系统手势区、压住内容末行。
                  padding: settings.bottomNavVisible
                      ? EdgeInsets.zero
                      : const EdgeInsets.only(bottom: Tokens.s16),
                  child: FloatingActionButton(
                    onPressed: () => _push('/create'),
                    tooltip: s.fabAdd,
                    child: const Icon(Icons.add, size: Tokens.iconLg),
                  ),
                ),
          // 底部导航显隐（WP-21c）：关闭时不渲染 NavigationBar（内容自动铺到底部）。
          bottomNavigationBar: settings.bottomNavVisible
              ? NavigationBar(
                  selectedIndex: position < 0 ? 0 : position,
                  onDestinationSelected: (int selected) =>
                      _selectTab(_tabIndexOf(navKeys[selected])),
                  destinations: <NavigationDestination>[
                    for (final key in navKeys) _destinationOf(key, s),
                  ],
                )
              : null,
        );
      },
    );
  }

  /// 逻辑 Tab → 导航键（navOrder 字符串里的取值）。
  static String _navKeyOf(int index) => switch (index) {
    _tabAccount => ThemeController.navKeyAccount,
    _tabReport => ThemeController.navKeyReport,
    _ => ThemeController.navKeyHome,
  };

  /// 导航键 → 逻辑 Tab。
  static int _tabIndexOf(String key) => switch (key) {
    ThemeController.navKeyAccount => _tabAccount,
    ThemeController.navKeyReport => _tabReport,
    _ => _tabHome,
  };

  /// 逻辑 Tab → 页面。三页的 State 类型与 GlobalKey 不变（[reload] / [openCreate] /
  /// [shift] / [onTitleChanged] 契约保持不变），只是按 navOrder 决定在 IndexedStack 里的位置。
  Widget _pageOf(String key) => switch (_tabIndexOf(key)) {
    _tabAccount => AccountsPage(key: _accountsKey, embedded: true),
    _tabReport => ChartsPage(
      key: _chartsKey,
      embedded: true,
      onTitleChanged: (title) {
        if (!mounted || title == _reportTitle) return;
        setState(() => _reportTitle = title);
      },
    ),
    _ => HomePage(key: _homeKey),
  };

  /// 导航键 → 底部导航项（图标 / 文案与原版一致）。
  NavigationDestination _destinationOf(String key, RstarStrings s) {
    return switch (key) {
      ThemeController.navKeyAccount => NavigationDestination(
        icon: const Icon(Icons.account_balance_wallet_outlined),
        selectedIcon: const Icon(Icons.account_balance_wallet),
        label: s.tabAccount,
      ),
      ThemeController.navKeyReport => NavigationDestination(
        icon: const Icon(Icons.pie_chart_outline),
        selectedIcon: const Icon(Icons.pie_chart),
        label: s.tabReport,
      ),
      _ => NavigationDestination(
        icon: const Icon(Icons.home_outlined),
        selectedIcon: const Icon(Icons.home),
        label: s.tabHome,
      ),
    };
  }

  /// 顶栏：首页 = ☰ + 账本名▾ + 🔍 + ☁；账户 = ☰ + 账户▾ + ⊕ + ◔；
  /// 报表 = ☰ + ‹ 2026-11 › + 选择账本（原版三个 Tab 顶栏各不相同）。
  PreferredSizeWidget _buildAppBar(RstarStrings s) {
    if (_index == _tabReport) return _reportAppBar(s);
    if (_index == _tabAccount) return _accountAppBar(s);
    final scheme = Theme.of(context).colorScheme;
    return AppBar(
      leading: IconButton(
        icon: const Icon(Icons.menu),
        tooltip: s.openDrawer,
        onPressed: () => _scaffoldKey.currentState?.openDrawer(),
      ),
      titleSpacing: 0,
      title: InkWell(
        onTap: () => _push('/books'),
        borderRadius: Tokens.br8,
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: Tokens.s8,
            vertical: Tokens.s4,
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Flexible(
                child: Text(
                  _bookName.isEmpty ? s.appName : _bookName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.titleLarge,
                ),
              ),
              const Icon(Icons.arrow_drop_down, size: Tokens.iconLg),
            ],
          ),
        ),
      ),
      actions: <Widget>[
        IconButton(
          icon: const Icon(Icons.search),
          tooltip: s.globalSearch,
          onPressed: () => _push('/search'),
        ),
        IconButton(
          tooltip: s.drawerBackup,
          onPressed: () => _push('/backup'),
          icon: Stack(
            clipBehavior: Clip.none,
            children: <Widget>[
              const Icon(Icons.cloud_outlined),
              if (!_autoBackup)
                Positioned(
                  right: 0,
                  top: 0,
                  child: Container(
                    width: Tokens.r8,
                    height: Tokens.r8,
                    decoration: BoxDecoration(
                      color: scheme.error,
                      shape: BoxShape.circle,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }

  /// 账户 Tab 顶栏：☰ + 「账户」▾ + ⊕ 新增账户 + ◔ 资产报表（原版同款）。
  PreferredSizeWidget _accountAppBar(RstarStrings s) {
    return AppBar(
      leading: IconButton(
        icon: const Icon(Icons.menu),
        tooltip: s.openDrawer,
        onPressed: () => _scaffoldKey.currentState?.openDrawer(),
      ),
      titleSpacing: 0,
      title: InkWell(
        onTap: () => _push('/books'),
        borderRadius: Tokens.br8,
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: Tokens.s8,
            vertical: Tokens.s4,
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Text(s.tabAccount, style: Theme.of(context).textTheme.titleLarge),
              const Icon(Icons.arrow_drop_down, size: Tokens.iconLg),
            ],
          ),
        ),
      ),
      actions: <Widget>[
        IconButton(
          icon: const Icon(Icons.add_circle_outline),
          tooltip: s.newAccount,
          onPressed: () => _accountsKey.currentState?.openCreate(),
        ),
        IconButton(
          icon: const Icon(Icons.pie_chart_outline),
          tooltip: s.accountReport,
          onPressed: () => _selectTab(_tabReport),
        ),
      ],
    );
  }

  /// 报表顶栏：☰ + `‹ 2026-11 ›` + 选择账本。
  PreferredSizeWidget _reportAppBar(RstarStrings s) {
    return AppBar(
      leading: IconButton(
        icon: const Icon(Icons.menu),
        tooltip: s.openDrawer,
        onPressed: () => _scaffoldKey.currentState?.openDrawer(),
      ),
      titleSpacing: 0,
      title: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          IconButton(
            icon: const Icon(Icons.chevron_left),
            tooltip: s.prevPeriod,
            onPressed: () => _chartsKey.currentState?.shift(-1),
          ),
          Text(_reportTitle, style: Theme.of(context).textTheme.titleLarge),
          IconButton(
            icon: const Icon(Icons.chevron_right),
            tooltip: s.nextPeriod,
            onPressed: () => _chartsKey.currentState?.shift(1),
          ),
        ],
      ),
      actions: <Widget>[
        IconButton(
          icon: const Icon(Icons.menu_book_outlined),
          tooltip: s.selectBook,
          onPressed: () => _push('/books'),
        ),
      ],
    );
  }
}

/// 左侧抽屉（规格 §1.2 原版实测顺序）。
///
/// 页头（Logo + 已陪伴 N 天）→ 自动记账 / 周期记账 / 报销管理 / 应收应付 / 设置
/// → 「数据」：数据备份与恢复 / 账单导入与导出 / 回收站 → 「产品」：帮助与反馈。
class _AppDrawer extends StatelessWidget {
  const _AppDrawer({
    required this.daysTogether,
    required this.recycleCount,
    required this.autoBookkeepingEnabled,
    required this.onSelected,
  });

  /// 已陪伴天数。
  final int daysTogether;

  /// 回收站条目数（0 = 不显示徽标）。
  final int recycleCount;

  /// 自动记账是否开启（未开启时该行显示提示点）。
  final bool autoBookkeepingEnabled;

  /// 条目点击（参数为目标路由）。
  final ValueChanged<String> onSelected;

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    return SafeArea(
      // 页面顶部不内缩：渐变页头铺到状态栏下（原版抽屉页头自屏幕顶部起）
      top: false,
      child: Column(
        children: <Widget>[
          _header(context, s),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.symmetric(vertical: Tokens.s8),
              children: <Widget>[
                _item(
                  context,
                  icon: Icons.auto_mode_outlined,
                  label: s.drawerAutoBookkeeping,
                  hint: !autoBookkeepingEnabled,
                  route: '/auto-bookkeeping',
                ),
                _item(
                  context,
                  icon: Icons.event_repeat_outlined,
                  label: s.drawerCycle,
                  route: '/cycles',
                ),
                _item(
                  context,
                  icon: Icons.receipt_outlined,
                  label: s.drawerReimburse,
                  route: '/reimburse',
                ),
                if (kShowUnfinishedEntries)
                  _item(
                    context,
                    icon: Icons.swap_vert_outlined,
                    label: s.drawerReceivable,
                    route: '/receivable',
                  ),
                _item(
                  context,
                  icon: Icons.settings_outlined,
                  label: s.drawerSettings,
                  route: '/settings',
                ),
                SectionHeader(
                  s.sectionData,
                  padding: const EdgeInsets.fromLTRB(
                    Tokens.s20,
                    Tokens.s12,
                    Tokens.s20,
                    Tokens.s4,
                  ),
                ),
                _item(
                  context,
                  icon: Icons.cloud_upload_outlined,
                  label: s.drawerBackup,
                  route: '/backup',
                ),
                _item(
                  context,
                  icon: Icons.import_export_outlined,
                  label: s.drawerImportExport,
                  route: '/import-export',
                ),
                _item(
                  context,
                  icon: Icons.delete_outline,
                  label: s.drawerRecycle,
                  badge: recycleCount > 0 ? '$recycleCount' : null,
                  route: '/recycle',
                ),
                if (kShowUnfinishedEntries) ...<Widget>[
                  SectionHeader(
                    s.sectionProduct,
                    padding: const EdgeInsets.fromLTRB(
                      Tokens.s20,
                      Tokens.s12,
                      Tokens.s20,
                      Tokens.s4,
                    ),
                  ),
                  _item(
                    context,
                    icon: Icons.help_outline,
                    label: s.drawerHelp,
                    route: '/help',
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// 抽屉页头（152dp 渐变 + 状态栏内缩，Logo + 应用名 + 已陪伴 N 天）。
  Widget _header(BuildContext context, RstarStrings s) {
    final topInset = MediaQuery.paddingOf(context).top;
    return Container(
      height: _drawerHeaderHeight + topInset,
      width: double.infinity,
      padding: EdgeInsets.fromLTRB(
        Tokens.s20,
        Tokens.s20 + topInset,
        Tokens.s20,
        Tokens.s20,
      ),
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: <Color>[Tokens.coverGradientStart, Tokens.coverGradientEnd],
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: MainAxisAlignment.end,
        children: <Widget>[
          Container(
            width: Tokens.avatarLg,
            height: Tokens.avatarLg,
            decoration: BoxDecoration(
              color: Tokens.onCover.withValues(alpha: Tokens.alphaMedium),
              borderRadius: Tokens.br12,
            ),
            child: const Icon(
              Icons.auto_awesome,
              size: Tokens.iconLg,
              color: Tokens.onCover,
            ),
          ),
          const SizedBox(height: Tokens.s12),
          Text(
            s.appName,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: Tokens.fontTitle,
              fontWeight: FontWeight.w600,
              color: Tokens.onCover,
            ),
          ),
          const SizedBox(height: Tokens.s4),
          Text(
            s.daysTogether(daysTogether),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: Tokens.fontCaption,
              color: Tokens.coverLabel,
            ),
          ),
        ],
      ),
    );
  }

  /// 抽屉菜单行（图标 + 标题 + 可选徽标 / 提示点）。
  Widget _item(
    BuildContext context, {
    required IconData icon,
    required String label,
    required String route,
    String? badge,
    bool hint = false,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: Tokens.s8),
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          onTap: () => onSelected(route),
          borderRadius: Tokens.br12,
          child: SizedBox(
            height: _drawerItemHeight,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: Tokens.s12),
              child: Row(
                children: <Widget>[
                  Icon(
                    icon,
                    size: Tokens.iconLg,
                    color: scheme.onSurfaceVariant,
                  ),
                  const SizedBox(width: Tokens.s12),
                  Expanded(
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleMedium,
                    ),
                  ),
                  if (hint)
                    Container(
                      width: Tokens.r8,
                      height: Tokens.r8,
                      decoration: BoxDecoration(
                        color: scheme.error,
                        shape: BoxShape.circle,
                      ),
                    ),
                  if (badge != null) ...<Widget>[
                    const SizedBox(width: Tokens.s8),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: Tokens.s8,
                        vertical: Tokens.s4,
                      ),
                      decoration: BoxDecoration(
                        color: scheme.errorContainer,
                        borderRadius: Tokens.brFull,
                      ),
                      child: Text(
                        badge,
                        style: TextStyle(
                          fontSize: Tokens.fontCaption,
                          color: scheme.onErrorContainer,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
