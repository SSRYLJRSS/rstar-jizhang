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
import 'rust/api.dart';

/// 执行当前账本的到期周期补跑，返回本次新生成的明细数（失败返回 0）。
///
/// 失败不抛出：后台补跑不应打断启动/回到前台；下次调用会继续追赶。
Future<int> runDueCyclesForCurrentBook({DateTime? now}) async {
  try {
    final info = await ensureDb();
    final before = await listCycles(bookId: info.bookId);
    final localNow = now ?? DateTime.now();
    final plans = <CycleScheduleDto>[];
    for (final row in before.rows) {
      if (row.imported ||
          row.period < 0 ||
          row.isPause ||
          row.nextCreateMs <= 0) {
        continue;
      }
      final occurrences = planCycleOccurrences(
        nextMs: row.nextCreateMs.toInt(),
        startMs: row.startMs.toInt(),
        endMs: row.endMs.toInt(),
        endMode: row.endMode.toInt(),
        addCount: row.addCount.toInt(),
        executeCount: row.executeCount.toInt(),
        period: row.period.toInt(),
        num: row.num.toInt(),
        now: localNow,
      );
      if (occurrences.isEmpty) continue;
      plans.add(
        CycleScheduleDto(
          cycleId: row.id,
          occurrenceMs: Int64List.fromList(occurrences),
          nextAfterMs: nextAfterLastOccurrence(
            occurrences.last,
            row.period.toInt(),
            row.num.toInt(),
          ),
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
