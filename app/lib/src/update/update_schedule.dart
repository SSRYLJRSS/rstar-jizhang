// 自动检查的检查点判定（纯函数，无 IO）。
//
// 检查点用本地墙钟的 09:00 / 16:00，而不是「距上次检查满 24h」：固定时刻才能让
// 一天两次的节奏真正生效。判断「最近检查点查没查过」只依赖 [UpdateState.lastCheckMs]
// 一个真值（它只在检查成功时写入），不额外保存 slot，避免两个字段互相矛盾。
library;

import 'update_state.dart';

/// 每天自动检查的本地整点（09:00 与 16:00）。
const List<int> kUpdateCheckpointHours = <int>[9, 16];

/// 时钟回拨容差。
///
/// 超过这个幅度仍记录在「未来」时，视为状态不可信并补查一次；小幅回拨按派生
/// 检查点比较，最多等到时钟追平，避免来回重查。
const Duration kUpdateClockSkewTolerance = Duration(hours: 1);

/// [localNow] 之前（含整点）最近的一个检查点。
///
/// 跨天用「日期减一天再构造」而不是减 24 小时：夏令时切换日不会偏到 15:00/17:00。
DateTime latestUpdateCheckpoint(DateTime localNow) {
  final local = localNow.toLocal();
  final evening = kUpdateCheckpointHours[1];
  final morning = kUpdateCheckpointHours[0];
  final todayEvening = DateTime(local.year, local.month, local.day, evening);
  if (!todayEvening.isAfter(local)) return todayEvening;
  final todayMorning = DateTime(local.year, local.month, local.day, morning);
  if (!todayMorning.isAfter(local)) return todayMorning;
  return DateTime(local.year, local.month, local.day - 1, evening);
}

/// 严格晚于 [localNow] 的下一个检查点（前台定时器用它排下一次）。
DateTime nextUpdateCheckpoint(DateTime localNow) {
  final local = localNow.toLocal();
  final morning = kUpdateCheckpointHours[0];
  final evening = kUpdateCheckpointHours[1];
  final todayMorning = DateTime(local.year, local.month, local.day, morning);
  if (todayMorning.isAfter(local)) return todayMorning;
  final todayEvening = DateTime(local.year, local.month, local.day, evening);
  if (todayEvening.isAfter(local)) return todayEvening;
  return DateTime(local.year, local.month, local.day + 1, morning);
}

/// 检查点的本地墙钟键（`yyyy-MM-ddTHH:mm`，仅用于比较先后）。
String updateCheckpointKey(DateTime localSlot) {
  final local = localSlot.toLocal();
  String two(int value) => value.toString().padLeft(2, '0');
  return '${local.year.toString().padLeft(4, '0')}-'
      '${two(local.month)}-${two(local.day)}T'
      '${two(local.hour)}:${two(local.minute)}';
}

/// 自动路径是否该在本次触发时检查。
///
/// 规则：
/// - 关闭自动检查 → 否；
/// - 从未成功检查（`lastCheckMs <= 0`）→ 是；
/// - `lastCheckMs` 明显在未来（时钟回拨超过容差）→ 补查一次；
/// - 否则比较「当前最近检查点」与「上次成功检查所属检查点」，后者更早才查。
///
/// 失败退避与手动绕过不在这里判断，由调用方叠加。
bool isUpdateCheckDue(UpdateState state, DateTime localNow, int nowMs) {
  if (!state.autoCheck) return false;
  if (state.lastCheckMs <= 0) return true;
  if (state.lastCheckMs > nowMs + kUpdateClockSkewTolerance.inMilliseconds) {
    return true;
  }
  final current = latestUpdateCheckpoint(localNow);
  final lastLocal = DateTime.fromMillisecondsSinceEpoch(state.lastCheckMs);
  final last = latestUpdateCheckpoint(lastLocal);
  return updateCheckpointKey(current).compareTo(updateCheckpointKey(last)) > 0;
}
