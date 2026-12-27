// 通知与提醒（v8 / WP-12a）：每日记账提醒 + 还款/卡到期时间 + 自定义提醒。
//
// 系统侧由 AlarmManager 挂单次闹钟，开机/升级自动恢复；精确闹钟无权限时
// 降级为不精确（ADR-0053）。自定义提醒默认每天重复、可选响铃。
// WP-12a：监听回前台刷新权限状态、校验/回显通知权限拒绝、删除确认、
// 新增弹窗改独立 StatefulWidget 防控制器早释放、sync 传 rethrowErrors: true。
library;

import 'package:material_ui/material_ui.dart';

import '../design/components/app_card.dart';
import '../design/tokens.dart';
import '../format.dart';
import '../l10n.dart';
import '../platform/channel.dart';
import '../reminder_planner.dart';
import '../rust/api.dart';
import '../design/components/responsive_body.dart';

/// 通知与提醒设置页。
class ReminderPage extends StatefulWidget {
  /// 创建页面。
  const ReminderPage({
    super.key,
    this.readConfig,
    this.writeConfig,
    this.loadDailyEnabled,
    this.scheduleDaily,
    this.cancelDaily,
    this.canScheduleExact,
    this.openExactSettings,
    this.loadNotificationState,
    this.ensureNotifPermission,
    this.openNotifSettings,
    this.syncReminders,
  });

  /// 测试可注入依赖（null = 走真实 bridge / PlatformChannel）。
  final Future<String> Function(String key)? readConfig;
  final Future<void> Function(String key, String value)? writeConfig;
  final Future<bool> Function()? loadDailyEnabled;
  final Future<bool> Function(int hour, int minute)? scheduleDaily;
  final Future<bool> Function()? cancelDaily;
  final Future<bool> Function()? canScheduleExact;
  final Future<bool> Function()? openExactSettings;
  final Future<NotificationState?> Function()? loadNotificationState;
  final Future<bool> Function()? ensureNotifPermission;
  final Future<bool> Function()? openNotifSettings;
  final Future<void> Function(RstarStrings s)? syncReminders;

  @override
  State<ReminderPage> createState() => _ReminderPageState();
}

class _ReminderPageState extends State<ReminderPage>
    with WidgetsBindingObserver {
  static const String _hourKey = 'daily_reminder_hour';
  static const String _minuteKey = 'daily_reminder_minute';

  bool _enabled = false;
  bool _repayEnabled = false;
  bool _expiryEnabled = false;
  int _hour = 20;
  int _minute = 0;
  int _repayHour = 9;
  int _repayMinute = 0;
  int _expiryHour = 9;
  int _expiryMinute = 0;
  List<CustomReminderItem> _custom = const <CustomReminderItem>[];
  bool _exactOk = true;
  bool _notifOk = true;
  bool _loading = true;
  bool _busy = false;
  String? _error;

  Future<String> _read(String key) =>
      (widget.readConfig ?? ((String k) => getConfig(key: k)))(key);

  Future<void> _write(String key, String value) =>
      (widget.writeConfig ??
      ((String k, String v) => setConfig(key: k, value: v)))(key, value);

  Future<void> _syncPlanner(RstarStrings s) =>
      (widget.syncReminders ??
      ((RstarStrings str) =>
          ReminderPlanner.sync(str, rethrowErrors: true)))(s);

  Future<bool> _openNotificationSettings() =>
      (widget.openNotifSettings ?? PlatformChannel.openNotificationSettings)();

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
    if (state == AppLifecycleState.resumed) {
      _refreshPermissions();
    }
  }

  Future<void> _refreshPermissions() async {
    try {
      final exact =
          await (widget.canScheduleExact ??
              PlatformChannel.canScheduleExactAlarms)();
      final notifState =
          await (widget.loadNotificationState ??
              PlatformChannel.notificationState)();
      if (!mounted) return;
      setState(() {
        _exactOk = exact;
        if (notifState != null) {
          _notifOk = notifState.permissionGranted;
        }
      });
    } catch (e) {
      debugPrint('[reminder] refresh permissions failed: $e');
    }
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final hour = int.tryParse(await _read(_hourKey));
      final minute = int.tryParse(await _read(_minuteKey));
      final enabled =
          await (widget.loadDailyEnabled ??
              PlatformChannel.dailyReminderEnabled)();
      final repay = await _read(kRemindRepayKey) == '1';
      final expiry = await _read(kRemindExpiryKey) == '1';
      final repayHour = int.tryParse(await _read(kRemindRepayHourKey));
      final repayMinute = int.tryParse(await _read(kRemindRepayMinuteKey));
      final expiryHour = int.tryParse(await _read(kRemindExpiryHourKey));
      final expiryMinute = int.tryParse(await _read(kRemindExpiryMinuteKey));
      final custom = await loadCustomReminders(readConfig: _read);
      final exact =
          await (widget.canScheduleExact ??
              PlatformChannel.canScheduleExactAlarms)();
      final notifState =
          await (widget.loadNotificationState ??
              PlatformChannel.notificationState)();
      if (!mounted) return;
      setState(() {
        _hour = (hour ?? 20).clamp(0, 23);
        _minute = (minute ?? 0).clamp(0, 59);
        _enabled = enabled;
        _repayEnabled = repay;
        _expiryEnabled = expiry;
        _repayHour = (repayHour ?? 9).clamp(0, 23);
        _repayMinute = (repayMinute ?? 0).clamp(0, 59);
        _expiryHour = (expiryHour ?? 9).clamp(0, 23);
        _expiryMinute = (expiryMinute ?? 0).clamp(0, 59);
        _custom = custom;
        _exactOk = exact;
        if (notifState != null) {
          _notifOk = notifState.permissionGranted;
        }
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      final s = stringsOf(context);
      setState(() {
        _error = userError(e, s, fallback: s.reminderLoadFailed);
        _loading = false;
      });
    }
  }

  void _showNotifDenied(RstarStrings s) {
    if (!mounted) return;
    setState(() => _notifOk = false);
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(s.reminderNotifPermDenied),
          action: SnackBarAction(
            label: s.reminderGoSettings,
            onPressed: _openNotificationSettings,
          ),
        ),
      );
  }

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<bool> _checkNotifPermission(RstarStrings s) async {
    final granted =
        await (widget.ensureNotifPermission ??
            PlatformChannel.ensureNotificationPermission)();
    if (!mounted) return granted;
    setState(() => _notifOk = granted);
    if (!granted) _showNotifDenied(s);
    return granted;
  }

  Future<void> _toggle(bool value) async {
    final s = stringsOf(context);
    setState(() => _busy = true);
    try {
      bool? permGranted;
      if (value) {
        final schedule =
            widget.scheduleDaily ??
            ((int h, int m) =>
                PlatformChannel.scheduleDailyReminder(hour: h, minute: m));
        permGranted = await schedule(_hour, _minute);
        await _write(_hourKey, '$_hour');
        await _write(_minuteKey, '$_minute');
      } else {
        await (widget.cancelDaily ?? PlatformChannel.cancelDailyReminder)();
      }
      if (!mounted) return;
      setState(() {
        _enabled = value;
        if (permGranted != null) _notifOk = permGranted;
        _busy = false;
      });
      if (value && permGranted == false) {
        _showNotifDenied(s);
      } else {
        _toast(value ? s.reminderScheduled : s.reminderCancelled);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _busy = false);
      _toast(userError(e, s, fallback: s.reminderSaveFailed));
    }
  }

  /// 开关还款/有效期提醒并校验通知权限、重算系统闹钟。
  Future<void> _toggleScheduled(String key, bool value) async {
    final s = stringsOf(context);
    setState(() {
      if (key == kRemindRepayKey) _repayEnabled = value;
      if (key == kRemindExpiryKey) _expiryEnabled = value;
    });
    try {
      final permOk = value ? await _checkNotifPermission(s) : true;
      await _write(key, value ? '1' : '0');
      if (!mounted) return;
      await _syncPlanner(s);
      if (value && !permOk && mounted) {
        _showNotifDenied(s);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        if (key == kRemindRepayKey) _repayEnabled = !value;
        if (key == kRemindExpiryKey) _expiryEnabled = !value;
      });
      _toast(userError(e, s, fallback: s.reminderSaveFailed));
    }
  }

  Future<void> _pickTime() async {
    final s = stringsOf(context);
    final picked = await showTimePicker(
      context: context,
      initialTime: TimeOfDay(hour: _hour, minute: _minute),
    );
    if (picked == null || !mounted) return;
    final prevHour = _hour;
    final prevMinute = _minute;
    setState(() {
      _hour = picked.hour;
      _minute = picked.minute;
    });
    try {
      bool? permGranted;
      if (_enabled) {
        final schedule =
            widget.scheduleDaily ??
            ((int h, int m) =>
                PlatformChannel.scheduleDailyReminder(hour: h, minute: m));
        permGranted = await schedule(picked.hour, picked.minute);
      }
      await _write(_hourKey, '${picked.hour}');
      await _write(_minuteKey, '${picked.minute}');
      if (mounted && permGranted == false) {
        _showNotifDenied(s);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _hour = prevHour;
        _minute = prevMinute;
      });
      _toast(userError(e, s, fallback: s.reminderSaveFailed));
    }
  }

  /// 还款 / 到期提醒的自定义时间。
  Future<void> _pickScheduledTime({
    required String hourKey,
    required String minuteKey,
    required int hour,
    required int minute,
    required bool repay,
  }) async {
    final s = stringsOf(context);
    final picked = await showTimePicker(
      context: context,
      initialTime: TimeOfDay(hour: hour, minute: minute),
    );
    if (picked == null || !mounted) return;
    try {
      await _write(hourKey, '${picked.hour}');
      await _write(minuteKey, '${picked.minute}');
      if (!mounted) return;
      setState(() {
        if (repay) {
          _repayHour = picked.hour;
          _repayMinute = picked.minute;
        } else {
          _expiryHour = picked.hour;
          _expiryMinute = picked.minute;
        }
      });
      await _syncPlanner(s);
    } catch (e) {
      if (!mounted) return;
      _toast(userError(e, s, fallback: s.reminderSaveFailed));
    }
  }

  Future<void> _addCustom() async {
    final s = stringsOf(context);
    final created = await showDialog<CustomReminderItem>(
      context: context,
      builder: (_) => const _AddCustomReminderDialog(),
    );
    if (created == null || !mounted) return;
    final prev = _custom;
    final next = <CustomReminderItem>[..._custom, created];
    setState(() => _custom = next);
    try {
      final permOk = await _checkNotifPermission(s);
      await saveCustomReminders(next, writeConfig: _write);
      if (!mounted) return;
      await _syncPlanner(s);
      if (!permOk && mounted) {
        _showNotifDenied(s);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _custom = prev);
      _toast(userError(e, s, fallback: s.reminderSaveFailed));
    }
  }

  Future<void> _removeCustom(CustomReminderItem item) async {
    final s = stringsOf(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(s.reminderCustomDeleteTitle),
        content: Text(s.reminderCustomDeleteBody(item.name)),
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
    if (confirmed != true || !mounted) return;
    final prev = _custom;
    final items = _custom.where((e) => e.id != item.id).toList(growable: false);
    setState(() => _custom = items);
    try {
      await saveCustomReminders(items, writeConfig: _write);
      if (mounted) await _syncPlanner(s);
    } catch (e) {
      if (!mounted) return;
      setState(() => _custom = prev);
      _toast(userError(e, s, fallback: s.reminderSaveFailed));
    }
  }

  String _time(int hour, int minute) =>
      '${hour.toString().padLeft(2, '0')}:'
      '${minute.toString().padLeft(2, '0')}';

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    return Scaffold(
      appBar: AppBar(title: Text(s.settingsNotifyTitle)),
      body: ResponsiveBody(
        child: _loading
            ? const Center(child: CircularProgressIndicator())
            : _error != null
            ? Center(
                child: Padding(
                  padding: const EdgeInsets.all(Tokens.s24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Text(_error!, textAlign: TextAlign.center),
                      const SizedBox(height: Tokens.s12),
                      FilledButton(onPressed: _load, child: Text(s.retry)),
                    ],
                  ),
                ),
              )
            : ListView(
                padding: const EdgeInsets.fromLTRB(
                  Tokens.s16,
                  Tokens.s12,
                  Tokens.s16,
                  Tokens.s32,
                ),
                children: <Widget>[
                  if (!_notifOk)
                    Padding(
                      padding: const EdgeInsets.only(bottom: Tokens.s12),
                      child: Card(
                        color: Theme.of(context).colorScheme.errorContainer,
                        child: Padding(
                          padding: const EdgeInsets.all(Tokens.s12),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: <Widget>[
                              Text(
                                s.reminderNotifPermTitle,
                                style: Theme.of(context).textTheme.titleSmall,
                              ),
                              const SizedBox(height: Tokens.s4),
                              Text(s.reminderNotifPermDenied),
                              Align(
                                alignment: Alignment.centerRight,
                                child: TextButton(
                                  onPressed: _openNotificationSettings,
                                  child: Text(s.reminderGoSettings),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  if (!_exactOk)
                    Padding(
                      padding: const EdgeInsets.only(bottom: Tokens.s12),
                      child: Card(
                        color: Theme.of(context).colorScheme.errorContainer,
                        child: Padding(
                          padding: const EdgeInsets.all(Tokens.s12),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: <Widget>[
                              Text(
                                s.reminderExactTitle,
                                style: Theme.of(context).textTheme.titleSmall,
                              ),
                              const SizedBox(height: Tokens.s4),
                              Text(s.reminderExactBody),
                              Align(
                                alignment: Alignment.centerRight,
                                child: TextButton(
                                  onPressed: () async {
                                    await (widget.openExactSettings ??
                                        PlatformChannel
                                            .openExactAlarmSettings)();
                                    await _refreshPermissions();
                                  },
                                  child: Text(s.reminderExactAction),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  AppCard(
                    padding: EdgeInsets.zero,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: <Widget>[
                        SwitchListTile(
                          value: _enabled,
                          onChanged: _busy ? null : _toggle,
                          title: Text(s.reminderEnabled),
                          subtitle: Text(s.dailyReminderSubtitle),
                        ),
                        ListTile(
                          leading: const Icon(Icons.schedule_outlined),
                          title: Text(s.reminderTime),
                          trailing: Text(_time(_hour, _minute)),
                          onTap: _busy ? null : _pickTime,
                        ),
                        const Divider(),
                        SwitchListTile(
                          value: _repayEnabled,
                          onChanged: _busy
                              ? null
                              : (v) => _toggleScheduled(kRemindRepayKey, v),
                          title: Text(s.remindRepay),
                          subtitle: Text(s.reminderRepayTime),
                        ),
                        ListTile(
                          leading: const Icon(Icons.event_repeat_outlined),
                          title: Text(s.reminderRepayTime),
                          trailing: Text(_time(_repayHour, _repayMinute)),
                          onTap: () => _pickScheduledTime(
                            hourKey: kRemindRepayHourKey,
                            minuteKey: kRemindRepayMinuteKey,
                            hour: _repayHour,
                            minute: _repayMinute,
                            repay: true,
                          ),
                        ),
                        SwitchListTile(
                          value: _expiryEnabled,
                          onChanged: _busy
                              ? null
                              : (v) => _toggleScheduled(kRemindExpiryKey, v),
                          title: Text(s.remindExpiry),
                          subtitle: Text(s.reminderExpiryTime),
                        ),
                        ListTile(
                          leading: const Icon(Icons.credit_card_outlined),
                          title: Text(s.reminderExpiryTime),
                          trailing: Text(_time(_expiryHour, _expiryMinute)),
                          onTap: () => _pickScheduledTime(
                            hourKey: kRemindExpiryHourKey,
                            minuteKey: kRemindExpiryMinuteKey,
                            hour: _expiryHour,
                            minute: _expiryMinute,
                            repay: false,
                          ),
                        ),
                        const Divider(),
                        ListTile(
                          leading: const Icon(Icons.alarm_add_outlined),
                          title: Text(s.reminderCustomTitle),
                          trailing: IconButton(
                            tooltip: s.reminderCustomAdd,
                            onPressed: _addCustom,
                            icon: const Icon(Icons.add),
                          ),
                        ),
                        if (_custom.isEmpty)
                          Padding(
                            padding: const EdgeInsets.fromLTRB(
                              Tokens.s16,
                              0,
                              Tokens.s16,
                              Tokens.s16,
                            ),
                            child: Text(
                              s.reminderCustomEmpty,
                              style: Theme.of(context).textTheme.bodySmall
                                  ?.copyWith(
                                    color: Theme.of(context)
                                        .colorScheme
                                        .onSurfaceVariant,
                                  ),
                            ),
                          )
                        else
                          for (final item in _custom)
                            ListTile(
                              leading: Icon(
                                item.alarm
                                    ? Icons.notifications_active_outlined
                                    : Icons.notifications_none,
                              ),
                              title: Text(item.name),
                              subtitle: Text(
                                '${s.reminderCustomDaily} · '
                                '${_time(item.hour, item.minute)}'
                                '${item.alarm ? ' · ${s.reminderCustomAlarm}' : ''}',
                              ),
                              trailing: IconButton(
                                tooltip: s.delete,
                                onPressed: () => _removeCustom(item),
                                icon: const Icon(Icons.delete_outline),
                              ),
                            ),
                      ],
                    ),
                  ),
                  const SizedBox(height: Tokens.s24),
                ],
              ),
      ),
    );
  }
}

/// 独立 StatefulWidget 弹窗：自行管理并释放 [TextEditingController]，
/// 避免退场动画期间控制器提前 dispose（UI-09）。
class _AddCustomReminderDialog extends StatefulWidget {
  const _AddCustomReminderDialog();

  @override
  State<_AddCustomReminderDialog> createState() =>
      _AddCustomReminderDialogState();
}

class _AddCustomReminderDialogState extends State<_AddCustomReminderDialog> {
  final TextEditingController _name = TextEditingController();
  int _hour = 9;
  int _minute = 0;
  bool _alarm = false;
  String _error = '';

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    return AlertDialog(
      title: Text(s.reminderCustomAdd),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            TextField(
              controller: _name,
              autofocus: true,
              maxLength: 40,
              decoration: InputDecoration(
                labelText: s.reminderCustomName,
                errorText: _error.isEmpty ? null : _error,
              ),
              onChanged: (_) {
                if (_error.isNotEmpty) setState(() => _error = '');
              },
            ),
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.schedule_outlined),
              title: Text(s.reminderCustomDaily),
              trailing: Text(
                '${_hour.toString().padLeft(2, '0')}:'
                '${_minute.toString().padLeft(2, '0')}',
              ),
              onTap: () async {
                final picked = await showTimePicker(
                  context: context,
                  initialTime: TimeOfDay(hour: _hour, minute: _minute),
                );
                if (picked == null || !mounted) return;
                setState(() {
                  _hour = picked.hour;
                  _minute = picked.minute;
                });
              },
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              value: _alarm,
              onChanged: (v) => setState(() => _alarm = v),
              title: Text(s.reminderCustomAlarm),
            ),
          ],
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(s.cancel),
        ),
        FilledButton(
          onPressed: () {
            final text = _name.text.trim();
            if (text.isEmpty) {
              setState(() => _error = s.enterName);
              return;
            }
            Navigator.of(context).pop(
              CustomReminderItem(
                id: DateTime.now().millisecondsSinceEpoch % 1000000,
                name: text,
                hour: _hour,
                minute: _minute,
                alarm: _alarm,
              ),
            );
          },
          child: Text(s.save),
        ),
      ],
    );
  }
}
