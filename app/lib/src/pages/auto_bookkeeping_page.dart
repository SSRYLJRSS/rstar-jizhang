// 自动记账设置页（UI-11）。
//
// 数据全部来自 bridge（`auto_settings` / `auto_apps` / `list_auto_details`）；
// 无障碍是否开启经平台通道读取系统设置（`PlatformChannel.isAccessibilityEnabled`）。
// 页面只负责展示与写配置，门控逻辑在 Rust 侧（`auto.rs::store_once`）。
//
// 展示层拆到 `auto/auto_bookkeeping_view.dart`，数据/写入走
// `auto/auto_bookkeeping_gateway.dart`；测试注入合成网关，不加载原生库。
//
// 规格：`docs/ui-migration-v5/02-page-specs.md` §8。
library;

import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../design/components/grouped_list_tile.dart';
import '../design/components/picker_sheet.dart';
import '../design/tokens.dart';
import '../l10n.dart';
import '../rust/api.dart';
import 'auto/auto_bookkeeping_gateway.dart';
import 'auto/auto_bookkeeping_view.dart';
import 'auto/auto_diagnostics_page.dart';
import 'auto/auto_rules_gateway.dart';
import 'auto/auto_rules_page.dart';
import 'auto/auto_subscription_gateway.dart';

/// 自动记账设置页。
class AutoBookkeepingPage extends StatefulWidget {
  /// 创建自动记账设置页。
  ///
  /// [gateway] 仅供测试注入；生产环境使用真实 bridge/平台通道实现。
  const AutoBookkeepingPage({
    super.key,
    this.gateway,
    this.rulesGateway,
    this.subscriptionGateway,
  });

  /// 数据与写入边界（null = 真实实现）。
  final AutoBookkeepingGateway? gateway;

  /// 规则管理页网关（null = 真实实现；测试可注入）。
  final AutoRulesGateway? rulesGateway;

  /// 订阅页签网关（null = 真实实现；测试可注入）。
  final AutoSubscriptionGateway? subscriptionGateway;

  @override
  State<AutoBookkeepingPage> createState() => _AutoBookkeepingPageState();
}

class _AutoBookkeepingPageState extends State<AutoBookkeepingPage>
    with WidgetsBindingObserver {
  late final AutoBookkeepingGateway _gateway =
      widget.gateway ?? const BridgeAutoBookkeepingGateway();

  AutoPageData? _data;
  bool _busy = false;
  String? _loadError;
  String? _actionError;

  // 开关写回期间先反映用户的点击，失败时回退到真实值。
  bool? _entryOverride;
  bool? _enabledOverride;
  bool? _pausedOverride;
  bool? _draftModeOverride;
  bool? _notifyOverride;
  final Map<String, bool> _appOverrides = <String, bool>{};
  bool? _accessibilityOverride;
  bool? _notificationListenerOverride;
  bool? _notificationConnectedOverride;
  bool? _notificationPermissionOverride;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _load();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 从系统无障碍/通知使用权/通知设置返回时重读真实状态（开关保存值不受影响）。
    if (state == AppLifecycleState.resumed) unawaited(_refresh());
  }

  Future<void> _load({bool clearOverrides = false}) async {
    try {
      final data = await _gateway.load();
      if (!mounted) return;
      setState(() {
        _data = data;
        _loadError = null;
        _accessibilityOverride = null;
        _notificationListenerOverride = null;
        _notificationConnectedOverride = null;
        if (clearOverrides) _clearOverrides();
      });
      unawaited(_requestNotificationPermissionOnce(data));
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loadError = stringsOf(context).loadFailed;
        if (clearOverrides) _clearOverrides();
      });
    }
  }

  /// 首次进入/权限未授予时申请一次；`notif_asked` 在原生侧持久化，避免反复弹。
  Future<void> _requestNotificationPermissionOnce(AutoPageData data) async {
    if (data.notificationPermissionGranted) return;
    final granted = await _gateway.requestNotificationPermissionOnce();
    if (!mounted) return;
    if (granted) setState(() => _notificationPermissionOverride = true);
  }

  void _clearOverrides() {
    _entryOverride = null;
    _enabledOverride = null;
    _pausedOverride = null;
    _draftModeOverride = null;
    _notifyOverride = null;
    _appOverrides.clear();
    _accessibilityOverride = null;
    _notificationListenerOverride = null;
    _notificationConnectedOverride = null;
    _notificationPermissionOverride = null;
  }

  Future<void> _refreshSystemAuth() async {
    try {
      final values = await Future.wait<bool>(<Future<bool>>[
        _gateway.isAccessibilityEnabled(),
        _gateway.isNotificationListenerEnabled(),
        _gateway.isNotificationListenerConnected(),
      ]);
      if (!mounted) return;
      setState(() {
        _accessibilityOverride = values[0];
        _notificationListenerOverride = values[1];
        _notificationConnectedOverride = values[2];
      });
    } catch (e) {
      // 读取失败保持原状态，用户可手动刷新。
      return;
    }
  }

  Future<void> _refresh() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await _load(clearOverrides: true);
      await _refreshSystemAuth();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 统一的写回流程：写回期间禁用重复提交；失败时回退临时值并在页面内提示。
  Future<bool> _write({
    required Future<void> Function() action,
    void Function()? revert,
    String? failureText,
  }) async {
    if (_busy) return false;
    setState(() {
      _busy = true;
      _actionError = null;
    });
    try {
      await action();
      await _load(clearOverrides: true);
      return true;
    } catch (e) {
      if (!mounted) return false;
      setState(() {
        revert?.call();
        _actionError = failureText ?? stringsOf(context).autoSaveFailed;
      });
      return false;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 通知栏总开关：轻量写路径，native 写成功即成功，不因整页刷新失败而回退。
  Future<void> _toggleEntry(bool value) async {
    if (_busy) return;
    final s = stringsOf(context);
    setState(() {
      _busy = true;
      _actionError = null;
      _entryOverride = value;
    });
    try {
      await _gateway.setEntryEnabled(value);
      if (!mounted) return;
      if (value) {
        final running = await _gateway.isAccessibilityRunning();
        if (!mounted) return;
        if (!running) _toast(s.autoEntryNeedService);
      } else {
        await _showEntryOffHint(s);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _entryOverride = null;
        _actionError = s.autoSaveFailed;
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 暂停/恢复：只挡新识别；写失败回退显示。
  Future<void> _togglePaused(bool paused) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _actionError = null;
      _pausedOverride = paused;
    });
    try {
      await _gateway.setPaused(paused);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _pausedOverride = null;
        _actionError = stringsOf(context).autoActionFailed;
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _openNotificationSettings() async {
    final s = stringsOf(context);
    final opened = await _gateway.openNotificationSettings();
    if (!mounted) return;
    if (!opened) setState(() => _actionError = s.autoActionFailed);
  }

  /// 关掉总开关后提示加入系统省电/后台白名单。
  ///
  /// 只在用户手动关闭时调用；升级默认开与状态同步不会走到这里。
  Future<void> _showEntryOffHint(RstarStrings s) async {
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(s.autoEntryOffTitle),
        content: Text(s.autoEntryOffBody),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text(s.ok),
          ),
        ],
      ),
    );
  }

  Future<void> _toggleEnabled(bool value) async {
    final data = _data;
    if (data == null || _busy) return;
    final settings = data.settings;
    setState(() => _enabledOverride = value);
    await _write(
      action: () async {
        await _gateway.saveSettings(
          enabled: value,
          notify: settings.notify,
          bookId: settings.bookId.toInt(),
          defaultAccountId: settings.defaultAccountId.toInt(),
          disabledApps: settings.disabledApps,
          draftMode: settings.draftMode,
        );
        // 真值在 Rust；这里同步卡片显示镜像，并清掉暂停（关→开与开→关都清）。
        await _gateway.setAutoEnabledMirror(value ? 1 : 0);
        await _gateway.clearPause();
      },
      revert: () => _enabledOverride = null,
    );
  }

  Future<void> _toggleDraftMode(bool value) async {
    final data = _data;
    if (data == null || _busy) return;
    final settings = data.settings;
    setState(() => _draftModeOverride = value);
    await _write(
      action: () => _gateway.saveSettings(
        enabled: settings.enabled,
        notify: settings.notify,
        bookId: settings.bookId.toInt(),
        defaultAccountId: settings.defaultAccountId.toInt(),
        disabledApps: settings.disabledApps,
        draftMode: value,
      ),
      revert: () => _draftModeOverride = null,
    );
  }

  Future<void> _toggleNotify(bool value) async {
    final data = _data;
    if (data == null || _busy) return;
    final settings = data.settings;
    setState(() => _notifyOverride = value);
    final saved = await _write(
      action: () => _gateway.saveSettings(
        enabled: settings.enabled,
        notify: value,
        bookId: settings.bookId.toInt(),
        defaultAccountId: settings.defaultAccountId.toInt(),
        disabledApps: settings.disabledApps,
        draftMode: settings.draftMode,
      ),
      revert: () => _notifyOverride = null,
    );
    // 打开通知时同样确保权限（用户可能先开通知后开总开关）
    if (saved && value) unawaited(_gateway.ensureNotificationPermission());
  }

  Future<void> _toggleApp(String key, bool value) async {
    final data = _data;
    if (data == null || _busy) return;
    setState(() => _appOverrides[key] = value);
    await _write(
      action: () => _gateway.setAppEnabled(key: key, enabled: value),
      revert: () => _appOverrides.remove(key),
    );
  }

  Future<void> _pickBook() async {
    final data = _data;
    if (data == null || _busy) return;
    final s = stringsOf(context);
    final picked = await PickerSheet.show<int>(
      context: context,
      title: s.autoBookTitle,
      child: ListView(
        shrinkWrap: true,
        children: <Widget>[
          for (final b in data.books)
            GroupedListTile(
              icon: Icons.menu_book_outlined,
              title: b.name,
              onTap: () => Navigator.of(context).pop<int>(b.id),
            ),
        ],
      ),
    );
    if (picked == null || !mounted) return;
    final settings = data.settings;
    await _write(
      action: () => _gateway.saveSettings(
        enabled: settings.enabled,
        notify: settings.notify,
        bookId: picked,
        // 换账本时默认账户回到「未设置」，由用户在支付页识别。
        defaultAccountId: 0,
        disabledApps: settings.disabledApps,
        draftMode: settings.draftMode,
      ),
    );
  }

  Future<void> _pickAccount() async {
    final data = _data;
    if (data == null || _busy) return;
    final s = stringsOf(context);
    final picked = await PickerSheet.show<int>(
      context: context,
      title: s.autoAccountTitle,
      child: ListView(
        shrinkWrap: true,
        children: <Widget>[
          GroupedListTile(
            icon: Icons.block_outlined,
            title: s.autoAccountNone,
            onTap: () => Navigator.of(context).pop<int>(-1),
          ),
          for (final a in data.accounts)
            GroupedListTile(
              icon: Icons.account_balance_wallet_outlined,
              title: a.name,
              onTap: () => Navigator.of(context).pop<int>(a.id),
            ),
        ],
      ),
    );
    if (picked == null || !mounted) return;
    final settings = data.settings;
    await _write(
      action: () => _gateway.saveSettings(
        enabled: settings.enabled,
        notify: settings.notify,
        bookId: settings.bookId.toInt(),
        defaultAccountId: picked < 0 ? 0 : picked,
        disabledApps: settings.disabledApps,
        draftMode: settings.draftMode,
      ),
    );
  }

  Future<void> _confirmDraft(AutoDraftDto draft) async {
    if (_busy) return;
    final s = stringsOf(context);
    final ok = await _write(
      action: () => _gateway.confirmDraft(draft),
      failureText: s.autoActionFailed,
    );
    if (ok && mounted) _toast(s.autoDraftConfirmed);
  }

  Future<void> _discardDraft(AutoDraftDto draft) async {
    if (_busy) return;
    await _write(
      action: () => _gateway.discardDraft(draft),
      failureText: stringsOf(context).autoActionFailed,
    );
  }

  /// 预览悬浮窗：服务未开启时明确提示，不谎称面板已弹出。
  Future<void> _preview() async {
    if (_busy) return;
    final s = stringsOf(context);
    setState(() {
      _busy = true;
      _actionError = null;
    });
    try {
      final shown = await _gateway.previewPanel();
      if (!mounted) return;
      if (!shown) {
        setState(() => _actionError = s.autoPreviewNeedService);
      } else {
        await _load();
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _actionError = s.autoPreviewNeedService);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _openAccessibility() async {
    final s = stringsOf(context);
    await _gateway.openAccessibilityServiceDetails();
    if (!mounted) return;
    await _refreshSystemAuth();
    if (!mounted) return;
    final enabled = _accessibilityOverride == true;
    final running = enabled && await _gateway.isAccessibilityRunning();
    if (enabled && !running) {
      _toast(s.autoServiceWaiting);
    }
  }

  /// 打开诊断页；返回后重读本页状态（诊断期间可能改过系统授权）。
  Future<void> _openDiagnostics() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext context) => const AutoDiagnosticsPage(),
      ),
    );
    if (!mounted) return;
    await _refreshSystemAuth();
  }

  /// 打开规则管理页；返回后重读本页（详情页可能重新开启了被关闭的应用）。
  Future<void> _openRules() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext context) => AutoRulesPage(
          rulesGateway: widget.rulesGateway,
          subscriptionGateway: widget.subscriptionGateway,
        ),
      ),
    );
    if (!mounted) return;
    await _refresh();
  }

  /// 跳系统「通知使用权限」；返回后由生命周期回调重读授权/连接状态。
  Future<void> _openNotificationListener() async {
    final s = stringsOf(context);
    final opened = await _gateway.openNotificationListenerSettings();
    if (!mounted) return;
    if (!opened) {
      setState(() => _actionError = s.autoActionFailed);
      return;
    }
    _toast(s.autoNotifOpened);
  }

  Future<void> _openSaved(DetailDto detail) async {
    await Navigator.of(context).pushNamed('/create', arguments: detail.id);
    if (!mounted) return;
    await _load();
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  List<AutoAppDto> _effectiveApps(AutoPageData data) {
    if (_appOverrides.isEmpty) return data.apps;
    return <AutoAppDto>[
      for (final app in data.apps)
        if (_appOverrides.containsKey(app.key))
          AutoAppDto(
            key: app.key,
            pkgs: app.pkgs,
            enabled: _appOverrides[app.key]!,
          )
        else
          app,
    ];
  }

  bool _isNonRmbBook(AutoPageData data, int bookId) {
    for (final book in data.books) {
      if (book.id == bookId) return book.legacyAuditReadOnly;
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final data = _data;
    if (data == null) {
      return Scaffold(appBar: AppBar(), body: _loadBody(context, s));
    }
    final settings = data.settings;
    return Scaffold(
      appBar: AppBar(),
      body: AutoBookkeepingView(
        settings: settings,
        apps: _effectiveApps(data),
        drafts: data.drafts,
        saved: data.saved,
        books: data.books,
        accounts: data.accounts,
        accessibilityEnabled:
            _accessibilityOverride ?? data.accessibilityEnabled,
        notificationListenerEnabled:
            _notificationListenerOverride ?? data.notificationListenerEnabled,
        notificationListenerConnected:
            _notificationConnectedOverride ??
            data.notificationListenerConnected,
        entryEnabled: _entryOverride ?? data.entryEnabled,
        paused: _pausedOverride ?? data.paused,
        notificationPermissionGranted:
            _notificationPermissionOverride ??
            data.notificationPermissionGranted,
        keepaliveChannelEnabled: data.keepaliveChannelEnabled,
        enabled: _enabledOverride ?? settings.enabled,
        draftMode: _draftModeOverride ?? settings.draftMode,
        notify: _notifyOverride ?? settings.notify,
        nonRmbBook: _isNonRmbBook(data, settings.bookId.toInt()),
        busy: _busy,
        error: _actionError ?? _loadError,
        onToggleEntry: _toggleEntry,
        onToggleEnabled: _toggleEnabled,
        onTogglePaused: _togglePaused,
        onToggleDraftMode: _toggleDraftMode,
        onToggleNotify: _toggleNotify,
        onToggleApp: _toggleApp,
        onOpenAccessibility: _openAccessibility,
        onOpenNotificationSettings: _openNotificationSettings,
        onOpenDiagnostics: _openDiagnostics,
        onOpenNotificationListener: _openNotificationListener,
        onRefresh: _refresh,
        onPreview: _preview,
        onPickBook: _pickBook,
        onPickAccount: _pickAccount,
        onConfirmDraft: _confirmDraft,
        onDiscardDraft: _discardDraft,
        onOpenSaved: _openSaved,
        onOpenRules: _openRules,
      ),
    );
  }

  Widget _loadBody(BuildContext context, RstarStrings s) {
    final theme = Theme.of(context);
    if (_loadError == null) {
      return const Center(child: CircularProgressIndicator());
    }
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(Tokens.s24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Text(
              s.loadFailed,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.error,
              ),
            ),
            const SizedBox(height: Tokens.s12),
            FilledButton.tonal(onPressed: _refresh, child: Text(s.retry)),
          ],
        ),
      ),
    );
  }
}
