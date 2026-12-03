// 每日记账提醒（v6 最小版）：固定时间本地通知，关闭即取消闹钟。
//
// 系统侧由 Android AlarmManager 每 24 小时触发一次（不精确、省电）；
// 开机/应用升级由 DailyReminderReceiver 按保存的时间恢复。
library;

import 'package:material_ui/material_ui.dart';

import '../l10n.dart';
import '../platform/channel.dart';
import '../reminder_planner.dart';
import '../rust/api.dart';

/// 每日提醒设置页。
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
      if (!mounted) return;
      setState(() {
        _hour = (hour ?? 20).clamp(0, 23);
        _minute = (minute ?? 0).clamp(0, 59);
        _enabled = enabled;
        _repayEnabled = repay;
        _expiryEnabled = expiry;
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
        ..showSnackBar(SnackBar(content: Text('$e')));
    }
  }

  /// 开关还款/有效期提醒并重算系统闹钟。
  Future<void> _toggleScheduled(String key, bool value) async {
    setState(() {
      if (key == kRemindRepayKey) _repayEnabled = value;
      if (key == kRemindExpiryKey) _expiryEnabled = value;
    });
    try {
      await setConfig(key: key, value: value ? '1' : '0');
      if (!mounted) return;
      await ReminderPlanner.sync(stringsOf(context));
    } catch (e) {
      if (!mounted) return;
      setState(() {
        if (key == kRemindRepayKey) _repayEnabled = !value;
        if (key == kRemindExpiryKey) _expiryEnabled = !value;
      });
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text('$e')));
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
      await setConfig(key: _hourKey, value: '${picked.hour}');
      await setConfig(key: _minuteKey, value: '${picked.minute}');
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final time =
        '${_hour.toString().padLeft(2, '0')}:${_minute.toString().padLeft(2, '0')}';
    return Scaffold(
      appBar: AppBar(title: Text(s.dailyReminderTitle)),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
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
                  trailing: Text(time),
                  onTap: _busy ? null : _pickTime,
                ),
                SwitchListTile(
                  value: _repayEnabled,
                  onChanged: _busy
                      ? null
                      : (v) => _toggleScheduled(kRemindRepayKey, v),
                  title: Text(s.remindRepay),
                  subtitle: Text(s.dailyReminderSubtitle),
                ),
                SwitchListTile(
                  value: _expiryEnabled,
                  onChanged: _busy
                      ? null
                      : (v) => _toggleScheduled(kRemindExpiryKey, v),
                  title: Text(s.remindExpiry),
                  subtitle: Text(s.dailyReminderSubtitle),
                ),
              ],
            ),
    );
  }
}
