// 本地日历窗口（RP-02 / ADR-0027）。
//
// 时间统一用 i64 毫秒 UTC 存库；本文件是**唯一**的日历窗口来源：
// 由设备本地 `DateTime` 计算 [startMs, endMs) 左闭右开区间，再交给 Rust 做聚合。
// Rust 不再用 UTC 切本地账期；DST / 东八区月初等边界由 `DateTime` 负责。
//
// 约定：
// - 账单月起算日 `monthStart` 为 1..31，超界夹到目标月最后一天；
// - 窗口左闭右开：`time_ms >= start && time_ms < end`；
// - 不做 `(end-start)/86400000` 之类的天数推断（DST 日不是 24 小时）。
library;

/// 一个时间窗口 `[startMs, endMs)`（毫秒 UTC）。
class TimeWindow {
  /// 创建窗口。
  const TimeWindow(this.startMs, this.endMs);

  /// 起点（含）。
  final int startMs;

  /// 终点（不含）。
  final int endMs;

  /// 起点对应的本地时间（用于标题/分组展示）。
  DateTime get startLocal => DateTime.fromMillisecondsSinceEpoch(startMs);

  /// 终点对应的本地时间。
  DateTime get endLocal => DateTime.fromMillisecondsSinceEpoch(endMs);

  @override
  String toString() => 'TimeWindow($startMs, $endMs)';
}

/// 本地日历窗口计算（纯函数，可单测）。
class CalendarWindows {
  CalendarWindows._();

  /// 某年某月的天数（month 为 1..12）。
  static int daysInMonth(int year, int month) =>
      DateTime(year, month + 1, 0).day;

  /// 月起算日在目标月的生效日（夹到该月最后一天）。
  static int effectiveStart(int year, int month, int monthStart) =>
      monthStart.clamp(1, 31).clamp(1, daysInMonth(year, month));

  /// 本地日窗口 `[当天 00:00, 次日 00:00)`。
  static TimeWindow localDay(DateTime now) => TimeWindow(
    DateTime(now.year, now.month, now.day).millisecondsSinceEpoch,
    // 用「次日 0 点」而不是 +24h：DST 日可能是 23/25 小时。
    DateTime(now.year, now.month, now.day + 1).millisecondsSinceEpoch,
  );

  /// `anchor` 所在账单月的窗口。
  ///
  /// 规则：`anchor.day >= 生效起算日` 属当月账单月，否则属上一个账单月；
  /// 右端是下一个账单月的生效起算日 00:00。
  static TimeWindow billingMonth(DateTime anchor, int monthStart) {
    var y = anchor.year;
    var m = anchor.month;
    if (anchor.day < effectiveStart(y, m, monthStart)) {
      m -= 1;
      if (m == 0) {
        m = 12;
        y -= 1;
      }
    }
    final start = DateTime(y, m, effectiveStart(y, m, monthStart));
    var ny = y;
    var nm = m + 1;
    if (nm == 13) {
      nm = 1;
      ny += 1;
    }
    final end = DateTime(ny, nm, effectiveStart(ny, nm, monthStart));
    return TimeWindow(start.millisecondsSinceEpoch, end.millisecondsSinceEpoch);
  }

  /// 以锚点毫秒（UTC）计算所在账单月窗口（内部转成本地时间）。
  static TimeWindow billingMonthAt(int anchorMs, int monthStart) =>
      billingMonth(DateTime.fromMillisecondsSinceEpoch(anchorMs), monthStart);

  /// 相邻账单月窗口：`dir < 0` 上一月，`dir > 0` 下一月。
  static TimeWindow shiftBillingMonth(
    TimeWindow current,
    int dir,
    int monthStart,
  ) {
    final anchorMs = dir < 0 ? current.startMs - 1 : current.endMs;
    return billingMonthAt(anchorMs, monthStart);
  }

  /// 连续 `count` 个账单月窗口（旧→新，最后一个 = `current`）。
  ///
  /// 每个窗口都基于上一个窗口的端点重算，避免固定天数漂移；
  /// 月起算日非 1 时 12 个账单月可能跨 13 个自然月，逐窗口聚合不会丢当前月。
  static List<TimeWindow> lastBillingMonths(
    TimeWindow current,
    int count,
    int monthStart,
  ) {
    if (count <= 0) return const <TimeWindow>[];
    final out = <TimeWindow>[current];
    var cursor = current;
    for (var i = 1; i < count; i++) {
      cursor = shiftBillingMonth(cursor, -1, monthStart);
      out.insert(0, cursor);
    }
    return out;
  }

  /// 自然年窗口 `[当年 1/1 00:00, 次年 1/1 00:00)`（本地时区）。
  static TimeWindow civilYear(int year) => TimeWindow(
    DateTime(year, 1, 1).millisecondsSinceEpoch,
    DateTime(year + 1, 1, 1).millisecondsSinceEpoch,
  );

  /// 某个自然年的 12 个自然月窗口 `[当月 1 日, 次月 1 日)`（本地时区，旧→新）。
  ///
  /// 年度报表的柱/线固定使用自然月，12 个点首尾相接正好覆盖 [civilYear]，
  /// 不能用账单月拼接成“年度”（账单月可能跨到上年 12 月或次年 1 月）。
  static List<TimeWindow> civilYearMonths(int year) => <TimeWindow>[
    for (var month = 1; month <= 12; month++)
      TimeWindow(
        DateTime(year, month, 1).millisecondsSinceEpoch,
        DateTime(year, month + 1, 1).millisecondsSinceEpoch,
      ),
  ];

  /// 账单月标签 `YYYY-MM`（窗口起点所在本地月）。
  static String monthLabel(TimeWindow window) {
    final d = DateTime.fromMillisecondsSinceEpoch(window.startMs);
    return '${d.year.toString().padLeft(4, '0')}-'
        '${d.month.toString().padLeft(2, '0')}';
  }
}

/// 供 UI 使用的两个本地边界（今日 + 当前账单月）。
///
/// 页面每次刷新都应基于同一个 `now` 计算，避免跨毫秒时「今日」与「本月」错位。
class LocalWindows {
  /// 计算 `now` 对应的今日/当月窗口。
  LocalWindows(DateTime now, int monthStart)
    : day = CalendarWindows.localDay(now),
      month = CalendarWindows.billingMonth(now, monthStart);

  /// 今日窗口。
  final TimeWindow day;

  /// 当前账单月窗口。
  final TimeWindow month;
}
