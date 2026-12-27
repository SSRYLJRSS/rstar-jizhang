// 自动记账诊断页（B1a）：在手机上回答「刚才那笔为什么没记」。
//
// 数据边界在 `auto_diagnostics_gateway.dart`：系统状态/按包结果码来自平台通道，
// 最近账单与草稿复用 bridge。页面只展示时间/金额/账户/分类/来源与计数/枚举，
// 不显示页面原文、商户或备注全文，也不改写任何判重/解析/入库逻辑。
library;

import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../design/components/app_card.dart';
import '../../design/components/empty_state.dart';
import '../../design/components/grouped_list_tile.dart';
import '../../design/components/money_text.dart';
import '../../design/components/section_header.dart';
import '../../design/tokens.dart';
import '../../format.dart';
import '../../l10n.dart';
import 'auto_app_names.dart';
import 'auto_diagnostics_gateway.dart';
import '../../design/components/responsive_body.dart';

/// 结果码 → 文案（0..5；未知值带出原码，便于与 `rstar_diag.log` 对账）。
String autoResultLabel(RstarStrings s, int code) => switch (code) {
  0 => s.autoResultNotRecognized,
  1 => s.autoResultStored,
  2 => s.autoResultDrafted,
  3 => s.autoResultDuplicate,
  4 => s.autoResultDisabled,
  5 => s.autoResultSkippedTransfer,
  _ => s.autoResultUnknown(code),
};

/// 结果码 + 数值（列表行展示；数值是跨语言契约，保留便于核对日志）。
String autoResultText(RstarStrings s, int code) => code >= 0 && code <= 5
    ? '${autoResultLabel(s, code)} · $code'
    : autoResultLabel(s, code);

/// 自动记账诊断页。
class AutoDiagnosticsPage extends StatefulWidget {
  /// 创建诊断页。
  ///
  /// [gateway] 仅供测试注入；生产环境使用真实 bridge/平台通道实现。
  const AutoDiagnosticsPage({super.key, this.gateway});

  /// 数据与操作边界（null = 真实实现）。
  final AutoDiagnosticsGateway? gateway;

  @override
  State<AutoDiagnosticsPage> createState() => _AutoDiagnosticsPageState();
}

class _AutoDiagnosticsPageState extends State<AutoDiagnosticsPage>
    with WidgetsBindingObserver {
  late final AutoDiagnosticsGateway _gateway =
      widget.gateway ?? const BridgeAutoDiagnosticsGateway();

  AutoDiagnosticsData? _data;
  String? _error;
  bool _exporting = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_load());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 从系统设置返回后重读授权/连接状态。
    if (state == AppLifecycleState.resumed) unawaited(_load());
  }

  Future<void> _load() async {
    try {
      final data = await _gateway.load();
      if (!mounted) return;
      setState(() {
        _data = data;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      final s = stringsOf(context);
      setState(() => _error = userError(e, s, fallback: s.loadFailed));
    }
  }

  Future<void> _openAccessibility() async {
    await _gateway.openAccessibilitySettings();
    if (!mounted) return;
    await _load();
  }

  Future<void> _openNotification() async {
    await _gateway.openNotificationListenerSettings();
    if (!mounted) return;
    await _load();
  }

  /// 导出 = 原生复制到 cache → 用户选位置另存；成功/失败都给明确文案。
  Future<void> _export() async {
    if (_exporting) return;
    final s = stringsOf(context);
    setState(() => _exporting = true);
    try {
      final exported = await _gateway.exportLog();
      if (!mounted) return;
      if (exported.noLog) {
        _toast(s.autoDiagExportNoLog);
        return;
      }
      if (!exported.ok) {
        _toast(s.autoDiagExportFailed);
        return;
      }
      final saved = await _gateway.saveFileAs(exported.path!, 'rstar_diag.log');
      if (!mounted) return;
      _toast(saved ? s.autoDiagExportDone : s.autoDiagExportSaveFailed);
    } catch (e) {
      if (!mounted) return;
      _toast(s.autoDiagExportFailed);
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final data = _data;
    return Scaffold(
      appBar: AppBar(
        title: Text(s.autoDiagTitle),
        actions: <Widget>[
          IconButton(
            onPressed: _load,
            tooltip: s.refresh,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: ResponsiveBody(
        child: data == null
            ? _loadBody(context, s)
            : ListView(
                padding: const EdgeInsets.fromLTRB(
                  Tokens.s16,
                  Tokens.s8,
                  Tokens.s16,
                  Tokens.s32,
                ),
                children: <Widget>[
                  if (_error != null) ...<Widget>[
                    _errorCard(context, _error!),
                    const SizedBox(height: Tokens.s12),
                  ],
                  SectionHeader(s.autoDiagSystemTitle),
                  _systemCard(context, s, data),
                  SectionHeader(s.autoDiagRecentTitle),
                  _recentCard(context, s, data),
                  SectionHeader(s.autoDiagAppsTitle),
                  _appsCard(context, s, data),
                  const SizedBox(height: Tokens.s16),
                  _exportCard(context, s),
                ],
              ),
      ),
    );
  }

  Widget _loadBody(BuildContext context, RstarStrings s) {
    if (_error == null) {
      return const Center(child: CircularProgressIndicator());
    }
    final theme = Theme.of(context);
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
            FilledButton.tonal(onPressed: _load, child: Text(s.retry)),
          ],
        ),
      ),
    );
  }

  Widget _errorCard(BuildContext context, String message) {
    final scheme = Theme.of(context).colorScheme;
    return AppCard(
      padding: const EdgeInsets.all(Tokens.s12),
      child: Row(
        children: <Widget>[
          Icon(Icons.error_outline, size: Tokens.iconMd, color: scheme.error),
          const SizedBox(width: Tokens.s8),
          Expanded(
            child: Text(
              message,
              style: Theme.of(context).textTheme.bodyMedium
                  ?.copyWith(color: scheme.error),
            ),
          ),
        ],
      ),
    );
  }

  Widget _systemCard(
    BuildContext context,
    RstarStrings s,
    AutoDiagnosticsData data,
  ) {
    final tool = data.accessibilityTool;
    return _card(context, <Widget>[
      _statusRow(
        context,
        s.autoDiagAccessibilityEnabled,
        data.accessibilityEnabled ? s.autoDiagYes : s.autoDiagNo,
        ok: data.accessibilityEnabled,
        actionLabel: data.accessibilityEnabled ? null : s.autoDiagGoSettings,
        onAction: data.accessibilityEnabled ? null : _openAccessibility,
      ),
      _statusRow(
        context,
        s.autoDiagAccessibilityRunning,
        data.accessibilityRunning ? s.autoDiagYes : s.autoDiagNo,
        ok: data.accessibilityRunning,
        actionLabel: data.accessibilityEnabled && !data.accessibilityRunning
            ? s.autoDiagGoSettings
            : null,
        onAction: data.accessibilityEnabled && !data.accessibilityRunning
            ? _openAccessibility
            : null,
      ),
      _statusRow(
        context,
        s.autoDiagAccessibilityTool,
        tool == null
            ? s.autoDiagUnknown
            : (tool ? s.autoDiagYes : s.autoDiagNo),
        ok: tool,
      ),
      _statusRow(
        context,
        s.autoDiagNotificationEnabled,
        data.notificationEnabled ? s.autoDiagYes : s.autoDiagNo,
        ok: data.notificationEnabled,
        actionLabel: data.notificationEnabled ? null : s.autoDiagGoSettings,
        onAction: data.notificationEnabled ? null : _openNotification,
      ),
      _statusRow(
        context,
        s.autoDiagNotificationConnected,
        data.notificationConnected ? s.autoDiagYes : s.autoDiagNo,
        ok: data.notificationConnected,
      ),
      _statusRow(
        context,
        s.autoDiagKeepalive,
        !data.keepaliveAttempted
            ? s.autoDiagNotAttempted
            : (data.keepaliveStarted ? s.autoDiagSuccess : s.autoDiagFailure),
        ok: data.keepaliveAttempted ? data.keepaliveStarted : null,
      ),
      _statusRow(context, s.autoDiagReconnects, '${data.reconnectCount}'),
    ]);
  }

  Widget _recentCard(
    BuildContext context,
    RstarStrings s,
    AutoDiagnosticsData data,
  ) {
    if (data.bills.isEmpty) {
      return AppCard(
        child: EmptyState(message: s.autoDiagRecentEmpty, compact: true),
      );
    }
    return AppCard(
      padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
      child: Column(
        children: <Widget>[
          for (final bill in data.bills) _billRow(context, s, bill),
        ],
      ),
    );
  }

  Widget _billRow(BuildContext context, RstarStrings s, AutoBillRow bill) {
    final kind = bill.sign == '+'
        ? MoneyKind.income
        : (bill.sign == '-' ? MoneyKind.expense : MoneyKind.neutral);
    final account = bill.accountName.isEmpty
        ? s.autoDiagNoEvent
        : bill.accountName;
    return GroupedListTile(
      icon: bill.isDraft ? Icons.edit_note_outlined : Icons.receipt_outlined,
      title: bill.categoryName.isEmpty ? s.uncategorized : bill.categoryName,
      subtitle:
          '${localMmddHhmm(bill.timeMs)} · $account · '
          '${bill.isDraft ? s.autoDiagSourceDraft : s.autoDiagSourceSaved}',
      trailing: MoneyText(
        bill.amountCents,
        kind: kind,
        signed: kind != MoneyKind.neutral,
      ),
    );
  }

  Widget _appsCard(
    BuildContext context,
    RstarStrings s,
    AutoDiagnosticsData data,
  ) {
    return AppCard(
      padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
      child: Column(
        children: <Widget>[
          for (final app in data.apps)
            GroupedListTile(
              icon: autoAppIcon(app.key),
              title: autoAppName(app.key, s),
              subtitle: app.lastEventMs == null
                  ? s.autoDiagNoEvent
                  : s.autoDiagAppStats(
                      app.eventCount,
                      localMmddHhmm(app.lastEventMs!),
                      app.lastResult == null
                          ? s.autoDiagUnknown
                          : autoResultText(s, app.lastResult!),
                    ),
            ),
        ],
      ),
    );
  }

  Widget _exportCard(BuildContext context, RstarStrings s) {
    final theme = Theme.of(context);
    return AppCard(
      padding: const EdgeInsets.all(Tokens.s16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            s.autoDiagExportPrivacy,
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: Tokens.s12),
          FilledButton.icon(
            onPressed: _exporting ? null : _export,
            icon: const Icon(Icons.ios_share, size: Tokens.iconMd),
            label: Text(s.autoDiagExport),
          ),
        ],
      ),
    );
  }

  /// 整宽卡片内的多行（行间发丝线，不嵌套卡片）。
  Widget _card(BuildContext context, List<Widget> rows) {
    final children = <Widget>[];
    for (var i = 0; i < rows.length; i++) {
      if (i > 0) {
        children.add(
          Divider(
            height: Tokens.borderWidth,
            thickness: Tokens.borderWidth,
            color: Tokens.hairlineOf(context),
          ),
        );
      }
      children.add(rows[i]);
    }
    return AppCard(
      padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
      child: Column(children: children),
    );
  }

  /// 一行状态：标签 + 值（+ 可选「去设置」）。
  ///
  /// [ok] 为 null 表示只展示、不判红绿（如系统工具位未知）。
  Widget _statusRow(
    BuildContext context,
    String label,
    String value, {
    bool? ok,
    String? actionLabel,
    VoidCallback? onAction,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final valueColor = ok == null
        ? scheme.onSurfaceVariant
        : (ok ? scheme.primary : scheme.error);
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: Tokens.s16,
        vertical: Tokens.s8,
      ),
      child: Row(
        children: <Widget>[
          Expanded(child: Text(label, style: theme.textTheme.bodyMedium)),
          const SizedBox(width: Tokens.s8),
          Text(
            value,
            style: theme.textTheme.titleSmall?.copyWith(color: valueColor),
          ),
          if (actionLabel != null && onAction != null) ...<Widget>[
            const SizedBox(width: Tokens.s8),
            TextButton(onPressed: onAction, child: Text(actionLabel)),
          ],
        ],
      ),
    );
  }
}
