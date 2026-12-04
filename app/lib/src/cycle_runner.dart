// 周期到期补跑的宿主入口（F2-03 日期触发/启动补跑）。
//
// 与周期页共用同一套本地日历展开（`cycles.dart`）：Flutter 只负责把 `next_at`
// 到 `now` 的 occurrence 按设备日历展开，Rust 校验并落库。此入口可由外壳在
// 启动/回到前台（以及后续日期改变广播）重复调用；Rust 的 `next_at` 推进使补跑幂等。
library;

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show Int64List;

import 'cycles.dart';
import 'db.dart';
import 'holiday_service.dart';
import 'rust/api.dart';

/// 执行当前账本的到期周期补跑，返回本次新生成的明细数（失败返回 0）。
///
/// 失败不抛出：后台补跑不应打断启动/回到前台；下次调用会继续追赶。
Future<int> runDueCyclesForCurrentBook({DateTime? now}) async {
  try {
    final info = await ensureDb();
    final before = await listCycles(bookId: info.bookId);
    final localNow = now ?? DateTime.now();
    // 工作日周期必须与周期页用同一套日历：复用同一展开函数，并带上工作日
    // 规则与节假日覆盖；否则首页会把「每工作日」当自然日补跑，多记周末。
    final years = <int>{
      localNow.year,
      for (final row in before.rows)
        if (row.workday.toInt() == kCycleWorkdayLegal && row.nextCreateMs > 0)
          DateTime.fromMillisecondsSinceEpoch(row.nextCreateMs.toInt()).year,
    };
    final holidayByYear = <int, HolidayYearData>{};
    for (final year in years) {
      holidayByYear[year] = await HolidayService.loadYearDataCached(year);
    }
    final mergedHolidays = <String, bool>{
      for (final data in holidayByYear.values) ...data.overrides,
    };
    bool availableThrough(int nextMs) {
      if (nextMs <= 0) return true;
      final startYear = DateTime.fromMillisecondsSinceEpoch(nextMs).year;
      for (var y = startYear; y <= localNow.year; y++) {
        if (holidayByYear[y]?.available != true) return false;
      }
      return true;
    }

    final plans = <CycleScheduleDto>[];
    for (final row in before.rows) {
      final workday = row.workday.toInt();
      final available =
          workday != kCycleWorkdayLegal ||
          availableThrough(row.nextCreateMs.toInt());
      // 与周期页共用同一到期计划：缺日历的行返回 null（跳过，下次补齐再追赶）。
      final plan = planDueCycleRow(
        row,
        now: localNow,
        holidays: mergedHolidays,
        holidaysAvailable: available,
      );
      if (plan == null) continue;
      plans.add(
        CycleScheduleDto(
          cycleId: row.id,
          occurrenceMs: Int64List.fromList(plan.occurrences),
          nextAfterMs: plan.nextAfter,
        ),
      );
    }
    if (plans.isEmpty) return 0;
    final report = await runCyclesWithSchedule(
      items: plans,
      nowMs: localNow.millisecondsSinceEpoch,
    );
    return report.generated.toInt();
  } catch (_) {
    return 0;
  }
}
