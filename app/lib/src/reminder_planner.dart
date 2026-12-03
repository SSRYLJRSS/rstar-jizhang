// 本地提醒计划器（F2-06）：把还款日/卡有效期换算成系统提醒。
//
// 只做纯本地日期计算；法定节假日/网络不参与。调用方负责是否启用的配置。
library;

import 'dart:math' as math;

import 'calendar.dart';
import 'db.dart';
import 'l10n.dart';
import 'platform/channel.dart';
import 'rust/api.dart';

/// 提醒配置键（configs 表）。
const String kRemindRepayKey = 'remind_repay';
const String kRemindExpiryKey = 'remind_expiry';

/// 本地提醒计划器。
abstract final class ReminderPlanner {
  /// 读取配置 + 账户，重算并同步系统闹钟。
  static Future<void> sync(RstarStrings s) async {
    try {
      final info = await ensureDb();
      final page = await listAccountsFull(bookId: info.bookId);
      final repay = await getConfig(key: kRemindRepayKey) == '1';
      final expiry = await getConfig(key: kRemindExpiryKey) == '1';
      final now = DateTime.now();
      final items = <ScheduledReminder>[];
      for (final a in page.accounts) {
        if (a.kind != 2) continue;
        if (repay && a.repayDate > 0) {
          final at = _nextMonthly(now, a.repayDate);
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
          final trigger = DateTime(at.year, at.month, at.day, 9);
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
      await PlatformChannel.syncReminders(items);
    } catch (_) {
      // 提醒失败不影响记账主流程。
    }
  }

  /// 下一次「每月第 day 天 09:00」（day 超出当月天数时夹到月末）。
  static DateTime? _nextMonthly(DateTime now, int day) {
    if (day < 1 || day > 31) return null;
    for (var offset = 0; offset <= 2; offset++) {
      final month = DateTime(now.year, now.month + offset);
      final last = CalendarWindows.daysInMonth(month.year, month.month);
      final at = DateTime(month.year, month.month, math.min(day, last), 9);
      if (at.isAfter(now)) return at;
    }
    return null;
  }
}
