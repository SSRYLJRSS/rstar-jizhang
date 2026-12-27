// 周期到期补跑的宿主入口（F2-03 / A16 / CT-06）。
//
// 与周期页共用同一套本地日历展开（`cycles.dart`）：Flutter 只负责把 `next_at`
// 到 `now` 的 occurrence 按设备日历展开，Rust 校验并落库。
//
// 隐私红线（A16）：本入口永远只读本地节假日缓存（零联网），无论
// `holiday_online_enabled` 开关开/关：
// - 缓存可用：正常执行并推进 `next_create_ms`；
// - 仅 `workday == 2` 且 `[startYear..=now.year]` 缓存不可用时跳过执行，
//   绝不推进 `next_create_ms`、绝不清历史，并写 `configs.cycle_holiday_skipped_hint`；
// - 已无缺缓存的活跃法定工作日周期（或缓存恢复并补跑成功）后自动清除提示键。
library;

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show Int64List;

import 'cycles.dart';
import 'db.dart';
import 'holiday_service.dart';
import 'rust/api.dart';

/// 执行当前账本的到期周期补跑，返回本次新生成的明细数（失败返回 0）。
///
/// 失败不抛出：后台补跑不应打断启动/回到前台；下次调用会继续追赶。
Future<int> runDueCyclesForCurrentBook({
  DateTime? now,
  Future<AppInfo> Function()? loadInfo,
  Future<CyclesPageDto> Function(int bookId)? fetchCycles,
  Future<HolidayYearData> Function(int year)? loadHolidayCached,
  HolidayConfigReader? readConfig,
  HolidayConfigWriter? writeConfig,
  Future<CycleRunReportDto> Function(List<CycleScheduleDto> items, int nowMs)?
  executeSchedule,
}) async {
  try {
    final info = await (loadInfo ?? ensureDb)();
    final before = await (fetchCycles ?? ((int id) => listCycles(bookId: id)))(
      info.bookId,
    );
    final localNow = now ?? DateTime.now();
    final reader = readConfig ?? ((String key) => getConfig(key: key));
    final writer =
        writeConfig ??
        ((String key, String value) => setConfig(key: key, value: value));
    final cachedLoader =
        loadHolidayCached ??
        ((int year) =>
            HolidayService.loadYearDataCached(year, readConfig: reader));

    // 收集所有活跃非错误法定工作日周期覆盖的 [startYear..=now.year]。
    final years = requiredHolidayYearsForDueCycles(before.rows, localNow);
    final holidayByYear = <int, HolidayYearData>{};
    for (final year in years) {
      holidayByYear[year] = await cachedLoader(year);
    }
    final mergedHolidays = <String, bool>{
      for (final data in holidayByYear.values) ...data.overrides,
    };

    final missingYears = <int>{};
    final plans = <CycleScheduleDto>[];
    for (final row in before.rows) {
      final missing = missingHolidayYearsForRow(
        row,
        now: localNow,
        holidayByYear: holidayByYear,
      );
      if (missing.isNotEmpty) {
        missingYears.addAll(missing);
        continue;
      }
      final plan = planDueCycleRow(
        row,
        now: localNow,
        holidays: mergedHolidays,
        holidaysAvailable: true,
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

    var generated = 0;
    if (plans.isNotEmpty) {
      final runner =
          executeSchedule ??
          ((List<CycleScheduleDto> items, int nowMs) =>
              runCyclesWithSchedule(items: items, nowMs: nowMs));
      final report = await runner(plans, localNow.millisecondsSinceEpoch);
      generated = report.generated.toInt();
    }

    // 补跑执行成功后再维护提示键，避免执行失败误清提示。
    if (missingYears.isNotEmpty) {
      final sorted = missingYears.toList()..sort();
      await writer(kCycleHolidaySkippedHintKey, sorted.join(','));
    } else {
      await _clearHintIfPresent(reader, writer);
    }
    return generated;
  } catch (e, st) {
    debugPrint('[cycle_runner] backfill failed: $e\n$st');
    return 0;
  }
}

Future<void> _clearHintIfPresent(
  HolidayConfigReader reader,
  HolidayConfigWriter writer,
) async {
  try {
    final existing = await reader(kCycleHolidaySkippedHintKey);
    if (existing.isNotEmpty) {
      await writer(kCycleHolidaySkippedHintKey, '');
    }
  } catch (e) {
    debugPrint('[cycle_runner] clear skipped hint failed: $e');
  }
}
