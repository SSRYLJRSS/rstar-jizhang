// 周期账单本地日历展开（RP-05 / ADR-0032）。
//
// 月/季/年推进与 DST 全部交给设备本地 `DateTime`；Rust 只校验并落库，
// 不再用 UTC 固定天数冒充日历月。
library;

import 'calendar.dart';

/// 单次补跑上限（与 Rust `MAX_CATCHUP_PER_CYCLE` 一致）。
const int kCycleMaxOccurrences = 120;

/// 周期单位（与 storage `PERIOD_*` 对齐）。
const int kCyclePeriodDay = 0;
const int kCyclePeriodWeek = 1;
const int kCyclePeriodMonth = 2;
const int kCyclePeriodQuarter = 3;
const int kCyclePeriodYear = 4;
const int kCyclePeriodCustom = 5;

/// 从 `current` 按本地日历推进一个周期，保留本地时分秒。
///
/// - 月/季/年：日越界夹到目标月最后一天（如 1-31 → 2-28/29）；
/// - 天/周/自定义 N 天：按本地日历加天，DST 日不会整体漂移 1 小时。
DateTime advanceCycleLocal(DateTime current, int period, int num) {
  switch (period) {
    case kCyclePeriodDay:
      return _plain(current, current.year, current.month, current.day + 1);
    case kCyclePeriodWeek:
      return _plain(current, current.year, current.month, current.day + 7);
    case kCyclePeriodMonth:
      var y = current.year;
      var m = current.month + 1;
      if (m > 12) {
        m = 1;
        y += 1;
      }
      return _clamped(current, y, m, current.day);
    case kCyclePeriodQuarter:
      final total = current.year * 12 + (current.month - 1) + 3;
      return _clamped(
        current,
        total ~/ 12,
        total % 12 + 1,
        current.day,
      );
    case kCyclePeriodYear:
      return _clamped(current, current.year + 1, current.month, current.day);
    case kCyclePeriodCustom:
    default:
      final step = num < 1 ? 1 : num;
      return _plain(current, current.year, current.month, current.day + step);
  }
}

/// 日/周/自定义：按本地日历加天，日/月溢出交给 `DateTime` 进位。
DateTime _plain(DateTime c, int year, int month, int day) => DateTime(
      year,
      month,
      day,
      c.hour,
      c.minute,
      c.second,
      c.millisecond,
      c.microsecond,
    );

/// 月/季/年：日越界夹到目标月最后一天（原 `a()` 的 clamp 语义）。
DateTime _clamped(DateTime c, int year, int month, int day) {
  final last = CalendarWindows.daysInMonth(year, month);
  final d = day.clamp(1, last);
  return _plain(c, year, month, d);
}

/// 展开一个周期从持久化 `next_at` 起、截至 `now` 的到期 occurrence。
///
/// 返回毫秒 UTC 列表（严格递增）。结束模式：0 永不 / 1 到期日 / 2 按期数。
List<int> planCycleOccurrences({
  required int nextMs,
  required int startMs,
  required int endMs,
  required int endMode,
  required int addCount,
  required int executeCount,
  required int period,
  required int num,
  required DateTime now,
  int maxOccurrences = kCycleMaxOccurrences,
}) {
  if (nextMs <= 0 || maxOccurrences <= 0) return const <int>[];
  final out = <int>[];
  var cur = DateTime.fromMillisecondsSinceEpoch(nextMs);
  var added = addCount;
  final nowMs = now.millisecondsSinceEpoch;
  var last = 0;
  for (var i = 0; i < maxOccurrences; i++) {
    final ms = cur.millisecondsSinceEpoch;
    if (ms > nowMs) break;
    if (startMs > 0 && ms < startMs) break;
    if (endMode == 2 && added >= executeCount) break;
    if (endMode == 1 && endMs > 0 && ms > endMs) break;
    if (ms <= last) break; // 防御：日历推进异常时不得重复/倒退
    out.add(ms);
    last = ms;
    added++;
    cur = advanceCycleLocal(cur, period, num);
  }
  return out;
}

/// 本批最后一条之后的下一次计划时间（毫秒 UTC；用于 Rust 推进 next_at）。
int nextAfterLastOccurrence(int lastMs, int period, int num) =>
    advanceCycleLocal(
      DateTime.fromMillisecondsSinceEpoch(lastMs),
      period,
      num,
    ).millisecondsSinceEpoch;
