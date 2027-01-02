// 自动备份与保留（B4 统一策略二级页）：全部直连 BackupSettingsStore。
//
// 本页不按目标拆分间隔/保留；旧键只经 BackupSettingsStore 兼容读与迁移。
library;

import 'dart:async';

import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:material_ui/material_ui.dart';

import '../backup_service.dart' show kCloudPlainUploadAckKey;
import '../backup_settings.dart';
import '../cloud/alipan.dart';
import '../cloud/backup_password_store.dart';
import '../cloud/webdav_credentials.dart';
import '../design/components/app_card.dart';
import '../design/components/grouped_list_tile.dart';
import '../design/components/picker_sheet.dart';
import '../design/components/responsive_body.dart';
import '../design/components/section_header.dart';
import '../design/tokens.dart';
import '../format.dart';
import '../l10n.dart';
import '../rust/api.dart';
import '../rstar_restore_flow.dart' show RestorePasswordDialog;
import 'widgets/backup_confirm_dialogs.dart';

/// 自动备份与保留设置页。
class BackupAutoSettingsPage extends StatefulWidget {
  /// 创建。
  const BackupAutoSettingsPage({super.key, this.passwordStore});

  /// 备份密码门面（null = BackupPasswords.store；测试注入）。
  final BackupPasswordStore? passwordStore;

  @override
  State<BackupAutoSettingsPage> createState() => _BackupAutoSettingsPageState();
}

class _BackupAutoSettingsPageState extends State<BackupAutoSettingsPage> {
  BackupSettings? _settings;
  String _deviceName = 'phone';
  String _installId = '0000';
  bool _hasPassword = false;
  String _passwordError = '';
  bool _loading = true;
  bool _busy = false;
  String? _loadError;

  BackupPasswordStore get _passwords =>
      widget.passwordStore ?? BackupPasswords.store;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      final settings = await BackupSettingsStore.load();
      var deviceName = 'phone';
      var installId = '0000';
      try {
        final identity = await resolveBackupIdentity();
        deviceName = identity.deviceName;
        installId = identity.installId;
      } catch (_) {
        // 设备身份读取失败不阻塞设置页，保留占位标识。
      }
      var hasPassword = false;
      var passwordError = '';
      try {
        final status = await _passwords.status();
        hasPassword = status.has;
        passwordError = status.error;
      } catch (_) {
        passwordError = kBackupPasswordUnavailable;
      }
      if (!mounted) return;
      setState(() {
        _settings = settings;
        _deviceName = deviceName;
        _installId = installId;
        _hasPassword = hasPassword;
        _passwordError = passwordError;
        _loading = false;
        _loadError = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loadError = userError(e, stringsOf(context));
        _loading = false;
      });
    }
  }

  Future<void> _save(BackupSettings next) async {
    final previous = _settings;
    if (previous == null || _busy) return;
    final s = stringsOf(context);
    if (next.autoBackup && !previous.autoBackup) {
      try {
        if (!await _ensureAutoCloudAck()) return;
      } catch (e) {
        _toast(userError(e, s, fallback: s.settingsSaveFailed));
        return;
      }
      if (!mounted) return;
    }
    setState(() {
      _settings = next;
      _busy = true;
    });
    try {
      await BackupSettingsStore.save(next);
    } catch (e) {
      if (!mounted) return;
      setState(() => _settings = previous);
      _toast(userError(e, s, fallback: s.settingsSaveFailed));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<bool> _ensureAutoCloudAck() async {
    final s = stringsOf(context);
    var cloudConnected = false;
    try {
      cloudConnected = await AlipanClient.connected();
    } catch (_) {
      // 阿里云盘状态读取失败按未连接处理，只影响是否需要明文确认。
    }
    if (!cloudConnected) {
      try {
        cloudConnected = await const WebDavCredentialStore().load() != null;
      } catch (_) {
        // WebDAV 凭据不可读同样按未配置处理。
      }
    }
    if (!cloudConnected) return true;
    final BackupPasswordStatus status;
    try {
      status = await _passwords.status();
    } catch (_) {
      _toast(s.backupPasswordUnavailable);
      return false;
    }
    if (status.has) return true;
    try {
      if (await getConfig(key: kCloudPlainUploadAckKey) == '1') return true;
    } catch (_) {
      // 读取失败按未确认处理。
    }
    if (!mounted) return false;
    final action = await showPlainUploadRiskDialog(context);
    if (action == null || action == PlainUploadDialogAction.cancel) {
      return false;
    }
    if (action == PlainUploadDialogAction.acceptPlain) {
      await setConfig(key: kCloudPlainUploadAckKey, value: '1');
      return true;
    }
    if (!mounted) return false;
    final password = await showDialog<String>(
      context: context,
      builder: (_) => const RestorePasswordDialog(setMode: true),
    );
    if (password == null || !mounted) return false;
    try {
      final ok = await _passwords.setPassword(password);
      if (!ok) {
        _toast(s.backupPasswordInvalidHint);
        return false;
      }
    } catch (e) {
      _toast(userError(e, s, fallback: s.settingsSaveFailed));
      return false;
    }
    _toast(s.backupPasswordSaved);
    if (mounted) {
      setState(() {
        _hasPassword = true;
        _passwordError = '';
      });
    }
    return true;
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _editDeviceName() async {
    final s = stringsOf(context);
    final current = await getConfig(key: kBackupDeviceNameKey);
    if (!mounted) return;
    final next = await showDialog<String>(
      context: context,
      builder: (_) => _DeviceNameDialog(initial: current, hint: _deviceName),
    );
    if (next == null || !mounted) return;
    final trimmed = next.trim();
    try {
      await setConfig(
        key: kBackupDeviceNameKey,
        value: trimmed.isEmpty ? '' : normalizeBackupDeviceName(trimmed),
      );
      final identity = await resolveBackupIdentity();
      if (!mounted) return;
      setState(() {
        _deviceName = identity.deviceName;
        _installId = identity.installId;
      });
      _toast(s.backupDeviceNameSaved);
    } catch (e) {
      _toast(userError(e, s, fallback: s.settingsSaveFailed));
    }
  }

  Future<void> _setPassword() async {
    final s = stringsOf(context);
    final password = await showDialog<String>(
      context: context,
      builder: (_) => const RestorePasswordDialog(setMode: true),
    );
    if (password == null || !mounted) return;
    try {
      final ok = await _passwords.setPassword(password);
      if (!mounted) return;
      if (!ok) {
        _toast(s.backupPasswordInvalidHint);
      } else {
        _toast(s.backupPasswordSaved);
      }
      await _load();
    } catch (e) {
      if (!mounted) return;
      _toast(userError(e, s, fallback: s.settingsSaveFailed));
      await _load();
    }
  }

  Future<void> _viewPassword() async {
    final s = stringsOf(context);
    String? password;
    try {
      password = await _passwords.getPassword();
    } catch (e) {
      if (!mounted) return;
      _toast(userError(e, s, fallback: s.backupPasswordInvalidHint));
      return;
    }
    if (password == null) {
      if (!mounted) return;
      _toast(s.backupPasswordInvalidHint);
      await _load();
      return;
    }
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(s.backupPasswordViewTitle),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            SelectableText(
              password!,
              style: Theme.of(ctx).textTheme.titleMedium,
            ),
            const SizedBox(height: Tokens.s12),
            Text(
              s.backupPasswordHardHint,
              style: Theme.of(ctx).textTheme.bodySmall
                  ?.copyWith(color: Theme.of(ctx).colorScheme.onSurfaceVariant),
            ),
          ],
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: password!));
              if (mounted) _toast(s.backupPasswordCopied);
            },
            child: Text(s.backupPasswordCopy),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(s.close),
          ),
        ],
      ),
    );
  }

  Future<void> _clearPassword() async {
    final s = stringsOf(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(s.backupPasswordClearAction),
        content: Text(s.backupPasswordClearConfirm),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop<bool>(false),
            child: Text(s.cancel),
          ),
          TextButton(
            style: TextButton.styleFrom(
              foregroundColor: Theme.of(ctx).colorScheme.error,
            ),
            onPressed: () => Navigator.of(ctx).pop<bool>(true),
            child: Text(s.backupPasswordClearAction),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    try {
      await _passwords.clearPassword();
      if (!mounted) return;
      _toast(s.backupPasswordCleared);
      await _load();
    } catch (e) {
      _toast(userError(e, s, fallback: s.settingsSaveFailed));
    }
  }

  Future<void> _managePassword() async {
    final s = stringsOf(context);
    if (!_hasPassword) {
      await _setPassword();
      return;
    }
    final picked = await PickerSheet.show<String>(
      context: context,
      title: s.backupPasswordManageTitle,
      child: ListView(
        shrinkWrap: true,
        children: <Widget>[
          GroupedListTile(
            key: const Key('backup-password-view'),
            icon: Icons.visibility_outlined,
            title: s.backupPasswordViewAction,
            onTap: () => Navigator.of(context).pop('view'),
          ),
          GroupedListTile(
            key: const Key('backup-password-change'),
            icon: Icons.password_outlined,
            title: s.backupPasswordSetAction,
            onTap: () => Navigator.of(context).pop('set'),
          ),
          GroupedListTile(
            key: const Key('backup-password-clear'),
            icon: Icons.delete_outline,
            iconColor: Theme.of(context).colorScheme.error,
            title: s.backupPasswordClearAction,
            onTap: () => Navigator.of(context).pop('clear'),
          ),
        ],
      ),
    );
    if (!mounted) return;
    switch (picked) {
      case 'view':
        await _viewPassword();
      case 'set':
        await _setPassword();
      case 'clear':
        await _clearPassword();
    }
  }

  String _intervalLabel(RstarStrings s, int hours) {
    if (hours % 24 == 0 && hours >= 72) {
      return s.backupIntervalDayLabel(hours ~/ 24);
    }
    return s.backupIntervalHourLabel(hours);
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final settings = _settings;
    if (_loading && settings == null) {
      return Scaffold(
        appBar: AppBar(title: Text(s.backupAutoPageTitle)),
        body: ResponsiveBody(
          child: const Center(child: CircularProgressIndicator()),
        ),
      );
    }
    if (settings == null) {
      return Scaffold(
        appBar: AppBar(title: Text(s.backupAutoPageTitle)),
        body: ResponsiveBody(
          child: Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Text('${s.loadFailed}：${_loadError ?? ''}'),
                const SizedBox(height: Tokens.s12),
                FilledButton(onPressed: _load, child: Text(s.retry)),
              ],
            ),
          ),
        ),
      );
    }
    final neutral = theme.colorScheme.onSurfaceVariant;
    final countOptions = <int>{
      if (!kBackupRetentionCountOptions.contains(settings.retentionCount))
        settings.retentionCount,
      ...kBackupRetentionCountOptions,
    }.toList();
    final passwordSubtitle = _hasPassword
        ? s.backupPasswordSetOnDevice
        : (_passwordError.isNotEmpty
              ? s.backupPasswordInvalidHint
              : s.backupPasswordNotSet);
    return Scaffold(
      appBar: AppBar(title: Text(s.backupAutoPageTitle)),
      body: ResponsiveBody(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(
            Tokens.s16,
            Tokens.s8,
            Tokens.s16,
            Tokens.s32,
          ),
          children: <Widget>[
            SectionHeader(s.backupAutoTitle),
            AppCard(
              padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
              child: Column(
                children: <Widget>[
                  GroupedListTile(
                    icon: Icons.sync_outlined,
                    iconColor: neutral,
                    title: s.backupAutoEnableTitle,
                    subtitle: s.backupAutoEnableHint,
                    subtitleMaxLines: 3,
                    trailing: Switch(
                      key: const Key('backup-auto-switch'),
                      value: settings.autoBackup,
                      onChanged: _busy
                          ? null
                          : (value) =>
                                _save(settings.copyWith(autoBackup: value)),
                    ),
                  ),
                  _divider(context),
                  Padding(
                    padding: const EdgeInsets.all(Tokens.s16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(
                          s.backupIntervalTitle,
                          style: theme.textTheme.titleSmall,
                        ),
                        const SizedBox(height: Tokens.s8),
                        Wrap(
                          spacing: Tokens.s8,
                          runSpacing: Tokens.s8,
                          children: <Widget>[
                            for (final hours in kBackupIntervalHourOptions)
                              ChoiceChip(
                                key: Key('backup-interval-$hours'),
                                label: Text(_intervalLabel(s, hours)),
                                selected:
                                    settings.autoBackupIntervalHours == hours,
                                onSelected: _busy
                                    ? null
                                    : (selected) {
                                        if (!selected) return;
                                        _save(
                                          settings.copyWith(
                                            autoBackupIntervalHours: hours,
                                          ),
                                        );
                                      },
                              ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  _divider(context),
                  GroupedListTile(
                    icon: Icons.bolt_outlined,
                    iconColor: neutral,
                    title: s.backupQuickSyncTitle,
                    subtitle: s.backupQuickSyncHint,
                    subtitleMaxLines: 4,
                    trailing: Switch(
                      key: const Key('backup-quick-sync-switch'),
                      value: settings.quickSync,
                      onChanged: _busy
                          ? null
                          : (value) =>
                                _save(settings.copyWith(quickSync: value)),
                    ),
                  ),
                  _divider(context),
                  GroupedListTile(
                    icon: Icons.wifi_outlined,
                    iconColor: neutral,
                    title: s.backupWifiOnlyTitle,
                    subtitle: s.backupWifiOnlyHint,
                    subtitleMaxLines: 3,
                    trailing: Switch(
                      key: const Key('backup-wifi-only-switch'),
                      value: settings.wifiOnly,
                      onChanged: _busy
                          ? null
                          : (value) =>
                                _save(settings.copyWith(wifiOnly: value)),
                    ),
                  ),
                  _divider(context),
                  GroupedListTile(
                    key: const Key('backup-device-name'),
                    icon: Icons.smartphone_outlined,
                    iconColor: neutral,
                    title: s.backupDeviceNameTitle,
                    subtitle: s.backupDeviceNameHint,
                    subtitleMaxLines: 3,
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 132),
                          child: Text(
                            '$_deviceName ($_installId)',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodyMedium?.copyWith(
                              color: neutral,
                            ),
                          ),
                        ),
                        const Icon(Icons.chevron_right, size: Tokens.iconMd),
                      ],
                    ),
                    onTap: _busy ? null : _editDeviceName,
                  ),
                ],
              ),
            ),
            SectionHeader(s.backupRetentionSectionTitle),
            AppCard(
              padding: const EdgeInsets.all(Tokens.s16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  SegmentedButton<BackupRetentionMode>(
                    segments: <ButtonSegment<BackupRetentionMode>>[
                      ButtonSegment<BackupRetentionMode>(
                        value: BackupRetentionMode.count,
                        label: Text(s.backupRetentionModeCount),
                      ),
                      ButtonSegment<BackupRetentionMode>(
                        value: BackupRetentionMode.days,
                        label: Text(s.backupRetentionModeDays),
                      ),
                    ],
                    selected: <BackupRetentionMode>{settings.retentionMode},
                    onSelectionChanged: _busy
                        ? null
                        : (values) {
                            if (values.isEmpty) return;
                            _save(
                              settings.copyWith(retentionMode: values.first),
                            );
                          },
                  ),
                  const SizedBox(height: Tokens.s12),
                  Wrap(
                    spacing: Tokens.s8,
                    runSpacing: Tokens.s8,
                    children:
                        settings.retentionMode == BackupRetentionMode.count
                        ? <Widget>[
                            for (final n in countOptions)
                              ChoiceChip(
                                key: Key('backup-retention-count-$n'),
                                label: Text(
                                  n == settings.retentionCount &&
                                          !kBackupRetentionCountOptions
                                              .contains(n)
                                      ? s.backupRetentionCountChip(n)
                                      : s.backupRetentionCountChip(n),
                                ),
                                selected: settings.retentionCount == n,
                                onSelected: _busy
                                    ? null
                                    : (selected) {
                                        if (!selected) return;
                                        _save(
                                          settings.copyWith(retentionCount: n),
                                        );
                                      },
                              ),
                          ]
                        : <Widget>[
                            for (final d in kBackupRetentionDayOptions)
                              ChoiceChip(
                                key: Key('backup-retention-days-$d'),
                                label: Text(s.backupRetentionDayChip(d)),
                                selected: settings.retentionDays == d,
                                onSelected: _busy
                                    ? null
                                    : (selected) {
                                        if (!selected) return;
                                        _save(
                                          settings.copyWith(retentionDays: d),
                                        );
                                      },
                              ),
                          ],
                  ),
                  const SizedBox(height: Tokens.s12),
                  Text(
                    settings.retentionMode == BackupRetentionMode.count
                        ? s.backupRetentionHintCount(settings.retentionCount)
                        : s.backupRetentionHintDays(settings.retentionDays),
                    style: theme.textTheme.bodySmall?.copyWith(color: neutral),
                  ),
                  if (settings.retentionMode == BackupRetentionMode.days) ...[
                    const SizedBox(height: Tokens.s4),
                    Text(
                      s.backupRetentionFloorHint,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: neutral,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            SectionHeader(s.backupPasswordTitle),
            AppCard(
              padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
              child: GroupedListTile(
                key: const Key('backup-password-manage'),
                icon: Icons.lock_outline,
                iconColor: neutral,
                title: s.backupPasswordManageTitle,
                subtitle: passwordSubtitle,
                showChevron: true,
                onTap: _busy ? null : _managePassword,
              ),
            ),
            if (_busy)
              const Padding(
                padding: EdgeInsets.all(Tokens.s24),
                child: Center(child: CircularProgressIndicator()),
              ),
          ],
        ),
      ),
    );
  }

  Widget _divider(BuildContext context) => Divider(
    height: Tokens.dividerThickness,
    thickness: Tokens.dividerThickness,
    indent: Tokens.s16,
    endIndent: Tokens.s16,
    color: Theme.of(context).colorScheme.outlineVariant,
  );
}

/// 自持输入控制器，随弹窗路由退出动画一起释放，避免关闭后仍被重建读取。
class _DeviceNameDialog extends StatefulWidget {
  const _DeviceNameDialog({required this.initial, required this.hint});

  final String initial;
  final String hint;

  @override
  State<_DeviceNameDialog> createState() => _DeviceNameDialogState();
}

class _DeviceNameDialogState extends State<_DeviceNameDialog> {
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
    final theme = Theme.of(context);
    return AlertDialog(
      title: Text(s.backupDeviceNameEditTitle),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          TextField(
            key: const Key('backup-device-name-field'),
            controller: _controller,
            autofocus: true,
            maxLength: 24,
            decoration: InputDecoration(
              labelText: s.backupDeviceNameTitle,
              hintText: widget.hint,
            ),
          ),
          Text(
            s.backupDeviceNameEditHint,
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(s.cancel),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(_controller.text),
          child: Text(s.save),
        ),
      ],
    );
  }
}
