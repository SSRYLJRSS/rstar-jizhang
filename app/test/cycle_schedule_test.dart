// RP-05 纯 Dart 测试：周期按真实本地日历推进（月/季/年 clamp、自定义 N 天、追赶上限）。
import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/cycles.dart';
import 'package:rstar_flutter/src/rust/api.dart';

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

  test('首页工作日补跑：周五起、周日补跑只出周五，下期周一，重跑不重复', () {
    // 2026-11-06 是周五；周日晚补跑（首页/周期页共用同一展开函数）。
    final friday = DateTime(2026, 11, 6, 8);
    final sunday = DateTime(2026, 11, 8, 20);
    List<int> plan(int nextMs, {int added = 0, Map<String, bool> holidays = const {}}) =>
        planCycleOccurrences(
          nextMs: nextMs,
          startMs: friday.millisecondsSinceEpoch,
          endMs: 0,
          endMode: 2,
          addCount: added,
          executeCount: 3,
          period: kCyclePeriodDay,
          num: 0,
          now: sunday,
          workday: kCycleWorkdayLegal,
          holidays: holidays,
        );

    final first = plan(friday.millisecondsSinceEpoch);
    expect(
      first,
      <int>[friday.millisecondsSinceEpoch],
      reason: '周六/周日不是法定工作日，只补周五那一笔',
    );
    final next = nextAfterLastOccurrence(
      first.last,
      kCyclePeriodDay,
      0,
      workday: kCycleWorkdayLegal,
    );
    expect(DateTime.fromMillisecondsSinceEpoch(next), DateTime(2026, 11, 9, 8));

    // 游标已推进到周一：同一天再开首页/周期页都不再生成。
    expect(plan(next, added: 1), isEmpty);

    // 调休补班：11-08（周日）标记为工作日 → 周五 + 周日本身各一笔。
    final withMakeup = plan(
      friday.millisecondsSinceEpoch,
      holidays: const <String, bool>{'11-08': false},
    );
    expect(withMakeup, <int>[
      friday.millisecondsSinceEpoch,
      DateTime(2026, 11, 8, 8).millisecondsSinceEpoch,
    ]);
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

  test('首页与周期页共用同一到期计划（双入口一致、重跑不重复）', () {
    CycleRowDto row({required int nextMs}) => CycleRowDto(
      id: 1,
      name: 'Workday',
      detailType: 0,
      amountCents: 100000,
      period: kCyclePeriodDay,
      workday: kCycleWorkdayLegal,
      cycleType: 0,
      sort: 0,
      isError: false,
      errorMsg: '',
      planId: 0,
      planSeq: 0,
      planKind: 0,
      familyTargetCents: 0,
      familyFromAccountId: 0,
      num: 0,
      nextCreateMs: nextMs,
      startMs: nextMs,
      endMs: 0,
      isPause: false,
      imported: false,
      accountId: 1,
      groupId: 1,
      categoryId: 1,
      remark: '',
      endMode: 0,
      addCount: 0,
      executeCount: 3,
    );

    final friday = DateTime(2026, 11, 6, 8);
    final sunday = DateTime(2026, 11, 8, 20);
    const holidays = <String, bool>{'11-08': false};

    // 首页入口：周日补跑，只出周五与补班周日两笔。
    final home = planDueCycleRow(
      row(nextMs: friday.millisecondsSinceEpoch),
      now: sunday,
      holidays: holidays,
    );
    expect(home, isNotNull);
    expect(home!.occurrences, <int>[
      friday.millisecondsSinceEpoch,
      DateTime(2026, 11, 8, 8).millisecondsSinceEpoch,
    ]);
    // 下期 = 周一（11-09）。
    expect(
      DateTime.fromMillisecondsSinceEpoch(home.nextAfter),
      DateTime(2026, 11, 9, 8),
    );

    // 周期页入口：同一行以下期游标重跑，未来无到期 → 不再生成。
    final cyclesPage = planDueCycleRow(
      row(nextMs: home.nextAfter),
      now: sunday,
      holidays: holidays,
    );
    expect(cyclesPage, isNull);

    // 缺法定日历：两个入口都返回 null（不按周一至周五硬算）。
    expect(
      planDueCycleRow(
        row(nextMs: friday.millisecondsSinceEpoch),
        now: sunday,
        holidaysAvailable: false,
      ),
      isNull,
    );
  });
}
