// 开发者选项页（DevBridge Card 2）：真机采样通道总开关、通知旁路子开关、
// 系统权限状态与跳转、本机 OCR 可用性、当前端口与 adb forward 命令复制。
//
// 开关默认关且不持久化；页面状态始终以 Card 1 的 `devCaptureStatus` 返回为准，
// 从系统设置返回前台时重读权限/连接状态；平台异常由 PlatformChannel 收敛为
// 安全默认值，页面不因通道缺失崩溃。
library;

import 'dart:async';

import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:material_ui/material_ui.dart';

import '../design/components/app_card.dart';
import '../design/components/responsive_body.dart';
import '../design/components/section_header.dart';
import '../design/tokens.dart';
import '../l10n.dart';
import '../platform/channel.dart';

/// 真机采样通道总开关 Key。
const Key devCaptureMasterSwitchKey = ValueKey<String>(
  'dev-capture-master-switch',
);

/// 持续监测通知子开关 Key。
const Key devCaptureNoticeSwitchKey = ValueKey<String>(
  'dev-capture-notice-switch',
);

/// 无障碍权限行「去开启」Key。
const Key devCaptureAccessibilityActionKey = ValueKey<String>(
  'dev-capture-accessibility-action',
);

/// 通知使用权行「去开启」Key。
const Key devCaptureNotificationActionKey = ValueKey<String>(
  'dev-capture-notification-action',
);

/// 复制 adb forward 命令按钮 Key。
const Key devCaptureCopyCommandKey = ValueKey<String>(
  'dev-capture-copy-command',
);

/// 开发者选项页。
class DeveloperOptionsPage extends StatefulWidget {
  /// 创建开发者选项页。
  const DeveloperOptionsPage({super.key});

  @override
  State<DeveloperOptionsPage> createState() => _DeveloperOptionsPageState();
}

class _DeveloperOptionsPageState extends State<DeveloperOptionsPage>
    with WidgetsBindingObserver {
  DevCaptureStatus? _status;
  bool _busy = false;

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
    // 从系统无障碍/通知设置返回后重读权限与连接状态。
    if (state == AppLifecycleState.resumed) unawaited(_load());
  }

  Future<void> _load() async {
    DevCaptureStatus status;
    try {
      status = await PlatformChannel.devCaptureStatus();
    } catch (_) {
      status = const DevCaptureStatus.disabled();
    }
    if (!mounted) return;
    setState(() => _status = status);
  }

  /// 执行通道动作后一律重新读状态，开关显示以 `devCaptureStatus` 为准。
  Future<void> _refreshAfter(Future<Object?> action) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await action;
    } catch (_) {
      // PlatformChannel 已兜底；这里只保证 UI 不因异常卡在忙碌态。
    }
    final status = await PlatformChannel.devCaptureStatus();
    if (!mounted) return;
    setState(() {
      _status = status;
      _busy = false;
    });
  }

  Future<void> _setMaster(bool next) =>
      _refreshAfter(PlatformChannel.devCaptureSetEnabled(next));

  Future<void> _setNotice(bool next) {
    final status = _status;
    if (status == null || !status.enabled) return Future<void>.value();
    return _refreshAfter(PlatformChannel.devCaptureSetNoticeEnabled(next));
  }

  Future<void> _openAccessibility() async {
    await PlatformChannel.openAccessibilityServiceDetails();
    if (mounted) await _load();
  }

  Future<void> _openNotification() async {
    await PlatformChannel.openNotificationListenerSettings();
    if (mounted) await _load();
  }

  Future<void> _copyCommand(String command) async {
    try {
      await Clipboard.setData(ClipboardData(text: command));
      if (!mounted) return;
      _toast(stringsOf(context).devCaptureCopied);
    } catch (_) {
      if (!mounted) return;
      _toast(stringsOf(context).devCaptureCopyFailed);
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
    final status = _status;
    return Scaffold(
      appBar: AppBar(title: Text(s.devOptionsTitle)),
      body: ResponsiveBody(
        child: status == null
            ? const Center(child: CircularProgressIndicator())
            : ListView(
                padding: const EdgeInsets.fromLTRB(
                  Tokens.s16,
                  Tokens.s8,
                  Tokens.s16,
                  Tokens.s32,
                ),
                children: <Widget>[
                  _masterCard(context, s, status),
                  _noticeCard(context, s, status),
                  SectionHeader(s.devCapturePermissionsSection),
                  _permissionsCard(context, s, status),
                  SectionHeader(s.devCaptureConnectionSection),
                  _connectionCard(context, s, status),
                ],
              ),
      ),
    );
  }

  Widget _masterCard(
    BuildContext context,
    RstarStrings s,
    DevCaptureStatus status,
  ) {
    final scheme = Theme.of(context).colorScheme;
    return AppCard(
      padding: EdgeInsets.zero,
      margin: const EdgeInsets.only(bottom: Tokens.s8),
      child: SwitchListTile(
        key: devCaptureMasterSwitchKey,
        secondary: Icon(
          Icons.developer_mode_outlined,
          color: scheme.onSurfaceVariant,
        ),
        title: Text(s.devCaptureTitle),
        subtitle: Text(
          status.enabled ? s.devCaptureSubtitleOn : s.devCaptureSubtitleOff,
        ),
        value: status.enabled,
        onChanged: _busy ? null : _setMaster,
      ),
    );
  }

  Widget _noticeCard(
    BuildContext context,
    RstarStrings s,
    DevCaptureStatus status,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final masterOn = status.enabled;
    return AppCard(
      padding: EdgeInsets.zero,
      margin: const EdgeInsets.only(bottom: Tokens.s8),
      child: SwitchListTile(
        key: devCaptureNoticeSwitchKey,
        secondary: Icon(
          Icons.notifications_active_outlined,
          color: scheme.onSurfaceVariant,
        ),
        title: Text(s.devCaptureNoticeTitle),
        subtitle: Text(
          masterOn ? s.devCaptureNoticeSubtitle : s.devCaptureNoticeNeedsMaster,
        ),
        value: masterOn && status.noticeEnabled,
        onChanged: (!masterOn || _busy) ? null : _setNotice,
      ),
    );
  }

  Widget _permissionsCard(
    BuildContext context,
    RstarStrings s,
    DevCaptureStatus status,
  ) {
    return AppCard(
      padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
      margin: const EdgeInsets.only(bottom: Tokens.s8),
      child: Column(
        children: _withDividers(context, <Widget>[
          _statusRow(
            context,
            icon: Icons.accessibility_new_outlined,
            label: s.devCaptureAccessibilityLabel,
            value: status.accessibilityRunning
                ? s.devCaptureAccessibilityRunning
                : s.devCaptureAccessibilityOff,
            ok: status.accessibilityRunning,
            actionKey: devCaptureAccessibilityActionKey,
            actionLabel: status.accessibilityRunning
                ? null
                : s.devCaptureGoSettings,
            onAction: status.accessibilityRunning ? null : _openAccessibility,
          ),
          _statusRow(
            context,
            icon: Icons.notifications_outlined,
            label: s.devCaptureNotificationLabel,
            value: status.notificationListenerConnected
                ? s.devCaptureNotificationOn
                : s.devCaptureNotificationOff,
            ok: status.notificationListenerConnected,
            actionKey: devCaptureNotificationActionKey,
            actionLabel: status.notificationListenerConnected
                ? null
                : s.devCaptureGoSettings,
            onAction: status.notificationListenerConnected
                ? null
                : _openNotification,
          ),
          _statusRow(
            context,
            icon: Icons.document_scanner_outlined,
            label: s.devCaptureOcrLabel,
            value: status.ocrSupported
                ? s.devCaptureOcrAvailable
                : s.devCaptureOcrUnavailable,
            // OCR 不可用属于设备能力限制，不用错误色提示。
            ok: status.ocrSupported ? true : null,
          ),
        ]),
      ),
    );
  }

  Widget _connectionCard(
    BuildContext context,
    RstarStrings s,
    DevCaptureStatus status,
  ) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final port = status.displayPort;
    final command = 'adb forward tcp:$port tcp:$port';
    return AppCard(
      padding: const EdgeInsets.all(Tokens.s16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  s.devCapturePortLabel,
                  style: theme.textTheme.bodyMedium,
                ),
              ),
              const SizedBox(width: Tokens.s8),
              Text(
                '$port',
                style: theme.textTheme.titleSmall?.copyWith(
                  color: scheme.onSurface,
                ),
              ),
            ],
          ),
          const SizedBox(height: Tokens.s12),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(
              horizontal: Tokens.s12,
              vertical: Tokens.s8,
            ),
            decoration: BoxDecoration(
              color: scheme.surfaceContainerHighest,
              borderRadius: Tokens.br12,
            ),
            child: SelectableText(
              command,
              style: TextStyle(
                fontFamily: 'monospace',
                fontSize: Tokens.fontLabel,
                color: scheme.onSurface,
              ),
            ),
          ),
          const SizedBox(height: Tokens.s8),
          Align(
            alignment: Alignment.centerRight,
            child: TextButton.icon(
              key: devCaptureCopyCommandKey,
              onPressed: () => _copyCommand(command),
              icon: const Icon(Icons.copy_outlined, size: Tokens.iconMd),
              label: Text(s.devCaptureCopyCommand),
            ),
          ),
          const SizedBox(height: Tokens.s4),
          Text(
            s.devCapturePrivacyNote,
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }

  /// 单行状态：图标 + 标签/值（可换行）+ 可选「去开启」。
  Widget _statusRow(
    BuildContext context, {
    required IconData icon,
    required String label,
    required String value,
    bool? ok,
    Key? actionKey,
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
        vertical: Tokens.s12,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Icon(icon, size: Tokens.iconMd, color: scheme.onSurfaceVariant),
          const SizedBox(width: Tokens.s12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Text(label, style: theme.textTheme.bodyMedium),
                const SizedBox(height: Tokens.s4),
                // 值与「去开启」用 Wrap：窄屏大字号下自动换到下一行，不溢出。
                Wrap(
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: Tokens.s8,
                  runSpacing: Tokens.s4,
                  children: <Widget>[
                    Text(
                      value,
                      style: theme.textTheme.titleSmall?.copyWith(
                        color: valueColor,
                      ),
                    ),
                    if (actionLabel != null && onAction != null)
                      TextButton(
                        key: actionKey,
                        onPressed: onAction,
                        child: Text(actionLabel),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// 行间发丝线（整宽卡片内不嵌套卡片）。
  List<Widget> _withDividers(BuildContext context, List<Widget> rows) {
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
    return children;
  }
}
