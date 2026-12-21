// R星记账（Rust 重写版）Flutter UI —— WP-12 主界面组（首页 / 记一笔 / 明细列表）。
//
// WP-11 最小闭环上扩展：FAB 记一笔、明细行点击进编辑、入口行挂真实/占位路由；
// 记一笔页（四档/键盘/分类/账户/时间/备注）与月视图明细页见 src/pages/。
//
// 红线（WP-12 / ADR-0016）：
// - Dart 侧禁直接写 SQL——一切数据经 `src/rust` 生成的 bridge API；
// - 金额一律 int 分、时间一律 int 毫秒 UTC（ADR-8）；
// - 业务文案集中在 src/l10n.dart 常量类（中英两套，模仿 rstar-core/i18n.rs）；
// - 旧 egui 代码零触碰；bridge 一律薄封装复用 storage。
library;

import 'dart:async' show unawaited;

import 'package:flutter/foundation.dart' show kDebugMode, visibleForTesting;
import 'package:flutter/services.dart' show SystemNavigator;
import 'package:material_ui/material_ui.dart';

import 'src/currency.dart';
import 'src/db.dart';
import 'src/format.dart';
import 'src/l10n.dart';
import 'src/migration_preview_dialog.dart';
import 'src/network_gate.dart';
import 'src/rust/api.dart'
    show
        AppInfo,
        BridgeError,
        MigrationPreviewDto,
        confirmMigration,
        getMigrationPreview;
import 'src/design/design_gallery_page.dart';
import 'src/design/theme.dart';
import 'src/pages/accounts_page.dart';
import 'src/pages/auto_bookkeeping_page.dart';
import 'src/pages/backup_page.dart';
import 'src/pages/books_page.dart';
import 'src/pages/budgets_page.dart';
import 'src/pages/calendar_page.dart';
import 'src/pages/categories_page.dart';
import 'src/pages/members_page.dart';
import 'src/pages/links_page.dart';
import 'src/pages/help_page.dart';
import 'src/pages/create_settings_page.dart';
import 'src/pages/home_settings_page.dart';
import 'src/pages/reminder_page.dart';
import 'src/pages/charts_page.dart';
import 'src/pages/cloud_page.dart';
import 'src/pages/cycles_page.dart';
import 'src/pages/db_rescue_page.dart';
import 'src/pages/list_page.dart';
import 'src/pages/create_page.dart';
import 'src/pages/import_export_page.dart';
import 'src/pages/receivable_page.dart';
import 'src/pages/recycle_page.dart';
import 'src/pages/reimburse_page.dart';
import 'src/pages/report_custom_page.dart';
import 'src/pages/search_page.dart';
import 'src/pages/settings_page.dart';
import 'src/photo_store.dart';
import 'src/platform/channel.dart';
import 'src/rust/frb_generated.dart';
import 'src/shell/app_shell.dart';
import 'src/theme_controller.dart';
import 'src/update/update_flow.dart';
import 'src/update/update_prompt_host.dart';
import 'src/widgets/date_time_overlay.dart';

/// `/create` 路由解析后的参数（兼容旧 `int` editId 与新 Map 传参）。
typedef CreateRouteArgs = ({int? editId, int? initialAccountId});

/// 解析 `/create` 路由参数：`int` 视为编辑明细 id；`Map` 读取可选 `editId` 与
/// `initialAccountId`；其余情况返回两者均为 null。
CreateRouteArgs parseCreateRouteArgs(Object? arguments) {
  if (arguments is int) {
    return (editId: arguments, initialAccountId: null);
  }
  if (arguments is Map) {
    final editId = arguments['editId'];
    final initialAccountId = arguments['initialAccountId'];
    return (
      editId: editId is int ? editId : null,
      initialAccountId: initialAccountId is int ? initialAccountId : null,
    );
  }
  return (editId: null, initialAccountId: null);
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // 初始化 FRB（加载 librstar_bridge.so，stem 由 codegen 生成）
  await RustLib.init();
  // 预热照片路径缓存：缩略图首帧即可同步解析；失败不阻塞启动。
  await refreshPhotoPathCacheFromPlatform();
  runApp(const RstarApp());
}

/// Zero-arg secondary entrypoint hosted inside the accessibility overlay window.
@pragma('vm:entry-point')
void dateTimeOverlayMain() => runDateTimeOverlayMain();

/// 应用根：Material 3 + 深浅色跟随系统（对照 FlClash 观感，ADR-0016）。
class RstarApp extends StatefulWidget {
  const RstarApp({super.key});

  @override
  State<RstarApp> createState() => _RstarAppState();
}

/// 启动闸门错误分类：绝不静默放行 `AppShell`。
enum _GateErrorKind { none, rescue, futureVersion, other }

/// 解析启动闸门错误消息，决定进入迁移确认 / 数据库救援 / 未来版本只读 / 普通重试页。
@visibleForTesting
String classifyStartupErrorMessage(Object error) {
  final msg = error is BridgeError ? error.message : '$error';
  if (msg.contains('MIGRATION_ERR:pending:')) return 'pending';
  if (msg.contains('RESCUE_ERR:') ||
      msg.contains('.rollback-incomplete') ||
      msg.contains('rollback_incomplete') ||
      msg.contains('rescue_blocked') ||
      msg.contains('rules_rescue_blocked')) {
    return 'rescue';
  }
  if (msg.contains('MIGRATION_ERR:future_version:')) return 'future_version';
  return 'other';
}

class _RstarAppState extends State<RstarApp> {
  /// Android 12+ 系统主色（ARGB）；null = 未取到/低版本。
  int? _systemAccent;

  /// 根迁移闸门是否已检查。
  bool _gateChecked = false;

  /// 是否处于 v12 待确认迁移状态。
  bool _pendingMigration = false;

  /// 启动闸门错误类别。
  _GateErrorKind _gateError = _GateErrorKind.none;

  /// 救援提示：启动错误是否明确涉及 `.rollback-incomplete`。
  bool _rescueRollbackHint = false;

  /// 救援提示：启动错误是否明确涉及规则待救援阻塞。
  bool _rescueRulesBlockedHint = false;

  /// 待确认迁移或救援的数据目录。
  String? _dbDir;

  /// 待确认迁移库的有效显示币种（用于预览金额小数位）。
  CurrencyInfo? _pendingCurrency;

  @override
  void initState() {
    super.initState();
    ThemeController.instance.settings.addListener(_syncDynamicAccent);
    _syncDynamicAccent();
    _checkMigrationGate();
  }

  /// DB 就绪后的统一收尾：先加载联网总开关并启动更新调度，再发布主界面就绪。
  ///
  /// 为什么必须先 await 再 setState：AppShell 挂载后立即跑启动提示（含首次
  /// FX 同意），若 gate 仍在 `_loading`，`enabled` 为 false 会把首次同意跳过。
  /// pendingMigration 时 DB 尚未就绪，不能 attach/读配置/启动调度。
  Future<void> _afterDbReady(AppInfo info) async {
    if (!mounted) return;
    final pending = info.pendingMigration;
    // 先记录分支字段但不发布就绪/不切主界面。
    _pendingMigration = pending;
    if (!pending) {
      // attach 内部吞读异常：读失败仍正常进应用、effective 关。
      await NetworkGate.instance.attachStoreAndReload();
      UpdateFlow.instance.start();
    }
    if (!mounted) return;
    final pendingCurrency = displayCurrencyForAppInfo(info);
    setState(() {
      _gateChecked = true;
      _pendingMigration = pending;
      _gateError = _GateErrorKind.none;
      _rescueRollbackHint = false;
      _rescueRulesBlockedHint = false;
      _dbDir = currentDbDir;
      _pendingCurrency = pending ? pendingCurrency : null;
    });
  }

  /// 启动前先打开数据库（或确认为 pending）：pending/错误态均不构建 AppShell。
  Future<void> _checkMigrationGate() async {
    try {
      final info = await ensureDb();
      await _afterDbReady(info);
    } catch (e) {
      unawaited(
        PlatformChannel.writeDiagLog('startup_gate err=${diagErrorSummary(e)}'),
      );
      if (!mounted) return;
      final msg = e is BridgeError ? e.message : '$e';
      final kind = classifyStartupErrorMessage(e);
      if (kind == 'pending') {
        setState(() {
          _gateChecked = true;
          _pendingMigration = true;
          _gateError = _GateErrorKind.none;
          _rescueRollbackHint = false;
          _rescueRulesBlockedHint = false;
          _dbDir = currentDbDir;
          _pendingCurrency = null;
        });
      } else if (kind == 'rescue') {
        setState(() {
          _gateChecked = true;
          _pendingMigration = false;
          _gateError = _GateErrorKind.rescue;
          _rescueRollbackHint =
              msg.contains('.rollback-incomplete') ||
              msg.contains('rollback_incomplete');
          _rescueRulesBlockedHint =
              msg.contains('rules_rescue_blocked') ||
              msg.contains('rescue_blocked');
          _dbDir = currentDbDir;
          _pendingCurrency = null;
        });
      } else if (kind == 'future_version') {
        setState(() {
          _gateChecked = true;
          _pendingMigration = false;
          _gateError = _GateErrorKind.futureVersion;
          _rescueRollbackHint = false;
          _rescueRulesBlockedHint = false;
          _pendingCurrency = null;
        });
      } else {
        setState(() {
          _gateChecked = true;
          _pendingMigration = false;
          _gateError = _GateErrorKind.other;
          _rescueRollbackHint = false;
          _rescueRulesBlockedHint = false;
          _pendingCurrency = null;
        });
      }
    }
  }

  Future<void> _onRescueCompleted(AppInfo info) async {
    syncCurrencySession(info);
    try {
      final reopened = await ensureDb();
      await refreshPhotoPathCacheFromPlatform();
      await _afterDbReady(reopened);
    } catch (_) {
      if (!mounted) return;
      await _retryStartupGate();
    }
  }

  Future<void> _retryStartupGate() async {
    if (!mounted) return;
    setState(() {
      _gateChecked = false;
      _gateError = _GateErrorKind.none;
      _rescueRollbackHint = false;
      _rescueRulesBlockedHint = false;
    });
    await _checkMigrationGate();
  }

  Future<void> _onMigrationConfirmed(String token) async {
    final dir = _dbDir;
    if (dir == null) return;
    // 直接透传首屏展示给用户的 preview.confirmToken，禁止在此重新拉取预览
    // 覆盖 sidecar（否则会架空 TOCTOU 防护）。
    // 原始错误原样抛出，由 MigrationPreviewDialog 在自己的 context 里本地化。
    if (token.isEmpty) {
      unawaited(
        PlatformChannel.writeDiagLog('migration_confirm stage=token err=empty'),
      );
      throw Exception(
        'MIGRATION_ERR:confirmation_required: missing confirm token',
      );
    }
    late final AppInfo reopened;
    try {
      final info = await confirmMigration(dir: dir, confirmToken: token);
      syncCurrencySession(info);
      reopened = await ensureDb();
      await refreshPhotoPathCacheFromPlatform();
    } catch (e) {
      unawaited(
        PlatformChannel.writeDiagLog(
          'migration_confirm stage=confirm err=${diagErrorSummary(e)}',
        ),
      );
      rethrow;
    }
    await _afterDbReady(reopened);
  }

  @override
  void dispose() {
    ThemeController.instance.settings.removeListener(_syncDynamicAccent);
    super.dispose();
  }

  void _syncDynamicAccent() {
    if (!ThemeController.instance.settings.value.dynamicTheme) return;
    if (_systemAccent != null) return;
    PlatformChannel.dynamicAccentColor().then((color) {
      if (!mounted || color == null || color == 0) return;
      setState(() => _systemAccent = color);
    });
  }

  @override
  Widget build(BuildContext context) {
    // 深色模式由 ThemeController 驱动（WP-21a）：设置页改动先落库再广播，
    // 这里监听快照并重建 MaterialApp → 浅色/深色/跟随系统全应用立即生效，重启保持。
    return ValueListenableBuilder<ThemeSettings>(
      valueListenable: ThemeController.instance.settings,
      builder: (BuildContext context, ThemeSettings settings, Widget? child) {
        final seed = settings.dynamicTheme && _systemAccent != null
            ? Color(_systemAccent!)
            : settings.seedColor == 0
            ? null
            : Color(settings.seedColor);
        return MaterialApp(
          title: 'R星记账',
          // 设计系统主题（WP-16 / ADR-0017）：深浅两套由 design/theme.dart 统一产出，
          // 页面禁止再自建 ThemeData；令牌见 design/tokens.dart。
          // 收支配色（WP-21c）：swap 写进主题扩展 AmountPalette，全应用金额色一起切换。
          theme: buildLightTheme(
            swapAmountColors: settings.amountColorSwap,
            seedColor: seed,
          ),
          darkTheme: buildDarkTheme(
            swapAmountColors: settings.amountColorSwap,
            seedColor: seed,
          ),
          // 深浅色：来自设置页（跟随系统 / 浅色 / 深色），默认跟随系统
          themeMode: settings.themeMode,
          // 字体缩放（B02）：五档固定字号用独立 `TextScaler.linear` 直接替换，
          // 绝不与系统倍率相乘叠加；仅明确选择「跟随系统」时用
          // `MediaQuery.withClampedTextScaling` 把系统无障碍倍率钳制在 0.85–2.0。
          //
          // 为什么放 builder 而不是包住 MaterialApp：builder 是 MaterialApp 内部、Navigator
          // 之上的钩子（WidgetsApp 用 `builder(context, routing)` 包住路由表），因此所有
          // 路由页、对话框、bottom sheet 都在这一层 MediaQuery 之下，一处设置全应用生效；
          // 包在 MaterialApp 外虽然今天也能被 `MediaQuery.of` 读到（由 View 提供），
          // 但覆盖层在 App 之外，后续任何局部 MediaQuery 都会把它挡掉，语义也更绕。
          builder: (BuildContext context, Widget? child) {
            if (!_gateChecked) {
              return const Scaffold(
                body: Center(child: CircularProgressIndicator()),
              );
            }
            if (_pendingMigration) {
              return _MigrationGatePage(
                dir: _dbDir,
                onConfirm: _onMigrationConfirmed,
                onQuit: () => SystemNavigator.pop(),
                currency: _pendingCurrency,
              );
            }
            if (_gateError == _GateErrorKind.rescue) {
              return DbRescuePage(
                dir: _dbDir ?? currentDbDir ?? '',
                rollbackIncompleteHint: _rescueRollbackHint,
                rulesRescueBlockedHint: _rescueRulesBlockedHint,
                onRetryStartup: _retryStartupGate,
                onContinueToApp: _onRescueCompleted,
                onQuit: () => SystemNavigator.pop(),
              );
            }
            if (_gateError != _GateErrorKind.none) {
              return _StartupErrorPage(
                kind: _gateError,
                onRetry: _retryStartupGate,
                onQuit: () => SystemNavigator.pop(),
              );
            }
            return ValueListenableBuilder<CurrencySession>(
              valueListenable: currencySessionController,
              builder: (BuildContext context, CurrencySession session, _) =>
                  CurrencyScope(
                    currency: session.currency,
                    legacyAuditReadOnly: session.legacyAuditReadOnly,
                    currencies: session.currencies,
                    catalogReady: session.catalogReady,
                    catalogFailed: session.catalogFailed,
                    child: _ScaledAppContent(
                      settings: settings,
                      child: child ?? const SizedBox.shrink(),
                    ),
                  ),
            );
          },
          // 证据采集用：`--dart-define=RSTAR_START_ROUTE=/design` 把 debug 包直接启动到指定路由；
          // 默认空串 → 走 '/'，release 行为不变（陈列页无法经 am start 传路由）。
          initialRoute: const String.fromEnvironment('RSTAR_START_ROUTE'),
          // Material 3 自带文案本地化（组件文案）；业务文案经 l10n.dart 双语表
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          supportedLocales: const [Locale('zh'), Locale('en')],
          // 应用语言（B03）：显式 `zh`/`en` 由设置页写入 `configs.app_language`；
          // `system` 时留空交给 localeListResolutionCallback 跟随系统，不支持语言回退中文。
          locale: switch (settings.appLanguage) {
            ThemeController.appLanguageZh => const Locale('zh'),
            ThemeController.appLanguageEn => const Locale('en'),
            _ => null,
          },
          localeListResolutionCallback:
              (List<Locale>? locales, Iterable<Locale> supportedLocales) =>
                  resolveAppLocale(
                    appLanguage: settings.appLanguage,
                    platformLocales: locales ?? const <Locale>[],
                  ),
          routes: {
            // '/' = 应用外壳（WP-17 / ADR-0017 D1）：抽屉 + 顶栏 + 三 Tab + FAB
            '/': (ctx) => const UpdatePromptHost(child: AppShell()),
            // /create：新建/编辑；arguments 可为明细 id(int) 或 Map{editId, initialAccountId}
            '/create': (ctx) {
              final args = parseCreateRouteArgs(
                ModalRoute.of(ctx)?.settings.arguments,
              );
              return CreatePage(
                editId: args.editId,
                initialAccountId: args.initialAccountId,
              );
            },
            '/list': (ctx) => const ListPage(),
            // 日历：账单月网格 + 支出热力 + 当日明细（F1-07）
            '/calendar': (ctx) => const CalendarPage(),
            // 管理页组（WP-13）：账户 / 分类 / 账本 / 图表
            '/charts': (ctx) => const ChartsPage(),
            '/accounts': (ctx) => const AccountsPage(),
            '/categories': (ctx) => CategoriesPage(
              initialDetailType: ModalRoute.of(ctx)?.settings.arguments as int?,
            ),
            '/members': (ctx) => const MembersPage(),
            '/links': (ctx) => const LinksPage(),
            '/reminder': (ctx) => const ReminderPage(),
            '/notifications': (ctx) => const ReminderPage(),
            '/help': (ctx) => const HelpPage(),
            '/create-settings': (ctx) => const CreateSettingsPage(),
            '/home-settings': (ctx) => const HomeSettingsPage(),
            '/books': (ctx) => const BooksPage(),
            // 功能页组（WP-14）：回收站 / 预算 / 周期账单 / 报销
            '/recycle': (ctx) => const RecyclePage(),
            '/budgets': (ctx) => const BudgetsPage(),
            '/cycles': (ctx) => const CyclesPage(),
            '/reimburse': (ctx) => const ReimbursePage(),
            // 设置（WP-21a）：大标题 + 入口卡片（release 9 项）；主题与显示为真实二级页。
            '/settings': (ctx) => const SettingsPage(),
            // 自定义报表（UI-07）：只存展示偏好，入口仅在设置页。
            '/report-custom': (ctx) => const ReportCustomPage(),
            // 外壳入口（WP-17）：P1/P2 未实装项统一落占位页（入口必须在、不崩溃）
            '/search': (ctx) => const SearchPage(),
            '/backup': (ctx) => const BackupPage(),
            '/import-export': (ctx) => const ImportExportPage(),
            '/cloud': (ctx) => const CloudPage(),
            '/auto-bookkeeping': (ctx) => const AutoBookkeepingPage(),
            '/receivable': (ctx) => const ReceivablePage(),
            // 设计系统陈列页（WP-16）：仅 debug 构建注册，release APK 无此入口
            if (kDebugMode) '/design': (ctx) => const DesignGalleryPage(),
          },
        );
      },
    );
  }
}

/// 解析应用实际 Locale（B03）：显式 `zh`/`en` 优先；`system` 取平台首选支持
/// 语言（zh / en），其余不支持语言回退中文。
@visibleForTesting
Locale resolveAppLocale({
  required String appLanguage,
  required Iterable<Locale> platformLocales,
}) {
  if (appLanguage == ThemeController.appLanguageZh) return const Locale('zh');
  if (appLanguage == ThemeController.appLanguageEn) return const Locale('en');
  for (final locale in platformLocales) {
    final code = locale.languageCode.toLowerCase();
    if (code == 'zh') return const Locale('zh');
    if (code == 'en') return const Locale('en');
  }
  return const Locale('zh');
}

/// 按 [ThemeSettings.fontScaleMode] 包裹根内容：系统档钳制、固定档独立替换。
@visibleForTesting
Widget buildScaledAppContent({
  required ThemeSettings settings,
  required Widget child,
}) {
  final fixedScale = settings.fixedFontScale;
  if (fixedScale != null) {
    return Builder(
      builder: (BuildContext context) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: TextScaler.linear(fixedScale)),
        child: child,
      ),
    );
  }
  return MediaQuery.withClampedTextScaling(
    minScaleFactor: ThemeController.fontScaleSystemMin,
    maxScaleFactor: ThemeController.fontScaleSystemMax,
    child: child,
  );
}

class _ScaledAppContent extends StatelessWidget {
  const _ScaledAppContent({required this.settings, required this.child});

  final ThemeSettings settings;
  final Widget child;

  @override
  Widget build(BuildContext context) =>
      buildScaledAppContent(settings: settings, child: child);
}

class _StartupErrorPage extends StatelessWidget {
  const _StartupErrorPage({
    required this.kind,
    required this.onRetry,
    required this.onQuit,
  });

  final _GateErrorKind kind;
  final Future<void> Function() onRetry;
  final VoidCallback onQuit;

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final (key, message, canRetry) = switch (kind) {
      _GateErrorKind.rescue => (
        const Key('startup-rescue-blocked-page'),
        s.startupRescueBlocked,
        true,
      ),
      _GateErrorKind.futureVersion => (
        const Key('startup-future-version-page'),
        s.migrationErrFutureVersion,
        false,
      ),
      _ => (const Key('startup-error-retry-page'), s.startupOpenFailed, true),
    };
    return PopScope(
      canPop: false,
      child: Scaffold(
        key: key,
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Text(message, textAlign: TextAlign.center),
                const SizedBox(height: 16),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  alignment: WrapAlignment.center,
                  children: <Widget>[
                    if (canRetry)
                      FilledButton(
                        key: const Key('startup-error-retry'),
                        onPressed: onRetry,
                        child: Text(s.retry),
                      ),
                    TextButton(
                      key: const Key('startup-error-quit'),
                      onPressed: onQuit,
                      child: Text(s.migrationDialogExit),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 根级 pending 迁移阻塞页：只加载预览并展示阻塞对话框，不构建 AppShell。
class _MigrationGatePage extends StatefulWidget {
  const _MigrationGatePage({
    required this.dir,
    required this.onConfirm,
    required this.onQuit,
    this.currency,
  });

  final String? dir;
  final Future<void> Function(String confirmToken) onConfirm;
  final VoidCallback onQuit;

  /// 待确认库的有效显示币种（null 时按作用域/两位兜底）。
  final CurrencyInfo? currency;

  @override
  State<_MigrationGatePage> createState() => _MigrationGatePageState();
}

class _MigrationGatePageState extends State<_MigrationGatePage> {
  MigrationPreviewDto? _preview;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final dir = widget.dir;
    if (dir == null) {
      if (mounted) setState(() => _error = 'migration_err');
      return;
    }
    try {
      final preview = await getMigrationPreview(dir: dir);
      if (mounted) setState(() => _preview = preview);
    } catch (e) {
      if (mounted) {
        setState(() => _error = migrationErrorText(e, stringsOf(context)));
      }
    }
  }

  Future<void> _handleConfirm() async {
    final preview = _preview;
    if (preview == null) return;
    try {
      await widget.onConfirm(preview.confirmToken);
    } catch (e) {
      final msg = e is BridgeError ? e.message : '$e';
      if (msg.contains('MIGRATION_ERR:preview_changed:')) {
        // 预览已变化：重新拉取并刷新界面，要求用户基于最新预览二次确认。
        final dir = widget.dir;
        if (dir != null) {
          try {
            final refreshed = await getMigrationPreview(dir: dir);
            if (mounted) setState(() => _preview = refreshed);
          } catch (_) {
            // 保留原错误交由对话框提示。
          }
        }
      }
      rethrow;
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final preview = _preview;
    return PopScope(
      canPop: false,
      child: Scaffold(
        body: Center(
          child: preview != null
              ? MigrationPreviewDialog(
                  preview: preview,
                  currency: widget.currency,
                  onConfirm: _handleConfirm,
                  onCancel: () async => widget.onQuit(),
                )
              : Column(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    if (_error == null)
                      Text(s.migrationDialogLoading)
                    else
                      Text(s.migrationDialogLoadFailed),
                    const SizedBox(height: 8),
                    if (_error != null)
                      TextButton(onPressed: _load, child: Text(s.retry)),
                  ],
                ),
        ),
      ),
    );
  }
}
