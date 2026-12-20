// 本地提醒计划器（F2-06 / UX-12）：把还款日/卡到期/自定义提醒换算成系统闹钟。
//
// 只做纯本地日期计算；法定节假日/网络不参与。调用方负责是否启用的配置。
library;

import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show debugPrint;

import 'calendar.dart';
import 'db.dart';
import 'l10n.dart';
import 'platform/channel.dart';
import 'rust/api.dart';

/// 提醒配置键（configs 表）。
const String kRemindRepayKey = 'remind_repay';
const String kRemindExpiryKey = 'remind_expiry';
const String kRemindRepayHourKey = 'remind_repay_hour';
const String kRemindRepayMinuteKey = 'remind_repay_minute';
const String kRemindExpiryHourKey = 'remind_expiry_hour';
const String kRemindExpiryMinuteKey = 'remind_expiry_minute';

/// 自定义提醒列表（JSON 数组）。
const String kCustomRemindersKey = 'custom_reminders';

/// 自定义提醒：每天固定时间，可选是否响铃。
class CustomReminderItem {
  const CustomReminderItem({
    required this.id,
    required this.name,
    required this.hour,
    required this.minute,
    this.alarm = false,
  });

  final int id;
  final String name;
  final int hour;
  final int minute;
  final bool alarm;

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'name': name,
    'hour': hour,
    'minute': minute,
    'alarm': alarm,
  };

  static CustomReminderItem? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final id = (raw['id'] as num?)?.toInt() ?? 0;
    final name = raw['name']?.toString().trim() ?? '';
    if (id <= 0 || name.isEmpty) return null;
    return CustomReminderItem(
      id: id,
      name: name.length > 40 ? name.substring(0, 40) : name,
      hour: ((raw['hour'] as num?)?.toInt() ?? 9).clamp(0, 23),
      minute: ((raw['minute'] as num?)?.toInt() ?? 0).clamp(0, 59),
      alarm: raw['alarm'] == true,
    );
  }
}

/// 读取自定义提醒（脏值逐项丢弃）。
Future<List<CustomReminderItem>> loadCustomReminders({
  Future<String> Function(String key)? readConfig,
}) async {
  final reader = readConfig ?? ((String key) => getConfig(key: key));
  final raw = await reader(kCustomRemindersKey);
  if (raw.isEmpty) return const <CustomReminderItem>[];
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! List) return const <CustomReminderItem>[];
    return <CustomReminderItem>[
      for (final item in decoded) ?CustomReminderItem.fromJson(item),
    ];
  } catch (_) {
    return const <CustomReminderItem>[];
  }
}

/// 保存自定义提醒。
Future<void> saveCustomReminders(
  List<CustomReminderItem> items, {
  Future<void> Function(String key, String value)? writeConfig,
}) async {
  final writer =
      writeConfig ??
      ((String key, String value) => setConfig(key: key, value: value));
  await writer(
    kCustomRemindersKey,
    jsonEncode(<Map<String, Object?>>[for (final item in items) item.toJson()]),
  );
}

/// 本地提醒计划器。
abstract final class ReminderPlanner {
  /// 读取配置 + 账户，重算并同步系统闹钟。
  ///
  /// 默认 [rethrowErrors] 为 false（兼容 `app_shell` 启动/回前台调用），但仍会
  /// 通过 `debugPrint` 记录异常绝不静默吞错；交互页面（`ReminderPage`）应传
  /// `rethrowErrors: true` 并在 UI 层展示本地化错误提示。
  static Future<void> sync(
    RstarStrings s, {
    bool rethrowErrors = false,
    Future<AppInfo> Function()? loadInfo,
    Future<AccountsPageDto> Function(int bookId)? loadAccounts,
    Future<String> Function(String key)? readConfig,
    Future<bool> Function(List<ScheduledReminder> items)? syncNative,
  }) async {
    try {
      final info = await (loadInfo ?? ensureDb)();
      final reader = readConfig ?? ((String key) => getConfig(key: key));
      final page =
          await (loadAccounts ?? ((int id) => listAccountsFull(bookId: id)))(
            info.bookId,
          );
      final repay = await reader(kRemindRepayKey) == '1';
      final expiry = await reader(kRemindExpiryKey) == '1';
      final repayHour = await _intConfig(kRemindRepayHourKey, 9, 0, 23, reader);
      final repayMinute = await _intConfig(
        kRemindRepayMinuteKey,
        0,
        0,
        59,
        reader,
      );
      final expiryHour = await _intConfig(
        kRemindExpiryHourKey,
        9,
        0,
        23,
        reader,
      );
      final expiryMinute = await _intConfig(
        kRemindExpiryMinuteKey,
        0,
        0,
        59,
        reader,
      );
      final now = DateTime.now();
      final items = <ScheduledReminder>[];
      for (final a in page.accounts) {
        if (a.kind != 2) continue;
        if (repay && a.repayDate > 0) {
          final at = _nextMonthly(
            now,
            a.repayDate,
            hour: repayHour,
            minute: repayMinute,
          );
          if (at != null) {
            items.add(
              ScheduledReminder(
                id: a.id.toInt() * 10 + 1,
                timeMs: at.millisecondsSinceEpoch,
                title: s.appName,
                text: s.reminderRepayText(a.name),
                route: '/accounts',
              ),
            );
          }
        }
        if (expiry && a.expireDateMs > 0) {
          final at = DateTime.fromMillisecondsSinceEpoch(
            a.expireDateMs.toInt(),
          );
          final trigger = DateTime(
            at.year,
            at.month,
            at.day,
            expiryHour,
            expiryMinute,
          );
          if (trigger.isAfter(now)) {
            items.add(
              ScheduledReminder(
                id: a.id.toInt() * 10 + 2,
                timeMs: trigger.millisecondsSinceEpoch,
                title: s.appName,
                text: s.reminderExpiryText(a.name),
                route: '/accounts',
              ),
            );
          }
        }
      }
      for (final custom in await loadCustomReminders(readConfig: reader)) {
        final at = _nextDaily(now, custom.hour, custom.minute);
        items.add(
          ScheduledReminder(
            id: 1000000 + custom.id * 1000,
            timeMs: at.millisecondsSinceEpoch,
            title: s.appName,
            text: custom.name,
            route: '/reminder',
            alarm: custom.alarm,
          ),
        );
      }
      items.sort((a, b) => a.timeMs.compareTo(b.timeMs));
      await (syncNative ?? PlatformChannel.syncReminders)(items);
    } catch (e, st) {
      debugPrint('[reminder] sync failed: $e\n$st');
      if (rethrowErrors) rethrow;
    }
  }

  static Future<int> _intConfig(
    String key,
    int fallback,
    int min,
    int max,
    Future<String> Function(String key) reader,
  ) async {
    final raw = int.tryParse(await reader(key));
    return (raw ?? fallback).clamp(min, max);
  }

  /// 下一次「每月第 day 天 hour:minute」（day 超出当月天数时夹到月末）。
  static DateTime? _nextMonthly(
    DateTime now,
    int day, {
    int hour = 9,
    int minute = 0,
  }) {
    if (day < 1 || day > 31) return null;
    for (var offset = 0; offset <= 2; offset++) {
      final month = DateTime(now.year, now.month + offset);
      final last = CalendarWindows.daysInMonth(month.year, month.month);
      final at = DateTime(
        month.year,
        month.month,
        math.min(day, last),
        hour,
        minute,
      );
      if (at.isAfter(now)) return at;
    }
    return null;
  }

  /// 下一次「每天 hour:minute」（今天已过则明天）。
  static DateTime _nextDaily(DateTime now, int hour, int minute) {
    final today = DateTime(now.year, now.month, now.day, hour, minute);
    if (today.isAfter(now)) return today;
    return today.add(const Duration(days: 1));
  }
}
