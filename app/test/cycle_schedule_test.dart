// RP-05 纯 Dart 测试：周期按真实本地日历推进（月/季/年 clamp、自定义 N 天、追赶上限）。
import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/cycles.dart';

void main() {
  test('每月：1-31 → 2-28，闰年 → 2-29', () {
    expect(
      advanceCycleLocal(DateTime(2026, 1, 31, 9, 30), kCyclePeriodMonth, 0),
      DateTime(2026, 2, 28, 9, 30),
    );
    expect(
      advanceCycleLocal(DateTime(2028, 1, 31, 9, 30), kCyclePeriodMonth, 0),
      DateTime(2028, 2, 29, 9, 30),
    );
  });

  test('每 3 月：1-31 → 4-30（不是固定 90 天）', () {
    expect(
      advanceCycleLocal(DateTime(2026, 1, 31, 8), kCyclePeriodQuarter, 0),
      DateTime(2026, 4, 30, 8),
    );
    expect(
      advanceCycleLocal(DateTime(2026, 10, 31, 8), kCyclePeriodQuarter, 0),
      DateTime(2027, 1, 31, 8),
    );
  });

  test('每年：2028-02-29 → 2029-02-28（不是固定 365 天）', () {
    expect(
      advanceCycleLocal(DateTime(2028, 2, 29, 7), kCyclePeriodYear, 0),
      DateTime(2029, 2, 28, 7),
    );
  });

  test('每周 +7 天、自定义 num=3 天、num<1 按 1 天', () {
    expect(
      advanceCycleLocal(DateTime(2026, 1, 1, 6), kCyclePeriodWeek, 0),
      DateTime(2026, 1, 8, 6),
    );
    expect(
      advanceCycleLocal(DateTime(2026, 1, 1, 6), kCyclePeriodCustom, 3),
      DateTime(2026, 1, 4, 6),
    );
    expect(
      advanceCycleLocal(DateTime(2026, 1, 1, 6), kCyclePeriodCustom, 0),
      DateTime(2026, 1, 2, 6),
    );
  });

  test('欠多次：从旧 next_at 逐期推进，最多 120 期', () {
    final start = DateTime(2020, 1, 1, 8);
    final occ = planCycleOccurrences(
      nextMs: start.millisecondsSinceEpoch,
      startMs: start.millisecondsSinceEpoch,
      endMs: 0,
      endMode: 0,
      addCount: 0,
      executeCount: 0,
      period: kCyclePeriodDay,
      num: 0,
      now: DateTime(2026, 1, 1),
    );
    expect(occ.length, kCycleMaxOccurrences);
    // 首条 = 持久化 next_at，后续严格递增
    expect(occ.first, start.millisecondsSinceEpoch);
    for (var i = 1; i < occ.length; i++) {
      expect(occ[i], greaterThan(occ[i - 1]));
    }
    // 下一次从最后一条继续，下一轮可接着追赶
    final nextAfter = nextAfterLastOccurrence(occ.last, kCyclePeriodDay, 0);
    expect(
      nextAfter,
      DateTime.fromMillisecondsSinceEpoch(occ.last)
          .add(const Duration(days: 1))
          .millisecondsSinceEpoch,
    );
  });

  test('只展开到 now：未来的一次也不生成', () {
    final start = DateTime(2026, 1, 10, 8);
    final occ = planCycleOccurrences(
      nextMs: start.millisecondsSinceEpoch,
      startMs: start.millisecondsSinceEpoch,
      endMs: 0,
      endMode: 0,
      addCount: 0,
      executeCount: 0,
      period: kCyclePeriodWeek,
      num: 0,
      now: DateTime(2026, 1, 24, 7),
    );
    expect(occ.length, 2, reason: '1-10、1-17 到期；1-24 08:00 尚未到');
  });

  test('结束模式：按期数/到期日停止', () {
    final start = DateTime(2026, 1, 1, 8);
    final byCount = planCycleOccurrences(
      nextMs: start.millisecondsSinceEpoch,
      startMs: start.millisecondsSinceEpoch,
      endMs: 0,
      endMode: 2,
      addCount: 1,
      executeCount: 3,
      period: kCyclePeriodDay,
      num: 0,
      now: DateTime(2026, 2, 1),
    );
    expect(byCount.length, 2, reason: '已生成 1 期，上限 3 → 再生成 2 期');

    final byDate = planCycleOccurrences(
      nextMs: start.millisecondsSinceEpoch,
      startMs: start.millisecondsSinceEpoch,
      endMs: DateTime(2026, 1, 3, 9).millisecondsSinceEpoch,
      endMode: 1,
      addCount: 0,
      executeCount: 0,
      period: kCyclePeriodDay,
      num: 0,
      now: DateTime(2026, 2, 1),
    );
    expect(byDate.length, 3, reason: '1-1、1-2、1-3 到期；1-4 超过 end');
  });

  test('普通工作日：周六起点顺延到周一，周末不生成', () {
    final saturday = DateTime(2026, 1, 3, 8);
    final occ = planCycleOccurrences(
      nextMs: saturday.millisecondsSinceEpoch,
      startMs: saturday.millisecondsSinceEpoch,
      endMs: 0,
      endMode: 0,
      addCount: 0,
      executeCount: 0,
      period: kCyclePeriodDay,
      num: 1,
      now: DateTime(2026, 1, 10, 7),
      workday: kCycleWorkdayWeekday,
    );
    final days = occ
        .map((ms) => DateTime.fromMillisecondsSinceEpoch(ms))
        .toList();
    expect(days.first, DateTime(2026, 1, 5, 8));
    expect(days.map((d) => d.weekday), everyElement(lessThan(6)));
    expect(days.length, 5, reason: '1-5 至 1-9 五个工作日');
  });

  test('法定工作日：放假跳过、周末补班照常生成', () {
    final start = DateTime(2026, 1, 1, 8);
    final occ = planCycleOccurrences(
      nextMs: start.millisecondsSinceEpoch,
      startMs: start.millisecondsSinceEpoch,
      endMs: 0,
      endMode: 0,
      addCount: 0,
      executeCount: 0,
      period: kCyclePeriodDay,
      num: 1,
      now: DateTime(2026, 1, 5, 7),
      workday: kCycleWorkdayLegal,
      holidays: const <String, bool>{'01-01': true, '01-04': false},
    );
    final days = occ
        .map((ms) => DateTime.fromMillisecondsSinceEpoch(ms))
        .toList();
    // 1-1 放假；1-2(五)、1-3(六)、1-4(日但补班) 中 1-3 跳过；
    // 1-5(一) 08:00 尚未到（now 07:00）。
    expect(days, <DateTime>[DateTime(2026, 1, 2, 8), DateTime(2026, 1, 4, 8)]);
  });

  test('法定节假日数据不可用时拒绝展开，不退化成周一至周五', () {
    expect(
      () => planCycleOccurrences(
        nextMs: DateTime(2026, 1, 1, 8).millisecondsSinceEpoch,
        startMs: DateTime(2026, 1, 1, 8).millisecondsSinceEpoch,
        endMs: 0,
        endMode: 0,
        addCount: 0,
        executeCount: 0,
        period: kCyclePeriodDay,
        num: 1,
        now: DateTime(2026, 1, 5),
        workday: kCycleWorkdayLegal,
        holidaysAvailable: false,
      ),
      throwsStateError,
    );
  });
}
