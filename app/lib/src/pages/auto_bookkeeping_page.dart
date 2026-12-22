// 自动记账设置页。
//
// 数据全部来自 bridge（`auto_settings` / `auto_apps` / `list_auto_details`）；
// 无障碍是否开启经平台通道读取系统设置（`PlatformChannel.isAccessibilityEnabled`）。
// 页面只负责展示与写配置，门控逻辑在 Rust 侧（`auto.rs::store_once`）。
//
// 主设置页负责分组摘要与开关；逐应用开关归规则管理页，草稿与历史记录
// 分别进入独立页面。测试注入合成网关，不加载原生库。
//
// 规格：`docs/ui-migration-v5/02-page-specs.md` §8。
library;

import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../amount.dart' show tryParseAmountText;
import '../currency.dart';
import '../design/components/app_card.dart';
import '../design/components/grouped_list_tile.dart';
import '../design/components/money_text.dart';
import '../design/components/picker_sheet.dart';
import '../design/components/section_header.dart';
import '../design/tokens.dart';
import '../format.dart' show two;
import '../l10n.dart';
import '../record/model/record_kind.dart';
import '../record/pickers/account_picker.dart';
import '../record/widgets/record_account_row.dart';
import '../record/widgets/record_amount_block.dart';
import '../record/widgets/record_field_feedback.dart';
import '../record/widgets/record_remark_row.dart';
import '../record/widgets/record_time_row.dart';
import '../rust/api.dart';
import 'auto/auto_bookkeeping_gateway.dart';
import 'auto/auto_bookkeeping_view.dart';
import 'auto/auto_diagnostics_page.dart';
import 'auto/auto_drafts_page.dart';
import 'auto/auto_rules_gateway.dart';
import 'auto/auto_rules_page.dart';
import 'auto/auto_saved_page.dart';
import 'auto/auto_subscription_gateway.dart';
import 'create/create_tabs.dart';
import 'create/record_model_adapters.dart';
import '../design/components/responsive_body.dart';

/// 编辑并确认草稿后的结果。
typedef AutoDraftEditedValues = ({
  int kind,
  int amountCents,
  int categoryId,
  int accountId,
  int targetAccountId,
  String remark,
  int timeMs,
});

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
    this.onConfirmEditedDraft,
  });

  /// 数据与写入边界（null = 真实实现）。
  final AutoBookkeepingGateway? gateway;

  /// 规则管理页网关（null = 真实实现；测试可注入）。
  final AutoRulesGateway? rulesGateway;

  /// 订阅页签网关（null = 真实实现；测试可注入）。
  final AutoSubscriptionGateway? subscriptionGateway;

  /// 编辑并确认草稿的提交回调（测试注入用；null = 生产走 bridge `autoConfirmDraft`）。
  final Future<void> Function(AutoDraftDto draft, AutoDraftEditedValues edited)?
  onConfirmEditedDraft;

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

  Future<bool> _confirmDraft(AutoDraftDto draft) async {
    if (_busy) return false;
    final s = stringsOf(context);
    final ok = await _write(
      action: () => _gateway.confirmDraft(draft),
      failureText: s.autoActionFailed,
    );
    if (ok && mounted) _toast(s.autoDraftConfirmed);
    if (!ok && mounted) _toast(s.autoActionFailed);
    return ok;
  }

  Future<bool> _discardDraft(AutoDraftDto draft) async {
    if (_busy) return false;
    final s = stringsOf(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(s.autoDraftDiscardTitle),
        content: Text(s.autoDraftDiscardBody),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(s.cancel),
          ),
          TextButton(
            style: TextButton.styleFrom(
              foregroundColor: Theme.of(ctx).colorScheme.error,
            ),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(s.autoDraftDiscardAction),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return false;
    final ok = await _write(
      action: () => _gateway.discardDraft(draft),
      failureText: s.autoActionFailed,
    );
    if (!ok && mounted) _toast(s.autoActionFailed);
    return ok;
  }

  Future<bool> _editAndConfirmDraft(AutoDraftDto draft) async {
    final data = _data;
    if (data == null || _busy) return false;
    final s = stringsOf(context);
    final edited = await showModalBottomSheet<AutoDraftEditedValues>(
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
      builder: (_) => _AutoDraftEditSheet(
        draft: draft,
        bookId: data.settings.bookId.toInt(),
        accounts: data.accounts,
      ),
    );
    if (edited == null || !mounted) return false;
    final ok = await _write(
      action: () async {
        final hook = widget.onConfirmEditedDraft;
        if (hook != null) {
          await hook(draft, edited);
          return;
        }
        if (widget.gateway == null) {
          await autoConfirmDraft(
            draftId: draft.id,
            kind: edited.kind,
            amountCents: edited.amountCents,
            categoryId: edited.categoryId,
            accountId: edited.accountId,
            targetAccountId: edited.targetAccountId,
            remark: edited.remark,
            occurredAtMs: edited.timeMs,
            nowMs: DateTime.now().millisecondsSinceEpoch,
            langTag: s is RstarStringsEn ? 'en' : 'zh',
          );
          return;
        }
        String nameOf(int id) {
          for (final a in data.accounts) {
            if (a.id.toInt() == id) return a.name;
          }
          return '';
        }

        await _gateway.confirmDraft(
          AutoDraftDto(
            id: draft.id,
            pkg: draft.pkg,
            kind: edited.kind,
            amountCents: edited.amountCents,
            timeMs: edited.timeMs,
            accountName: edited.accountId > 0
                ? nameOf(edited.accountId)
                : draft.accountName,
            targetName: edited.kind == 2 && edited.targetAccountId > 0
                ? nameOf(edited.targetAccountId)
                : draft.targetName,
            categoryName: draft.categoryName,
            note: edited.remark,
            createdMs: draft.createdMs,
          ),
        );
      },
      failureText: s.autoActionFailed,
    );
    if (ok && mounted) _toast(s.autoDraftConfirmed);
    if (!ok && mounted) _toast(s.autoActionFailed);
    return ok;
  }

  Future<void> _openDrafts() async {
    final data = _data;
    if (data == null || data.drafts.isEmpty) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext context) => AutoDraftsPage(
          drafts: data.drafts,
          onConfirmDraft: _confirmDraft,
          onDiscardDraft: _discardDraft,
          onEditAndConfirmDraft: _editAndConfirmDraft,
        ),
      ),
    );
    if (!mounted) return;
    await _load();
  }

  Future<void> _openSavedList() async {
    final data = _data;
    if (data == null || data.saved.isEmpty) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext context) =>
            AutoSavedPage(saved: data.saved, onOpenSaved: _openSavedAndReload),
      ),
    );
    if (!mounted) return;
    await _load();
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

  /// 打开规则管理页；返回后重读本页（规则页可能调整了逐应用开关）。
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
    await _openSavedAndReload(detail);
  }

  Future<List<DetailDto>?> _openSavedAndReload(DetailDto detail) async {
    await Navigator.of(context).pushNamed('/create', arguments: detail.id);
    if (!mounted) return null;
    await _load();
    return _data?.saved;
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
      return Scaffold(
        appBar: AppBar(title: Text(s.autoTitle)),
        body: ResponsiveBody(child: _loadBody(context, s)),
      );
    }
    final settings = data.settings;
    return Scaffold(
      appBar: AppBar(title: Text(s.autoTitle)),
      body: ResponsiveBody(
        child: RefreshIndicator(
          onRefresh: _refresh,
          child: AutoBookkeepingView(
            settings: settings,
            apps: _effectiveApps(data),
            drafts: data.drafts,
            saved: data.saved,
            books: data.books,
            accounts: data.accounts,
            accessibilityEnabled:
                _accessibilityOverride ?? data.accessibilityEnabled,
            notificationListenerEnabled:
                _notificationListenerOverride ??
                data.notificationListenerEnabled,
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
            onEditAndConfirmDraft: _editAndConfirmDraft,
            onOpenSaved: _openSaved,
            onOpenRules: _openRules,
            onOpenDrafts: _openDrafts,
            onOpenSavedList: _openSavedList,
          ),
        ),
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

/// 自动记账草稿「编辑并确认」底部表单（controller 生命周期随 State）。
class _AutoDraftEditSheet extends StatefulWidget {
  const _AutoDraftEditSheet({
    required this.draft,
    required this.bookId,
    required this.accounts,
  });

  final AutoDraftDto draft;
  final int bookId;
  final List<AccountDto> accounts;

  @override
  State<_AutoDraftEditSheet> createState() => _AutoDraftEditSheetState();
}

String _draftTimeLabel(int timeMs) {
  final t = DateTime.fromMillisecondsSinceEpoch(timeMs);
  return '${t.year}-${two(t.month)}-${two(t.day)} '
      '${two(t.hour)}:${two(t.minute)}';
}

class _AutoDraftEditSheetState extends State<_AutoDraftEditSheet> {
  late int _kind = widget.draft.kind.toInt().clamp(0, 2);
  late int _accountId = _matchAccountId(widget.draft.accountName);
  late int _targetAccountId = _matchAccountId(widget.draft.targetName);
  late int _timeMs = widget.draft.timeMs.toInt();
  final int _categoryId = 0;
  final TextEditingController _amount = TextEditingController();
  late final TextEditingController _remark = TextEditingController(
    text: widget.draft.note,
  );
  late final List<RecordAccount> _accounts = recordAccountsFromDto(
    widget.accounts,
  );
  final FocusNode _accountFocus = FocusNode();
  final FocusNode _transferFromFocus = FocusNode();
  final FocusNode _transferToFocus = FocusNode();
  final FocusNode _timeFocus = FocusNode();
  final FocusNode _remarkFocus = FocusNode();
  bool _prefilled = false;
  String? _error;

  EntryKind get _entryKind => switch (_kind) {
    1 => EntryKind.income,
    2 => EntryKind.transfer,
    _ => EntryKind.expense,
  };

  int _matchAccountId(String name) {
    final trimmed = name.trim();
    if (trimmed.isEmpty) return 0;
    for (final a in widget.accounts) {
      if (a.name.trim() == trimmed) return a.id.toInt();
    }
    return 0;
  }

  RecordAccount? _accountById(int id) {
    if (id == 0) return null;
    for (final a in _accounts) {
      if (a.id == id) return a;
    }
    return null;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_prefilled) return;
    _prefilled = true;
    _amount.text = moneyInputTextOf(
      widget.draft.amountCents.toInt(),
      currency: CurrencyScope.maybeCurrencyOf(context),
    );
  }

  @override
  void dispose() {
    _amount.dispose();
    _remark.dispose();
    _accountFocus.dispose();
    _transferFromFocus.dispose();
    _transferToFocus.dispose();
    _timeFocus.dispose();
    _remarkFocus.dispose();
    super.dispose();
  }

  Future<void> _pickAccount({
    required String title,
    required bool allowNone,
    required FocusNode returnFocus,
  }) async {
    final s = stringsOf(context);
    final picked = await AccountPickerSheet.show(
      context: context,
      accounts: _accounts,
      selectedId: _accountId,
      title: title,
      noneLabel: allowNone ? s.autoAccountNone : null,
      returnFocus: returnFocus,
    );
    if (picked == null || !mounted) return;
    setState(() {
      _accountId = picked.account?.id ?? 0;
      _error = null;
    });
  }

  Future<void> _pickTargetAccount() async {
    final s = stringsOf(context);
    final picked = await AccountPickerSheet.show(
      context: context,
      accounts: _accounts,
      selectedId: _targetAccountId,
      title: s.toAccount,
      returnFocus: _transferToFocus,
    );
    if (picked == null || !mounted) return;
    setState(() {
      _targetAccountId = picked.account?.id ?? 0;
      _error = null;
    });
  }

  void _submit() {
    final s = stringsOf(context);
    final decimals = CurrencyScope.maybeCurrencyOf(context)?.decimals ?? 2;
    final cents = tryParseAmountText(_amount.text, decimals: decimals);
    if (cents == null || cents <= 0) {
      setState(() => _error = s.amountMustBePositive);
      return;
    }
    if (_kind == 2 &&
        _accountId > 0 &&
        _targetAccountId > 0 &&
        _accountId == _targetAccountId) {
      setState(() => _error = s.msgSameAccounts);
      return;
    }
    Navigator.of(context).pop((
      kind: _kind,
      amountCents: cents,
      categoryId: _categoryId,
      accountId: _accountId,
      targetAccountId: _kind == 2 ? _targetAccountId : 0,
      remark: _remark.text.trim(),
      timeMs: _timeMs,
    ));
  }

  Widget _accountRow(RstarStrings s) {
    if (_kind == 2) {
      return RecordTransferAccountRow(
        rowKey: const ValueKey<String>('auto_draft_edit_transfer'),
        fromAccount: _accountById(_accountId),
        toAccount: _accountById(_targetAccountId),
        unselectedLabel: s.autoAccountNone,
        fromKey: const ValueKey<String>('auto_draft_edit_transfer_from'),
        toKey: const ValueKey<String>('auto_draft_edit_transfer_to'),
        fromFocusNode: _transferFromFocus,
        toFocusNode: _transferToFocus,
        onPickFrom: () => _pickAccount(
          title: s.fromAccount,
          allowNone: true,
          returnFocus: _transferFromFocus,
        ),
        onPickTo: _pickTargetAccount,
      );
    }
    final label = _kind == 0 ? s.payAccount : s.receiveAccount;
    return RecordAccountRow(
      rowKey: const ValueKey<String>('auto_draft_edit_account'),
      label: label,
      account: _accountById(_accountId),
      unselectedLabel: s.autoAccountNone,
      valueKey: const ValueKey<String>('auto_draft_edit_account_value'),
      focusNode: _accountFocus,
      onTap: () => _pickAccount(
        title: label,
        allowNone: true,
        returnFocus: _accountFocus,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final decimals = CurrencyScope.maybeCurrencyOf(context)?.decimals ?? 2;
    final scheme = Theme.of(context).colorScheme;
    return PickerSheet(
      scrollable: false,
      title: s.autoDraftEditAndConfirm,
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(s.cancel),
        ),
        FilledButton(
          key: const ValueKey<String>('auto_draft_edit_submit'),
          onPressed: _submit,
          child: Text(s.autoDraftConfirm),
        ),
      ],
      child: ListView(
        padding: const EdgeInsets.fromLTRB(
          Tokens.s16,
          0,
          Tokens.s16,
          Tokens.s24,
        ),
        children: <Widget>[
          SectionHeader(s.budgetTarget),
          AppCard(
            child: CreateTabs(
              labels: <String>[s.kindExpense, s.kindIncome, s.kindTransfer],
              selectedIndex: _kind,
              onChanged: (i) => setState(() {
                _kind = i;
                _error = null;
              }),
            ),
          ),
          const SizedBox(height: Tokens.s12),
          SectionHeader(s.sortByAmount),
          AppCard(
            padding: EdgeInsets.zero,
            child: RecordAmountBlock(
              kind: _entryKind,
              controller: _amount,
              inputKey: const ValueKey<String>('auto_draft_edit_amount'),
              keyboardType: TextInputType.numberWithOptions(
                decimal: decimals == 2,
              ),
              hintText: decimals == 0 ? '0' : '0.00',
              onChanged: (_) {
                if (_error != null) setState(() => _error = null);
              },
            ),
          ),
          if (widget.accounts.isNotEmpty) ...<Widget>[
            const SizedBox(height: Tokens.s12),
            AppCard(padding: EdgeInsets.zero, child: _accountRow(s)),
          ],
          const SizedBox(height: Tokens.s12),
          AppCard(
            padding: EdgeInsets.zero,
            child: RecordTimeRow(
              occurredMs: _timeMs,
              onChanged: (ms) => setState(() => _timeMs = ms),
              rowKey: const ValueKey<String>('auto_draft_edit_time'),
              valueKey: const ValueKey<String>('auto_draft_edit_time_value'),
              focusNode: _timeFocus,
              labelBuilder: (ms, _) => _draftTimeLabel(ms),
            ),
          ),
          const SizedBox(height: Tokens.s12),
          SectionHeader(s.remarkTitle),
          AppCard(
            padding: EdgeInsets.zero,
            child: RecordRemarkRow(
              remark: _remark.text,
              placeholder: s.remarkHint,
              rowKey: const ValueKey<String>('auto_draft_edit_remark_row'),
              controller: _remark,
              inputKey: const ValueKey<String>('auto_draft_edit_remark'),
              focusNode: _remarkFocus,
              onChanged: (_) {
                if (_error != null) setState(() => _error = null);
              },
            ),
          ),
          if (_error != null) ...<Widget>[
            const SizedBox(height: Tokens.s12),
            RecordFieldError(
              key: const ValueKey<String>('auto_draft_edit_error'),
              message: _error!,
              color: scheme.error,
            ),
          ],
        ],
      ),
    );
  }
}
