// 周期账单本地日历展开（RP-05 / ADR-0032）。
//
// 月/季/年推进与 DST 全部交给设备本地 `DateTime`；Rust 只校验并落库，
// 不再用 UTC 固定天数冒充日历月。
library;

import 'calendar.dart';
import 'rust/api.dart';

/// 单次补跑上限（与 Rust `MAX_CATCHUP_PER_CYCLE` 一致）。
const int kCycleMaxOccurrences = 120;

/// 周期单位（与 storage `PERIOD_*` 对齐）。
const int kCyclePeriodDay = 0;
const int kCyclePeriodWeek = 1;
const int kCyclePeriodMonth = 2;
const int kCyclePeriodQuarter = 3;
const int kCyclePeriodYear = 4;
const int kCyclePeriodCustom = 5;

/// 工作日规则（与 storage `CycleTemplate.workday` 对齐）。
const int kCycleWorkdayNone = 0;
const int kCycleWorkdayWeekday = 1;
const int kCycleWorkdayLegal = 2;

/// 节假日覆盖（`MM-DD` → true 放假 / false 调休补班）。
typedef CycleHolidayOverrides = Map<String, bool>;

String _mmdd(DateTime d) =>
    '${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

/// 某天是否满足工作日规则。
///
/// - 0：不限制；
/// - 1：周一至周五；
/// - 2：法定工作日（含调休补班）；`available=false` 时抛 [StateError]，
///   绝不把「没有节假日数据」当成普通工作日。
bool isCycleWorkday(
  DateTime day,
  int workday, {
  CycleHolidayOverrides holidays = const <String, bool>{},
  bool holidaysAvailable = true,
}) {
  switch (workday) {
    case kCycleWorkdayWeekday:
      return day.weekday <= DateTime.friday;
    case kCycleWorkdayLegal:
      if (!holidaysAvailable) {
        throw StateError('法定节假日数据不可用');
      }
      final override = holidays[_mmdd(day)];
      if (override != null) return !override;
      return day.weekday <= DateTime.friday;
    case kCycleWorkdayNone:
    default:
      return true;
  }
}

/// 按工作日规则把日期前进到下一个符合规则的日子（含当天）。
DateTime alignCycleWorkday(
  DateTime day,
  int workday, {
  CycleHolidayOverrides holidays = const <String, bool>{},
  bool holidaysAvailable = true,
}) {
  if (workday == kCycleWorkdayNone) return day;
  var d = day;
  for (var i = 0; i < 400; i++) {
    if (isCycleWorkday(
      d,
      workday,
      holidays: holidays,
      holidaysAvailable: holidaysAvailable,
    )) {
      return d;
    }
    d = DateTime(d.year, d.month, d.day + 1, d.hour, d.minute, d.second);
  }
  throw StateError('工作日展开超过上限');
}

/// 从 `current` 推进到下一个 occurrence，考虑工作日规则。
///
/// 工作日只对「每天」开放；其它周期即使带 workday 也按普通日历推进，
/// 避免历史脏数据把月周期错改成逐日扫描。
DateTime advanceCycleOccurrence(
  DateTime current,
  int period,
  int num, {
  int workday = kCycleWorkdayNone,
  CycleHolidayOverrides holidays = const <String, bool>{},
  bool holidaysAvailable = true,
}) {
  final next = advanceCycleLocal(current, period, num);
  if (period != kCyclePeriodDay || workday == kCycleWorkdayNone) return next;
  return alignCycleWorkday(
    next,
    workday,
    holidays: holidays,
    holidaysAvailable: holidaysAvailable,
  );
}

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
      return _clamped(current, total ~/ 12, total % 12 + 1, current.day);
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
  int workday = kCycleWorkdayNone,
  CycleHolidayOverrides holidays = const <String, bool>{},
  bool holidaysAvailable = true,
  int maxOccurrences = kCycleMaxOccurrences,
}) {
  if (nextMs <= 0 || maxOccurrences <= 0) return const <int>[];
  if (workday == kCycleWorkdayLegal && !holidaysAvailable) {
    throw StateError('法定节假日数据不可用');
  }
  final out = <int>[];
  var cur = DateTime.fromMillisecondsSinceEpoch(nextMs);
  if (period == kCyclePeriodDay && workday != kCycleWorkdayNone) {
    cur = alignCycleWorkday(
      cur,
      workday,
      holidays: holidays,
      holidaysAvailable: holidaysAvailable,
    );
  }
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
    cur = advanceCycleOccurrence(
      cur,
      period,
      num,
      workday: workday,
      holidays: holidays,
      holidaysAvailable: holidaysAvailable,
    );
  }
  return out;
}

/// 本批最后一条之后的下一次计划时间（毫秒 UTC；用于 Rust 推进 next_at）。
int nextAfterLastOccurrence(
  int lastMs,
  int period,
  int num, {
  int workday = kCycleWorkdayNone,
  CycleHolidayOverrides holidays = const <String, bool>{},
  bool holidaysAvailable = true,
}) => advanceCycleOccurrence(
  DateTime.fromMillisecondsSinceEpoch(lastMs),
  period,
  num,
  workday: workday,
  holidays: holidays,
  holidaysAvailable: holidaysAvailable,
).millisecondsSinceEpoch;

/// 单行周期的到期计划（首页补跑与周期页共用，避免两个入口各写一套规则）。
///
/// 返回 null 表示本行本次不补跑：
/// - 导入历史行 / 暂停 / 无下次时间（`nextCreateMs <= 0`）；
/// - 法定工作日缺当年日历（调用方决定是否提示；绝不按周一至周五硬算）。
///
/// `occurrences` 为 `now` 之前（含）的到期点，`nextAfter` 是最后一条之后的下期。
({List<int> occurrences, int nextAfter})? planDueCycleRow(
  CycleRowDto row, {
  required DateTime now,
  CycleHolidayOverrides holidays = const <String, bool>{},
  bool holidaysAvailable = true,
}) {
  final nextMs = row.nextCreateMs.toInt();
  final period = row.period.toInt();
  if (row.imported || row.isPause || period < 0 || nextMs <= 0) return null;
  final workday = row.workday.toInt();
  if (workday == kCycleWorkdayLegal && !holidaysAvailable) return null;
  final occurrences = planCycleOccurrences(
    nextMs: nextMs,
    startMs: row.startMs.toInt(),
    endMs: row.endMs.toInt(),
    endMode: row.endMode.toInt(),
    addCount: row.addCount.toInt(),
    executeCount: row.executeCount.toInt(),
    period: period,
    num: row.num.toInt(),
    now: now,
    workday: workday,
    holidays: holidays,
    holidaysAvailable: holidaysAvailable,
  );
  if (occurrences.isEmpty) return null;
  return (
    occurrences: occurrences,
    nextAfter: nextAfterLastOccurrence(
      occurrences.last,
      period,
      row.num.toInt(),
      workday: workday,
      holidays: holidays,
      holidaysAvailable: holidaysAvailable,
    ),
  );
}
