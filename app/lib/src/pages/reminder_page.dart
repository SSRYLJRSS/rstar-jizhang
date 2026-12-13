// 通知与提醒（v8 合并版）：每日记账提醒 + 还款/卡到期时间 + 自定义提醒。
//
// 系统侧由 AlarmManager 挂单次闹钟，开机/升级自动恢复；精确闹钟无权限时
// 降级为不精确（ADR-0053）。自定义提醒默认每天重复、可选响铃。
library;

import 'package:material_ui/material_ui.dart';

import '../design/tokens.dart';
import '../format.dart';
import '../l10n.dart';
import '../platform/channel.dart';
import '../reminder_planner.dart';
import '../rust/api.dart';

/// 通知与提醒设置页。
class ReminderPage extends StatefulWidget {
  /// 创建页面。
  const ReminderPage({super.key});

  @override
  State<ReminderPage> createState() => _ReminderPageState();
}

class _ReminderPageState extends State<ReminderPage> {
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
  bool _loading = true;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final hour = int.tryParse(await getConfig(key: _hourKey));
      final minute = int.tryParse(await getConfig(key: _minuteKey));
      final enabled = await PlatformChannel.dailyReminderEnabled();
      final repay = await getConfig(key: kRemindRepayKey) == '1';
      final expiry = await getConfig(key: kRemindExpiryKey) == '1';
      final repayHour = int.tryParse(await getConfig(key: kRemindRepayHourKey));
      final repayMinute = int.tryParse(
        await getConfig(key: kRemindRepayMinuteKey),
      );
      final expiryHour = int.tryParse(
        await getConfig(key: kRemindExpiryHourKey),
      );
      final expiryMinute = int.tryParse(
        await getConfig(key: kRemindExpiryMinuteKey),
      );
      final custom = await loadCustomReminders();
      final exact = await PlatformChannel.canScheduleExactAlarms();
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
        _loading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _loading = false);
    }
  }

  Future<void> _toggle(bool value) async {
    final s = stringsOf(context);
    setState(() => _busy = true);
    try {
      if (value) {
        await PlatformChannel.scheduleDailyReminder(
          hour: _hour,
          minute: _minute,
        );
        await setConfig(key: _hourKey, value: '$_hour');
        await setConfig(key: _minuteKey, value: '$_minute');
      } else {
        await PlatformChannel.cancelDailyReminder();
      }
      if (!mounted) return;
      setState(() {
        _enabled = value;
        _busy = false;
      });
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(value ? s.reminderScheduled : s.reminderCancelled),
          ),
        );
    } catch (e) {
      if (!mounted) return;
      setState(() => _busy = false);
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(content: Text(userError(e, s, fallback: s.msgSaveFailed))),
        );
    }
  }

  /// 开关还款/有效期提醒并重算系统闹钟。
  Future<void> _toggleScheduled(String key, bool value) async {
    setState(() {
      if (key == kRemindRepayKey) _repayEnabled = value;
      if (key == kRemindExpiryKey) _expiryEnabled = value;
    });
    final s = stringsOf(context);
    try {
      await setConfig(key: key, value: value ? '1' : '0');
      if (!mounted) return;
      await ReminderPlanner.sync(s);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        if (key == kRemindRepayKey) _repayEnabled = !value;
        if (key == kRemindExpiryKey) _expiryEnabled = !value;
      });
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(content: Text(userError(e, s, fallback: s.msgSaveFailed))),
        );
    }
  }

  Future<void> _pickTime() async {
    final picked = await showTimePicker(
      context: context,
      initialTime: TimeOfDay(hour: _hour, minute: _minute),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _hour = picked.hour;
      _minute = picked.minute;
    });
    if (_enabled) {
      await PlatformChannel.scheduleDailyReminder(
        hour: picked.hour,
        minute: picked.minute,
      );
    }
    await setConfig(key: _hourKey, value: '${picked.hour}');
    await setConfig(key: _minuteKey, value: '${picked.minute}');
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
    await setConfig(key: hourKey, value: '${picked.hour}');
    await setConfig(key: minuteKey, value: '${picked.minute}');
    setState(() {
      if (repay) {
        _repayHour = picked.hour;
        _repayMinute = picked.minute;
      } else {
        _expiryHour = picked.hour;
        _expiryMinute = picked.minute;
      }
    });
    await ReminderPlanner.sync(s);
  }

  Future<void> _addCustom() async {
    final s = stringsOf(context);
    final name = TextEditingController();
    var hour = 9;
    var minute = 0;
    var alarm = false;
    var error = '';
    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => AlertDialog(
          title: Text(s.reminderCustomAdd),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                TextField(
                  controller: name,
                  autofocus: true,
                  maxLength: 40,
                  decoration: InputDecoration(
                    labelText: s.reminderCustomName,
                    errorText: error.isEmpty ? null : error,
                  ),
                ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.schedule_outlined),
                  title: Text(s.reminderCustomDaily),
                  trailing: Text(
                    '${hour.toString().padLeft(2, '0')}:'
                    '${minute.toString().padLeft(2, '0')}',
                  ),
                  onTap: () async {
                    final picked = await showTimePicker(
                      context: ctx,
                      initialTime: TimeOfDay(hour: hour, minute: minute),
                    );
                    if (picked == null) return;
                    setLocal(() {
                      hour = picked.hour;
                      minute = picked.minute;
                    });
                  },
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  value: alarm,
                  onChanged: (v) => setLocal(() => alarm = v),
                  title: Text(s.reminderCustomAlarm),
                ),
              ],
            ),
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: Text(s.cancel),
            ),
            FilledButton(
              onPressed: () {
                if (name.text.trim().isEmpty) {
                  setLocal(() => error = s.reminderCustomName);
                  return;
                }
                Navigator.of(ctx).pop(true);
              },
              child: Text(s.save),
            ),
          ],
        ),
      ),
    );
    final text = name.text.trim();
    name.dispose();
    if (saved != true || !mounted) return;
    final items = <CustomReminderItem>[
      ..._custom,
      CustomReminderItem(
        id: DateTime.now().millisecondsSinceEpoch % 1000000,
        name: text,
        hour: hour,
        minute: minute,
        alarm: alarm,
      ),
    ];
    await saveCustomReminders(items);
    setState(() => _custom = items);
    await ReminderPlanner.sync(s);
  }

  Future<void> _removeCustom(CustomReminderItem item) async {
    final s = stringsOf(context);
    final items = _custom.where((e) => e.id != item.id).toList(growable: false);
    await saveCustomReminders(items);
    setState(() => _custom = items);
    if (mounted) await ReminderPlanner.sync(s);
  }

  String _time(int hour, int minute) =>
      '${hour.toString().padLeft(2, '0')}:'
      '${minute.toString().padLeft(2, '0')}';

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    return Scaffold(
      appBar: AppBar(title: Text(s.settingsNotifyTitle)),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              children: <Widget>[
                if (!_exactOk)
                  Padding(
                    padding: const EdgeInsets.all(Tokens.s16),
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
                                  await PlatformChannel.openExactAlarmSettings();
                                  final ok =
                                      await PlatformChannel.canScheduleExactAlarms();
                                  if (mounted) setState(() => _exactOk = ok);
                                },
                                child: Text(s.reminderExactAction),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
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
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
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
                const SizedBox(height: Tokens.s24),
              ],
            ),
    );
  }
}
