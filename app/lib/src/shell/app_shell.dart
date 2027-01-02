// 应用外壳（WP-17 / ADR-0017 D1）：Scaffold + 左侧抽屉 + 顶栏 + IndexedStack 三 Tab
// + NavigationBar + 「记一笔」FAB。
//
// 结构 1:1 对照历史外壳与首页规格（内部文档已清理）：
//   Drawer(320dp) / AppBar(64dp) / body=IndexedStack(首页·账户·报表) / FAB(56dp) / NavigationBar(56dp)
//
// WP-21c：IndexedStack 与 NavigationBar 的排列顺序来自 `ThemeSettings.navOrder`
// （逻辑 Tab 固定 0 首页 / 1 账户 / 2 报表，展示位置由设置决定）；底部导航
// 始终渲染、只显示图标，不再提供隐藏开关。
//
// 纪律（ADR-0017 D4）：
// - 颜色 / 圆角 / 字号一律取 design/tokens.dart；本文件只保留**布局尺寸**私有常量
//   （抽屉 320dp、菜单行 48dp 等规格数值，tokens.dart 未登记，非颜色/圆角/字号）；
// - 业务文案全部经 l10n.dart（中英两套）；
// - 切 Tab 走 IndexedStack（保活 + 保留滚动位置），禁左右滑动（原版亦不可滑）。
library;

import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../cloud/backup_coordinator.dart';
import '../cloud/alipan_cloud.dart';
import '../cloud/backup_quick_sync.dart';
import '../cloud/cloud_restore.dart';
import '../cloud/cloud_restore_temp.dart';
import '../cloud/photo_sync.dart' show CloudFile;
import '../cloud/photo_sync_service.dart';
import '../cloud/photo_restore_service.dart';
import '../cloud/webdav_backend.dart';
import '../cloud/webdav_credentials.dart';
import '../currency.dart';
import '../cycle_runner.dart';
import '../db.dart';
import '../backup_settings.dart'
    show
        compareRstarBackupNamesNewestFirst,
        parseBackupFileNameMs,
        parseRstarBackupName;
import '../design/components/section_header.dart';
import '../design/tokens.dart';
import '../feature_flags.dart';
import '../format.dart';
import '../fx/fx_consent.dart';
import '../fx/fx_service.dart' show kFxConsentVersion;
import '../l10n.dart';
import '../network_gate.dart';
import '../reminder_planner.dart';
import '../pages/accounts_page.dart';
import '../pages/books/book_form_sheet.dart';
import '../photo_store.dart';
import '../platform/channel.dart';
import '../platform/storage_space.dart' show ensureStorageSpace;
import '../pages/charts_page.dart';
import '../pages/auto/rules_feed_scheduler.dart';
import '../pages/home_page.dart';
import '../pages/widgets/backup_confirm_dialogs.dart';
import '../rstar_restore_flow.dart' show commitRstarRestoreFromPath;
import '../rust/api.dart';
import '../theme_controller.dart';
import '../update/update_flow.dart';
import '../upgrade_notice.dart';

/// 抽屉宽 320dp（规格 §1.2）。
const double _drawerWidth = 320;

/// 抽屉菜单行高 48dp（原版实测 132px ≈ 48dp）。
const double _drawerItemHeight = 48;

/// 自动备份开关的配置键（WP-23 实装读写；此处只读，空 = 未开启 → 顶栏 ☁ 显示红点）。
const String _autoBackupKey = 'auto_backup';

/// 首页账名下拉按钮 Key（测试定位）。
const Key homeBookMenuKey = ValueKey<String>('home-book-menu');

/// 账本菜单项 Key（[bookId] 为账本 id）。
Key bookMenuItemKey(int bookId) =>
    ValueKey<String>('home-book-menu-item-$bookId');

/// 「管理账本」菜单项 Key。
const Key bookMenuManageKey = ValueKey<String>('home-book-menu-manage');

/// 「新增账本」菜单项 Key。
const Key bookMenuAddKey = ValueKey<String>('home-book-menu-add');

/// 账本菜单哨兵：进入账本管理页。
const int _bookMenuManage = -1;

/// 账本菜单哨兵：打开新增账本表单。
const int _bookMenuAdd = -2;

/// 快速同步「恢复云端」测试注入（null = 真实下载 + 共享恢复管线）。
///
/// 返回 true 表示恢复提交成功（游标由弹窗流程回写）。
@visibleForTesting
Future<bool> Function(BuildContext context, QuickSyncTargetResult choice)?
debugQuickSyncRestore;

/// 切换账本后统一刷新（先切库，再刷新外壳与首页/账户/报表）。
///
/// 生产把 [doSwitch] 接到 bridge `switchBook`、[refresh] 接到外壳 `_refreshAll`；
/// 测试注入记录器验证顺序，不触碰真实数据库。
Future<void> switchBookAndRefresh({
  required int bookId,
  required Future<void> Function(int bookId) doSwitch,
  required Future<void> Function() refresh,
}) async {
  await doSwitch(bookId);
  await refresh();
}

/// 启动一次性提示链：先展示本地升级提示，再在联网总开关已加载且开启时进入
/// FX 首次同意。
///
/// 为什么先查总开关：关闭/加载中/未就绪时既不该弹联网同意，也不能写
/// `fx_consent_version`/`fx_enabled`；挂载后调用可保证 gate 已结束加载，开启态
/// 不会被 `_loading` 误跳过。
@visibleForTesting
Future<void> showStartupNoticesSequence({
  required BuildContext context,
  required Future<void> Function() showUpgradeNotices,
  required Future<void> Function() showFxConsent,
  bool Function()? isNetworkEnabled,
}) async {
  try {
    await showUpgradeNotices();
    if (!context.mounted) return;
    if (!(isNetworkEnabled?.call() ?? NetworkGate.instance.enabled)) return;
    await showFxConsent();
  } catch (_) {
    // 启动提示失败不阻塞其余启动步骤。
  }
}

final Expando<Future<void>> _rulesFeedFlowByScheduler = Expando<Future<void>>(
  'rulesFeedFlow',
);

/// 规则联网生命周期流：启动/回前台时安装本地种子，再触发到期调度。
///
/// 按调度器单飞防重；联网只由联网总开关与每订阅自动更新开关控制。总开关
/// 关闭时仅跳过网络请求，本地种子仍可先安装。失败静默，不阻塞其余启动步骤。
@visibleForTesting
Future<void> runRulesFeedLifecycleFlow({
  required BuildContext context,
  required RulesFeedScheduler scheduler,
  bool isResume = false,
  bool Function()? isNetworkEnabled,
}) {
  final existing = _rulesFeedFlowByScheduler[scheduler];
  if (existing != null) return existing;
  final flow = _runRulesFeedLifecycleFlowInner(
    scheduler: scheduler,
    isResume: isResume,
    isNetworkEnabled: isNetworkEnabled,
  );
  _rulesFeedFlowByScheduler[scheduler] = flow;
  return flow.whenComplete(() {
    if (identical(_rulesFeedFlowByScheduler[scheduler], flow)) {
      _rulesFeedFlowByScheduler[scheduler] = null;
    }
  });
}

Future<void> _runRulesFeedLifecycleFlowInner({
  required RulesFeedScheduler scheduler,
  required bool isResume,
  bool Function()? isNetworkEnabled,
}) async {
  try {
    bool gateOn() => isNetworkEnabled?.call() ?? NetworkGate.instance.enabled;
    try {
      await scheduler.ensureOfficialSeedInstalled();
    } catch (_) {
      // 本地种子失败/占用不阻塞启动；后续仍按 gate 决定是否走联网路径。
    }
    if (!gateOn()) return;
    await (isResume ? scheduler.onResume() : scheduler.onLaunch());
  } catch (_) {
    // 规则联网调度失败不阻塞启动/恢复其余步骤。
  }
}

/// 「记一笔」悬浮球是否显示：仅首页（逻辑 Tab 0）。
///
/// 账户 Tab 顶栏已有「新建账户」，报表 Tab 没有全局记账入口；两页都不再显示
/// 全局悬浮球，避免与页内动作重复并遮住底部内容。
bool shellFabVisible(int tabIndex) => tabIndex == 0;

/// 首页顶栏账本名下拉：账本名 + 向下 chevron，最小触控高度 48dp。
///
/// 菜单顺序：现有账本（当前项 check，其他可切换）→「管理账本」→「新增账本」。
class HomeBookMenu extends StatelessWidget {
  /// 创建账本名下拉。
  const HomeBookMenu({
    super.key,
    required this.bookName,
    required this.books,
    required this.currentBookId,
    required this.onSelectBook,
    required this.onManageBooks,
    required this.onAddBook,
  });

  /// 当前账本名（顶栏显示）。
  final String bookName;

  /// 现有账本列表。
  final List<BookDto> books;

  /// 当前账本 id（用于 check 与去重切换）。
  final int currentBookId;

  /// 选择其他账本。
  final ValueChanged<int> onSelectBook;

  /// 进入账本管理页。
  final VoidCallback onManageBooks;

  /// 打开真实新增账本表单。
  final VoidCallback onAddBook;

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return PopupMenuButton<int>(
      key: homeBookMenuKey,
      tooltip: s.manageBooks,
      position: PopupMenuPosition.under,
      onSelected: (int value) {
        if (value == _bookMenuManage) {
          onManageBooks();
          return;
        }
        if (value == _bookMenuAdd) {
          onAddBook();
          return;
        }
        if (value != currentBookId) onSelectBook(value);
      },
      itemBuilder: (BuildContext context) => <PopupMenuEntry<int>>[
        for (final b in books)
          CheckedPopupMenuItem<int>(
            key: bookMenuItemKey(b.id.toInt()),
            value: b.id.toInt(),
            checked: b.isCurrent || b.id.toInt() == currentBookId,
            child: Text(b.name, maxLines: 1, overflow: TextOverflow.ellipsis),
          ),
        if (books.isNotEmpty) const PopupMenuDivider(),
        PopupMenuItem<int>(
          key: bookMenuManageKey,
          value: _bookMenuManage,
          child: Row(
            children: <Widget>[
              Icon(
                Icons.menu_book_outlined,
                size: Tokens.iconMd,
                color: scheme.onSurfaceVariant,
              ),
              const SizedBox(width: Tokens.s12),
              Text(s.manageBooks),
            ],
          ),
        ),
        PopupMenuItem<int>(
          key: bookMenuAddKey,
          value: _bookMenuAdd,
          child: Row(
            children: <Widget>[
              Icon(
                Icons.add,
                size: Tokens.iconMd,
                color: scheme.onSurfaceVariant,
              ),
              const SizedBox(width: Tokens.s12),
              Text(s.addBook),
            ],
          ),
        ),
      ],
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: Tokens.touchTarget),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: Tokens.s8),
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
              Icon(
                Icons.expand_more,
                size: Tokens.iconLg,
                color: scheme.onSurfaceVariant,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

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

  /// 当前账本 id（传给首页；变化时首页重建数据）。
  int _currentBookId = 0;

  /// 现有账本列表（首页账名下拉）。
  List<BookDto> _books = <BookDto>[];

  /// 自动备份是否已开启（☁ 红点）。
  bool _autoBackup = false;

  /// 报表顶栏标题（`2026-11` / `2026`，由图表页回调）。
  String _reportTitle = '';
  String _reportPresetLabel = '';
  bool _quickSyncDialogOpen = false;

  @override
  void initState() {
    super.initState();
    _index = widget.initialIndex.clamp(0, 2);
    _reportTitle = '';
    _reportPresetLabel = '';
    WidgetsBinding.instance.addObserver(this);
    // 日期/时间/时区改变（应用存活期间）→ 同一补跑处理器；更新检查同步重排
    // 检查点，时钟回拨/前跳后按新时间补查。
    PlatformChannel.onSystemDateChanged = () {
      unawaited(_runDueCycles());
      UpdateFlow.instance.onSystemTimeChanged();
    };
    // 顺序：先建/开库并落地账本上下文，再补跑到期周期，最后检查自动备份
    // （备份读配置依赖已打开的库；并行会撞上「数据库未打开」）。
    unawaited(_startupTasks());
    BackupCoordinator.instance.quickSyncState.addListener(_onQuickSyncState);
    _onQuickSyncState();
  }

  /// 启动序列：账本上下文 → 升级提示 → 自动镜像同步 → 周期补跑 → 自动备份。
  Future<void> _startupTasks() async {
    await _loadShellState();
    // 目录在库打开后加载；失败只记录可重试状态，不阻塞启动其余步骤。
    await currencySessionController.ensureCatalogLoaded();
    // 原生面板保存照片时由 Rust 创建/切换照片代；启动后刷新缓存，首页/明细才能立即解析新代。
    await refreshPhotoPathCacheFromPlatform();
    // 一次性升级提示不阻塞周期补跑/自动备份；两者串行展示，避免弹窗叠加。
    // 规则联网调度在启动提示之后执行，不阻塞其余启动步骤。
    unawaited(
      _showStartupNotices().then((_) => _runRulesFeedFlow(isResume: false)),
    );
    await _syncAutoMirror();
    await _runDueCycles();
    // 照片同步与提醒不等待自动备份/长上传完成：状态/网络都在后台，结果只进通知器。
    unawaited(PhotoSyncService.instance.onStartup());
    if (mounted) unawaited(ReminderPlanner.sync(stringsOf(context)));
    await _autoBackupTick();
  }

  /// 首次启动依次展示一次性提示（v11 升级提示 → 单币种口径提示 → 联网汇率隐私同意），
  /// 关闭后清除对应标记；串行 await 避免叠弹。
  Future<void> _showStartupNotices() {
    if (!mounted) return Future<void>.value();
    return showStartupNoticesSequence(
      context: context,
      showUpgradeNotices: () => showStartupUpgradeNotices(
        context: context,
        readConfig: (String key) => getConfig(key: key),
        writeConfig: (String key, String value) =>
            setConfig(key: key, value: value),
      ),
      showFxConsent: () => showFxConsentIfNeeded(
        context: context,
        acceptOnly: true,
        readConfig: (String key) => getConfig(key: key),
        loadSettings: fxGetSettings,
        acceptConsent: () => fxAcceptConsent(version: kFxConsentVersion),
        // 启动拒绝只需写 fx_enabled=0 并保留当前 URL/顺序；同意只写 consent，
        // 由 Rust 读取时自动派生 enabled=true。
        updateSettings:
            ({
              required bool enabled,
              required String selfHostUrl,
              required List<String> sourceOrder,
            }) => fxSetSettings(
              input: FxSettingsInput(
                enabled: enabled,
                selfHostUrl: selfHostUrl,
                sourceOrder: sourceOrder,
              ),
            ),
      ),
    );
  }

  Future<void>? _rulesFeedFlowInFlight;

  Future<void> _runRulesFeedFlow({required bool isResume}) {
    if (!mounted) return Future<void>.value();
    final existing = _rulesFeedFlowInFlight;
    if (existing != null) return existing;
    final flow = runRulesFeedLifecycleFlow(
      context: context,
      scheduler: rulesFeedScheduler,
      isResume: isResume,
    );
    _rulesFeedFlowInFlight = flow;
    return flow.whenComplete(() {
      if (identical(_rulesFeedFlowInFlight, flow)) {
        _rulesFeedFlowInFlight = null;
      }
    });
  }

  @override
  void dispose() {
    PlatformChannel.onSystemDateChanged = null;
    WidgetsBinding.instance.removeObserver(this);
    BackupCoordinator.instance.quickSyncState.removeListener(_onQuickSyncState);
    super.dispose();
  }

  void _onQuickSyncState() {
    if (!mounted || _quickSyncDialogOpen) return;
    if (BackupCoordinator.instance.quickSyncState.value?.firstChoice == null) {
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(_handleQuickSyncChoices());
    });
  }

  /// 快速同步二选一弹窗（B4）：恢复云端 / 保留本机覆盖 / 稍后处理。
  Future<void> _handleQuickSyncChoices() async {
    if (_quickSyncDialogOpen || !mounted) return;
    _quickSyncDialogOpen = true;
    try {
      while (mounted) {
        final choice =
            BackupCoordinator.instance.quickSyncState.value?.firstChoice;
        if (choice == null) break;
        final s = stringsOf(context);
        final targetName = choice.targetId == kBackupSyncTargetWebDav
            ? s.quickSyncTargetWebdav
            : s.quickSyncTargetAlipan;
        final remoteName = choice.result.remote?.name ?? '';
        final parsed = parseRstarBackupName(remoteName);
        final deviceName = parsed == null || parsed.deviceName.isEmpty
            ? s.appName
            : parsed.deviceName;
        final timeMs = parseBackupFileNameMs(remoteName);
        final timeText = timeMs != null && timeMs > 0
            ? localMmddHhmm(timeMs)
            : remoteName;
        final action = await showQuickSyncDecisionDialog(
          context: context,
          targetName: targetName,
          deviceName: deviceName,
          timeText: timeText,
        );
        if (!mounted) break;
        if (action == null || action == QuickSyncDialogAction.later) {
          BackupCoordinator.instance.acknowledgeRemoteRestoreChoice(choice);
          continue;
        }
        if (action == QuickSyncDialogAction.restore) {
          final injected = debugQuickSyncRestore;
          final ok = injected != null
              ? await injected(context, choice)
              : await _restoreRemoteQuickSync(choice);
          if (!mounted) break;
          if (!ok) {
            // 恢复失败/取消：保留待选择状态，退出本次循环避免立刻重弹。
            _toast(s.quickSyncRestoreFailed);
            break;
          }
          BackupCoordinator.instance.acknowledgeRemoteRestoreChoice(choice);
          await _refreshAll();
          continue;
        }
        // 保留本机覆盖：先按仅 Wi-Fi 口径尝试，需确认时弹移动网络确认。
        var result = await BackupCoordinator.instance
            .keepLocalQuickSyncOverride(choice: choice, allowCellular: false);
        if (!mounted) break;
        if (result.needsWifiConfirmation) {
          final confirmed = await showMobileUploadConfirmDialog(
            context: context,
            targetName: targetName,
          );
          if (!mounted) break;
          if (confirmed) {
            result = await BackupCoordinator.instance
                .keepLocalQuickSyncOverride(
                  choice: choice,
                  allowCellular: true,
                );
          }
        }
        if (!mounted) break;
        if (result.succeeded) {
          await _refreshAll();
          continue;
        }
        if (result.error.isNotEmpty) {
          _toast(userError(result.error, s, fallback: s.backupFailed));
        }
        break;
      }
    } finally {
      _quickSyncDialogOpen = false;
    }
  }

  /// 下载快速同步检测到的云端最新 `.rstar` 并走共享恢复管线；成功后回写游标。
  Future<bool> _restoreRemoteQuickSync(QuickSyncTargetResult choice) async {
    final remoteName = choice.result.remote?.name ?? '';
    String? dest;
    try {
      CloudFile? file;
      if (choice.targetId == kBackupSyncTargetWebDav) {
        final credentials = await const WebDavCredentialStore().load();
        if (credentials == null) return false;
        final backend = WebDavBackend.fromCredentials(credentials);
        final files = await backend.listV5BackupFiles();
        for (final candidate in files) {
          if (candidate.name == remoteName) {
            file = candidate;
            break;
          }
        }
        file ??= _latestRstarFile(files);
        if (file == null) return false;
        final temp = await CloudRestoreTemp.directory();
        await ensureStorageSpace(path: temp.path, requiredBytes: file.size);
        dest = await CloudRestoreTemp.allocate('rstar');
        await backend.download(file, dest);
      } else {
        final cloud = AlipanCloud();
        final files = await cloud.listV5BackupFiles();
        for (final candidate in files) {
          if (candidate.name == remoteName) {
            file = candidate;
            break;
          }
        }
        file ??= _latestRstarFile(files);
        if (file == null) return false;
        final temp = await CloudRestoreTemp.directory();
        await ensureStorageSpace(path: temp.path, requiredBytes: file.size);
        dest = await CloudRestoreTemp.allocate('rstar');
        await cloud.download(file, dest);
      }
      if (!mounted) return false;
      final targetPath = dest;
      final restoredName = file.name;
      final etag = file.etag;
      final outcome = await commitRstarRestoreFromPath(
        context: context,
        path: targetPath,
        name: restoredName,
        cloudPasswordHint: true,
        attachExternalPhotos: PhotoRestoreService.instance.attachExternalPhotos,
      );
      if (outcome.committed) {
        try {
          final remote = await BackupCoordinator.instance
              .remoteReadableSnapshot(
                targetId: choice.targetId,
                name: restoredName,
                etag: etag,
              );
          await BackupCoordinator.instance.recordRestoredRemote(
            targetId: choice.targetId,
            remote: remote,
            dirtySeq: await BackupQuickSync.readDirtySeq(),
          );
        } catch (_) {
          // 游标回写失败不推翻已成功的云端恢复。
        }
      }
      return outcome.committed;
    } catch (_) {
      return false;
    } finally {
      await cleanupTempFile(dest);
    }
  }

  CloudFile? _latestRstarFile(List<CloudFile> files) {
    final candidates = files
        .where((f) => f.name.toLowerCase().endsWith('.rstar'))
        .toList(growable: false);
    if (candidates.isEmpty) return null;
    final sorted = List<CloudFile>.of(candidates)
      ..sort((a, b) => compareRstarBackupNamesNewestFirst(a.name, b.name));
    return sorted.first;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_runRulesFeedFlow(isResume: true));
      unawaited(_syncAutoMirror());
      unawaited(_runDueCycles().then((_) => _autoBackupTick()));
      unawaited(refreshPhotoPathCacheFromPlatform());
      unawaited(PhotoSyncService.instance.onAppResume());
      final currency = currencySessionController.value;
      if (currency.catalogFailed && !currency.catalogReady) {
        unawaited(currencySessionController.ensureCatalogLoaded());
      }
      // 自定义每日提醒只在每次同步时排下一次；回前台重排，避免只响一天。
      if (mounted) unawaited(ReminderPlanner.sync(stringsOf(context)));
    }
  }

  /// 周期补跑（启动/回到前台；同一处理器可重复调用，Rust 侧推进 next_at 保持幂等）。
  ///
  /// 有新入账时刷新首页/账户/报表，避免三 Tab 继续显示补跑前的余额与图表。
  Future<void> _runDueCycles() async {
    final generated = await runDueCyclesForCurrentBook();
    if (generated <= 0 || !mounted) return;
    await _homeKey.currentState?.reload();
    await _accountsKey.currentState?.reload();
    await _chartsKey.currentState?.reload(invalidate: true);
  }

  /// 自动备份/快速同步检查（B3b）：统一调度器按间隔与防抖执行，成功后刷新外壳。
  Future<void> _autoBackupTick() async {
    try {
      final run = await BackupCoordinator.instance.onStartupOrResume();
      if (run.anySucceeded && mounted) await _loadShellState();
    } catch (_) {
      // 静默：失败原因留在备份页
    }
  }

  /// 把 Rust 的自动记账真值同步成卡片显示镜像（ADR-0069）。
  ///
  /// 启动、回前台、子页返回（含备份恢复）都走这里；Rust 不可用时镜像保持原值
  /// （通常是未知），卡片不会谎称「运行中」。镜像永不参与门控。
  Future<void> _syncAutoMirror() async {
    try {
      final now = DateTime.now();
      final settings = await autoSettings(
        nowMs: now.millisecondsSinceEpoch,
        utcOffsetMs: now.timeZoneOffset.inMilliseconds,
      );
      await PlatformChannel.setAutoEnabledMirror(settings.enabled ? 1 : 0);
      if (!settings.enabled) await PlatformChannel.clearAutoPause();
    } catch (_) {
      // 静默：镜像保持原值/未知；Rust 门控不受影响。
    }
  }

  /// 外壳基础数据：当前账本 / 账本列表 / 备份开关。
  ///
  /// 从子页返回后也要再跑一次（可能切了账本或刚开启了自动备份）。
  /// 账本上下文优先落地：即使列表或开关读取失败，也必须切到真实当前账本，
  /// 否则切换账本后首页仍可能停在旧账本数据上。
  Future<void> _loadShellState() async {
    try {
      final info = await ensureDb();
      List<BookDto>? books;
      bool? autoBackup;
      try {
        books = await listBooks();
      } catch (_) {
        // 账本列表失败不影响顶栏账本名与首页数据切换。
      }
      try {
        autoBackup = (await getConfig(key: _autoBackupKey)) == '1';
      } catch (_) {
        // 备份开关失败只影响 ☁ 红点，不影响账本上下文。
      }
      if (!mounted) return;
      setState(() {
        _bookName = info.bookName;
        _currentBookId = info.bookId.toInt();
        if (books != null) _books = books;
        if (autoBackup != null) _autoBackup = autoBackup;
      });
    } catch (_) {
      // 外壳信息失败不阻断首页/账户/报表本身；保持上一次值（首帧为默认值）。
    }
  }

  /// 切换 Tab：目标 Tab 重新拉一次数据（别的 Tab 里可能改过数据）。
  void _selectTab(int index) {
    setState(() => _index = index);
    if (index == _tabHome) {
      _homeKey.currentState?.reload();
    } else if (index == _tabAccount) {
      _accountsKey.currentState?.reload();
    } else {
      _chartsKey.currentState?.reload(invalidate: true);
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
  ///
  /// 账本变化时首页会因 [HomePage.bookId] 变化自行重载（清空旧账本数据），
  /// 这里不再重复 reload，避免同一账本被加载两次。
  Future<void> _refreshAll() async {
    final previousBookId = _currentBookId;
    await _loadShellState();
    // 子页返回（含库切换/恢复）补读总开关；不是恢复热路径的唯一挂点。
    await NetworkGate.instance.reload();
    await _syncAutoMirror();
    if (_currentBookId == previousBookId) {
      await _homeKey.currentState?.reload();
    }
    await _accountsKey.currentState?.reload();
    await _chartsKey.currentState?.reload(invalidate: true);
  }

  /// 首页账名下拉：调用真实 `switchBook` 并刷新外壳与三个 Tab。
  Future<void> _switchToBook(int bookId) async {
    if (bookId == _currentBookId) return;
    final s = stringsOf(context);
    try {
      await switchBookAndRefresh(
        bookId: bookId,
        doSwitch: (int id) async {
          final info = await switchBook(bookId: id);
          syncCurrencySession(info);
        },
        refresh: _refreshAll,
      );
    } catch (e) {
      if (!mounted) return;
      _toast(userError(e, s, fallback: s.msgSaveFailed));
    }
  }

  /// 首页账名下拉：打开真实的新增账本表单（复用账本管理页同一 widget）。
  ///
  /// `insertBook` 成功后按现有语义自动切到新账本；这里刷新外壳与各 Tab，
  /// 首页随即显示新账本的空态。失败由表单自己提示并保留输入。
  Future<void> _openAddBook() async {
    final s = stringsOf(context);
    final List<CurrencyDto> currencies;
    try {
      await ensureDb();
      currencies = await listCurrencies();
    } catch (e) {
      if (!mounted) return;
      _toast(userError(e, s, fallback: s.loadFailed));
      return;
    }
    if (!mounted) return;
    final created = await showModalBottomSheet<bool>(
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
      builder: (_) => BookFormSheet(currencies: currencies),
    );
    if (created == true && mounted) await _refreshAll();
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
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
            child: AppDrawer(onSelected: _onDrawerSelected),
          ),
          appBar: _buildAppBar(s),
          body: IndexedStack(
            index: position < 0 ? 0 : position,
            children: <Widget>[for (final key in navKeys) _pageOf(key)],
          ),
          // 「记一笔」仅在首页出现（规格 §1；账户 / 报表各有自己的页内动作）。
          // 原版是 56dp 圆角方块 + 单个「＋」，不带文字（带两行文字会变高、压住流水，实测不符）。
          floatingActionButton: !shellFabVisible(_index)
              ? null
              : FloatingActionButton(
                  onPressed: () => _push('/create'),
                  tooltip: s.fabAdd,
                  child: const Icon(Icons.add, size: Tokens.iconLg),
                ),
          // 底部导航固定常显、只显示图标（需求：中文文案隐藏，绝不自动收起）。
          bottomNavigationBar: NavigationBar(
            selectedIndex: position < 0 ? 0 : position,
            labelBehavior: NavigationDestinationLabelBehavior.alwaysHide,
            onDestinationSelected: (int selected) =>
                _selectTab(_tabIndexOf(navKeys[selected])),
            destinations: <NavigationDestination>[
              for (final key in navKeys) _destinationOf(key, s),
            ],
          ),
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
      onPresetChanged: (preset) {
        if (!mounted) return;
        final s = stringsOf(context);
        setState(() {
          _reportPresetLabel = preset == ReportPreset.merchant
              ? s.reportPresetMerchant
              : s.reportPresetPersonal;
        });
      },
    ),
    _ => HomePage(
      key: _homeKey,
      bookId: _currentBookId,
      onSwitchTab: (route) {
        if (route == '/accounts') {
          _selectTab(_tabAccount);
        } else if (route == '/charts') {
          _selectTab(_tabReport);
        }
      },
    ),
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

  /// 顶栏：首页 = ☰ + 账本名▾（下拉切换/管理/新增）+ 🔍 + ☁；
  /// 账户 = ☰ + 账本名▾ + ⊕（资产报表入口与底部导航重复，已删除）；
  /// 报表 = ☰ + 报表 · 预设▾（原版三个 Tab 顶栏各不相同）。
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
      title: HomeBookMenu(
        bookName: _bookName.isEmpty ? s.appName : _bookName,
        books: _books,
        currentBookId: _currentBookId,
        onSelectBook: _switchToBook,
        onManageBooks: () => _push('/books'),
        onAddBook: _openAddBook,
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

  /// 账户 Tab 顶栏：☰ + 账本名▾（与首页同一菜单）+ ⊕ 新建账户。
  ///
  /// 账本名 ▾ 直接复用 [HomeBookMenu]：标题显示当前账本并可切换，不再用固定的
  /// 「账户」文案冒充可点入口；资产报表图标已删除（底部导航同义）。
  PreferredSizeWidget _accountAppBar(RstarStrings s) {
    return AppBar(
      leading: IconButton(
        icon: const Icon(Icons.menu),
        tooltip: s.openDrawer,
        onPressed: () => _scaffoldKey.currentState?.openDrawer(),
      ),
      titleSpacing: 0,
      title: HomeBookMenu(
        bookName: _bookName.isEmpty ? s.appName : _bookName,
        books: _books,
        currentBookId: _currentBookId,
        onSelectBook: _switchToBook,
        onManageBooks: () => _push('/books'),
        onAddBook: _openAddBook,
      ),
      actions: <Widget>[
        IconButton(
          icon: const Icon(Icons.add_circle_outline),
          tooltip: s.newAccount,
          onPressed: () => _accountsKey.currentState?.openCreate(),
        ),
      ],
    );
  }

  /// 报表顶栏：☰ + 「报表 · 个人/商家 ▾」（点击切换预设）；日期条在页面内容顶部，
  /// 不再被左侧菜单挤压而偏移（ADR-0052）。
  PreferredSizeWidget _reportAppBar(RstarStrings s) {
    final label = _reportPresetLabel.isEmpty
        ? s.reportPresetPersonal
        : _reportPresetLabel;
    return AppBar(
      leading: IconButton(
        icon: const Icon(Icons.menu),
        tooltip: s.openDrawer,
        onPressed: () => _scaffoldKey.currentState?.openDrawer(),
      ),
      titleSpacing: 0,
      title: InkWell(
        onTap: () => _chartsKey.currentState?.openPresetPicker(),
        borderRadius: Tokens.br8,
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: Tokens.s8,
            vertical: Tokens.s4,
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              // 320dp 下加了右侧「+」后标题必须可收缩，否则 Row 溢出。
              Flexible(
                child: Text(
                  s.tabReport,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.titleLarge,
                ),
              ),
              Flexible(
                child: Text(
                  ' · $label',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.titleMedium?.copyWith(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
              const Icon(Icons.arrow_drop_down, size: Tokens.iconLg),
            ],
          ),
        ),
      ),
      actions: <Widget>[
        IconButton(
          icon: const Icon(Icons.add),
          tooltip: s.settingsReportCustomTitle,
          onPressed: () => _push('/report-custom'),
        ),
      ],
    );
  }
}

/// 左侧抽屉（v5.2 UI-03）：顶部只保留简洁产品标识（平坦表面、无渐变），
/// 下面是功能导航与设置；不再重复账本名 / 切换账本 / 本月结余。
///
/// 顺序：自动记账 / 周期记账 / 报销管理 / 应收应付（门控）/ 设置
/// → 「数据」：数据备份与恢复 / 账单导入与导出 / 回收站 → 「产品」：帮助与反馈（门控）。
class AppDrawer extends StatelessWidget {
  /// 创建抽屉。
  const AppDrawer({
    super.key,
    required this.onSelected,
    this.showUnfinished = kShowUnfinishedEntries,
  });

  /// 条目点击（参数为目标路由）。
  final ValueChanged<String> onSelected;

  /// 是否显示未完成入口（release 默认关闭，见 ADR-0036）。
  final bool showUnfinished;

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    return SafeArea(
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
                  route: '/recycle',
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// 抽屉页头：平坦表面 + 产品标识（无渐变、无账本摘要、无装饰角标）。
  Widget _header(BuildContext context, RstarStrings s) {
    final theme = Theme.of(context);
    final topInset = MediaQuery.paddingOf(context).top;
    return Padding(
      padding: EdgeInsets.fromLTRB(
        Tokens.s20,
        topInset + Tokens.s20,
        Tokens.s20,
        Tokens.s12,
      ),
      child: Row(
        children: <Widget>[
          // 品牌标识与桌面图标同源（RP-35）；白底圆标与图标底色一致
          ClipOval(
            child: Image.asset(
              'assets/brand/app_icon.png',
              width: Tokens.avatarLg,
              height: Tokens.avatarLg,
              cacheWidth: 88,
              fit: BoxFit.cover,
            ),
          ),
          const SizedBox(width: Tokens.s12),
          Expanded(
            child: Text(
              s.appName,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.titleLarge,
            ),
          ),
        ],
      ),
    );
  }

  /// 抽屉菜单行（中性功能图标 + 标题）。
  Widget _item(
    BuildContext context, {
    required IconData icon,
    required String label,
    required String route,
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
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
