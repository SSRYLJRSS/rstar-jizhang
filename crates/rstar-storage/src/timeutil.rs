//! 账单月归属与公历日期换算（无外部依赖，纯函数）。
//!
//! 时间一律 i64 毫秒 UTC（ADR-8）。月/日边界按 UTC 日期计算：
//! 渲染层负责本地时区，本模块供按月聚合时划定自然时间窗口。
//!
//! 账单月归属规则移植原 App `DetailEntity.s(Date)`（见调研报告 §3）：
//! 设账本 `month_start`（1..31，1 = 自然月），日期 >= month_start 则属当月账单月，
//! 否则属上一个账单月。

/// 一天的毫秒数。
pub const DAY_MS: i64 = 86_400_000;

/// 公历日期 → 自 1970-01-01 起的天数（Howard Hinnant `days_from_civil` 算法）。
pub fn days_from_civil(y: i32, m: u32, d: u32) -> i64 {
    let y = i64::from(y) - i64::from(m <= 2);
    let era = if y >= 0 { y } else { y - 399 } / 400;
    let yoe = y - era * 400; // [0, 399]
    let mp = (i64::from(m) + 9) % 12; // 三月 = 0
    let doy = (153 * mp + 2) / 5 + i64::from(d) - 1; // [0, 365]
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy; // [0, 146096]
    era * 146_097 + doe - 719_468
}

/// 自 1970-01-01 起的天数 → 公历日期 `(y, m, d)`（Howard Hinnant `civil_from_days` 算法）。
pub fn civil_from_days(z: i64) -> (i32, u32, u32) {
    let z = z + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = z - era * 146_097; // [0, 146096]
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365; // [0, 399]
    let y = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100); // [0, 365]
    let mp = (5 * doy + 2) / 153; // [0, 11]
    let d = doy - (153 * mp + 2) / 5 + 1; // [1, 31]
    let m = if mp < 10 { mp + 3 } else { mp - 9 }; // [1, 12]
    let y = if m <= 2 { y + 1 } else { y };
    (y as i32, m as u32, d as u32)
}

/// 某年某月的天数。
pub fn days_in_month(y: i32, m: u32) -> u32 {
    match m {
        1 | 3 | 5 | 7 | 8 | 10 | 12 => 31,
        4 | 6 | 9 | 11 => 30,
        2 => {
            if (y % 4 == 0 && y % 100 != 0) || y % 400 == 0 {
                29
            } else {
                28
            }
        }
        _ => 0,
    }
}

/// 把 month_start 夹到该月实际存在的日期（month_start=31 在 2 月按 28/29 算）。
fn effective_month_start(y: i32, m: u32, month_start: u32) -> u32 {
    let ms = month_start.clamp(1, 31);
    ms.min(days_in_month(y, m))
}

/// 上一年的上一个月份 `(y, m)`。
fn prev_month(y: i32, m: u32) -> (i32, u32) {
    if m == 1 {
        (y - 1, 12)
    } else {
        (y, m - 1)
    }
}

/// 下一月份 `(y, m)`。
fn next_month(y: i32, m: u32) -> (i32, u32) {
    if m == 12 {
        (y + 1, 1)
    } else {
        (y, m + 1)
    }
}

/// `ts_ms` 所在账单月的起点（该月 month_start 日 00:00 的 UTC 毫秒）。
///
/// 规则（对齐原 App）：日期 >= month_start 属当月账单月，否则属上一个账单月。
/// `month_start = 1` 即自然月。
pub fn billing_month_start_ms(ts_ms: i64, month_start: u32) -> i64 {
    let days = ts_ms.div_euclid(DAY_MS);
    let (y, m, d) = civil_from_days(days);
    let eff = effective_month_start(y, m, month_start);
    let start_days = if d >= eff {
        days_from_civil(y, m, eff)
    } else {
        let (py, pm) = prev_month(y, m);
        days_from_civil(py, pm, effective_month_start(py, pm, month_start))
    };
    start_days * DAY_MS
}

/// `ts_ms` 所在账单月的下一个账单月起点（窗口右端，左闭右开）。
pub fn next_billing_month_start_ms(ts_ms: i64, month_start: u32) -> i64 {
    let start_days = billing_month_start_ms(ts_ms, month_start).div_euclid(DAY_MS);
    let (y, m, _) = civil_from_days(start_days);
    let (ny, nm) = next_month(y, m);
    let end_days = days_from_civil(ny, nm, effective_month_start(ny, nm, month_start));
    end_days * DAY_MS
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]

    use super::*;

    /// 2026-01-15 12:00 UTC 的毫秒值（用于构造可读的测试时间）。
    fn utc_ms(y: i32, m: u32, d: u32, hour: i64) -> i64 {
        days_from_civil(y, m, d) * DAY_MS + hour * 3_600_000
    }

    #[test]
    fn civil_roundtrip() {
        for &(y, m, d) in &[(1970, 1, 1), (2000, 2, 29), (2026, 1, 31), (2100, 12, 31)] {
            let days = days_from_civil(y, m, d);
            assert_eq!(civil_from_days(days), (y, m, d));
        }
        assert_eq!(days_from_civil(1970, 1, 1), 0);
        assert_eq!(days_in_month(2000, 2), 29);
        assert_eq!(days_in_month(2026, 2), 28);
    }

    #[test]
    fn natural_month_attribution_month_start_1() {
        // month_start=1：月末前属当月，跨月 0 点后属次月
        let jan31 = utc_ms(2026, 1, 31, 23);
        assert_eq!(billing_month_start_ms(jan31, 1), utc_ms(2026, 1, 1, 0));
        let feb1 = utc_ms(2026, 2, 1, 0);
        assert_eq!(billing_month_start_ms(feb1, 1), utc_ms(2026, 2, 1, 0));
        assert_eq!(next_billing_month_start_ms(jan31, 1), utc_ms(2026, 2, 1, 0));
    }

    #[test]
    fn month_start_25_attribution_before_and_after_cutoff() {
        // 月末前：1 月 20 日（< 25）属上一个账单月（12/25 起）
        assert_eq!(
            billing_month_start_ms(utc_ms(2026, 1, 20, 12), 25),
            utc_ms(2025, 12, 25, 0)
        );
        // 月末后：1 月 31 日（>= 25）属当月账单月（1/25 起）
        assert_eq!(
            billing_month_start_ms(utc_ms(2026, 1, 31, 12), 25),
            utc_ms(2026, 1, 25, 0)
        );
        // 窗口右端：1/25 账单月到 2/25 结束
        assert_eq!(
            next_billing_month_start_ms(utc_ms(2026, 1, 26, 0), 25),
            utc_ms(2026, 2, 25, 0)
        );
    }

    #[test]
    fn month_start_31_clamped_in_short_month() {
        // 2 月只有 28 天：month_start=31 夹到 28
        assert_eq!(
            billing_month_start_ms(utc_ms(2026, 3, 1, 0), 31),
            utc_ms(2026, 2, 28, 0)
        );
        // 3/1 之前的 2/10 属 1/31 起的账单月
        assert_eq!(
            billing_month_start_ms(utc_ms(2026, 2, 10, 12), 31),
            utc_ms(2026, 1, 31, 0)
        );
    }

    #[test]
    fn attribution_is_monotonic_window() {
        // 任意账单月窗口 [start, next) 内的每个时刻归属同一账单月
        // 2026-05-21 >= month_start(20) → 属 5/20 起的账单月
        let start = billing_month_start_ms(utc_ms(2026, 5, 21, 10), 20);
        let end = next_billing_month_start_ms(utc_ms(2026, 5, 21, 10), 20);
        assert_eq!(start, utc_ms(2026, 5, 20, 0));
        assert_eq!(end, utc_ms(2026, 6, 20, 0));
        for probe in [start, start + DAY_MS / 2, end - 1] {
            assert_eq!(billing_month_start_ms(probe, 20), start);
        }
    }
}
