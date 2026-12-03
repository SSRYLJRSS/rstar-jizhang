// 周期预算的本地日历窗口（F2-04）。
//
// 预算 period_type 与周期账单是两套枚举：0 月 / 1 年 / 2 周 / 3 日 /
// 4 自定义 N 天。窗口只用于统计展示，不写库；金额仍由 Rust 按分聚合。
library;

import 'dart:math' as math;

import 'rust/api.dart';

/// 预算统计窗口（本地时间转毫秒 UTC）。
class BudgetPeriodWindow {
  /// 创建窗口。
  const BudgetPeriodWindow({required this.startMs, required this.endMs});

  /// 起点（含）。
  final int startMs;

  /// 终点（不含）。
  final int endMs;
}

/// 预算周期类型（与 Rust `budget_items.period_type` 对齐）。
const int kBudgetPeriodMonth = 0;
const int kBudgetPeriodYear = 1;
const int kBudgetPeriodWeek = 2;
const int kBudgetPeriodDay = 3;
const int kBudgetPeriodCustom = 4;

/// 计算 [now] 所在预算周期窗口。
///
/// - 月/年/周/日按本地日历自然边界；
/// - 自定义 N 天以 `start_ms` 为锚点，缺失时以当天 00:00 为锚点；
/// - `start_ms/end_ms` 是硬边界，不越过。
BudgetPeriodWindow budgetItemWindow({
  required BudgetItemDto item,
  required DateTime now,
}) {
  final period = item.periodType.toInt();
  final startBound = item.startMs.toInt();
  final endBound = item.endMs.toInt();
  var (start, end) = _naturalWindow(now, period, item.periodNum.toInt());
  if (startBound > 0) {
    final startDate = DateTime.fromMillisecondsSinceEpoch(startBound);
    if (start.isBefore(startDate)) {
      start = startDate;
      end = _advance(start, period, item.periodNum.toInt());
    } else if (period == kBudgetPeriodCustom) {
      // 自定义周期：从锚点按 N 天滚动到包含 now 的区间。
      final step = math.max(1, item.periodNum.toInt());
      var anchor = startDate;
      while (anchor.add(Duration(days: step)).isBefore(now) ||
          anchor.add(Duration(days: step)).isAtSameMomentAs(now)) {
        anchor = anchor.add(Duration(days: step));
      }
      start = anchor;
      end = anchor.add(Duration(days: step));
    }
  }
  if (endBound > 0) {
    final endDate = DateTime.fromMillisecondsSinceEpoch(endBound);
    if (end.isAfter(endDate)) end = endDate;
  }
  if (!end.isAfter(start)) {
    end = _advance(start, period, item.periodNum.toInt());
  }
  return BudgetPeriodWindow(
    startMs: start.millisecondsSinceEpoch,
    endMs: end.millisecondsSinceEpoch,
  );
}

(DateTime, DateTime) _naturalWindow(DateTime now, int period, int num) {
  final day = DateTime(now.year, now.month, now.day);
  switch (period) {
    case kBudgetPeriodYear:
      return (DateTime(now.year), DateTime(now.year + 1));
    case kBudgetPeriodWeek:
      final monday = day.subtract(Duration(days: day.weekday - 1));
      return (monday, monday.add(const Duration(days: 7)));
    case kBudgetPeriodDay:
      return (day, day.add(const Duration(days: 1)));
    case kBudgetPeriodCustom:
      final step = math.max(1, num);
      return (day, day.add(Duration(days: step)));
    case kBudgetPeriodMonth:
    default:
      return (DateTime(now.year, now.month), DateTime(now.year, now.month + 1));
  }
}

DateTime _advance(DateTime start, int period, int num) {
  switch (period) {
    case kBudgetPeriodYear:
      return DateTime(start.year + 1, start.month, start.day);
    case kBudgetPeriodWeek:
      return start.add(const Duration(days: 7));
    case kBudgetPeriodDay:
      return start.add(const Duration(days: 1));
    case kBudgetPeriodCustom:
      return start.add(Duration(days: math.max(1, num)));
    case kBudgetPeriodMonth:
    default:
      return DateTime(start.year, start.month + 1, start.day);
  }
}
