//! 源日期 → UTC 毫秒。
//!
//! 小星导出的日期通常是本地墙钟文本 `yyyy-MM-dd HH:mm:ss`，没有时区；不同版本
//! 也可能用 `/` 分隔、省略秒或只给日期。本模块容错接受这些写法，并按
//! **固定 UTC+8** 解释（不取设备当前 offset，也不依赖 tz 数据库）：
//! `utc_ms = 本地墙钟 - 8h`。跨月/跨年由减法自然得到。
//!
//! 数值单元格按 Excel 1900 日期序列还原；序列 60（不存在的 1900-02-29）按
//! Excel 的历史约定保留偏移。

use crate::timeutil::{days_from_civil, days_in_month, DAY_MS};

const HOUR_MS: i64 = 3_600_000;
const MINUTE_MS: i64 = 60_000;
const SECOND_MS: i64 = 1_000;
const UTC8_OFFSET_MS: i64 = 8 * HOUR_MS;

/// Excel 1900 日期系统中序列 1（1900-01-01）对应的基准偏移。
const EXCEL_EPOCH_BEFORE_LEAP_BUG: i32 = -25568;
/// 序列 >= 60 时 Excel 多算了一天（不存在的 1900-02-29），基准再提前一天。
const EXCEL_EPOCH_AFTER_LEAP_BUG: i32 = -25569;

/// 解析日期文本（容错），按 UTC+8 返回 UTC 毫秒。
///
/// 接受：`yyyy-MM-dd HH:mm:ss`、`yyyy/M/d H:mm`、`yyyy-MM-dd` 等；秒可省略。
pub fn parse_local_datetime_utc8(text: &str) -> Result<i64, String> {
    let text = text.trim();
    if text.is_empty() {
        return Err("日期为空".to_string());
    }
    let normalized = text.replace('/', "-").replace(['T', 't'], " ");
    let mut parts = normalized.split_whitespace();
    let date = parts.next().ok_or_else(|| "日期为空".to_string())?;
    let time = parts.next().unwrap_or("00:00:00");
    if parts.next().is_some() {
        return Err("日期格式无法识别".to_string());
    }

    let date_parts: Vec<&str> = date.split('-').collect();
    if date_parts.len() != 3 {
        return Err("日期必须是 yyyy-MM-dd".to_string());
    }
    let year = parse_number(date_parts[0], "年份")?;
    let month = parse_number(date_parts[1], "月份")?;
    let day = parse_number(date_parts[2], "日")?;
    if !(1900..=9999).contains(&year) {
        return Err("年份超出范围".to_string());
    }
    if !(1..=12).contains(&month) {
        return Err("月份非法".to_string());
    }
    if day == 0 || day > days_in_month(year as i32, month) {
        return Err("日期非法".to_string());
    }

    let time_parts: Vec<&str> = time.split(':').collect();
    if !(2..=3).contains(&time_parts.len()) {
        return Err("时间必须是 HH:mm[:ss]".to_string());
    }
    let hour = parse_number(time_parts[0], "小时")?;
    let minute = parse_number(time_parts[1], "分钟")?;
    let second = if time_parts.len() == 3 {
        parse_number(time_parts[2], "秒")?
    } else {
        0
    };
    if hour > 23 || minute > 59 || second > 59 {
        return Err("时间非法".to_string());
    }

    let days = days_from_civil(year as i32, month, day);
    let local_ms = days * DAY_MS
        + i64::from(hour) * HOUR_MS
        + i64::from(minute) * MINUTE_MS
        + i64::from(second) * SECOND_MS;
    Ok(local_ms - UTC8_OFFSET_MS)
}

/// 数值日期单元格按 Excel 1900 日期序列还原为 UTC+8 墙钟的 UTC 毫秒。
///
/// 这里的小数运算只用于把 Excel 的“日 + 当日小数”还原成毫秒，不涉及金额。
#[allow(clippy::float_arithmetic)]
pub fn parse_excel_serial_utc8(value: f64) -> Result<i64, String> {
    if !value.is_finite() {
        return Err("日期不是有限数值".to_string());
    }
    if !(0.0..=2_958_465.0).contains(&value) {
        return Err("数值日期超出范围".to_string());
    }
    let serial_days = value.floor() as i32;
    let base = if serial_days >= 60 {
        EXCEL_EPOCH_AFTER_LEAP_BUG
    } else {
        EXCEL_EPOCH_BEFORE_LEAP_BUG
    };
    let days = i64::from(base + serial_days);
    // 浮点小数转当日毫秒；四舍五入到秒，避免 Excel 浮点尾数制造 1 秒偏差。
    let fraction_ms = ((value.fract() * (DAY_MS as f64)).round() as i64).min(DAY_MS - 1);
    Ok(days * DAY_MS + fraction_ms - UTC8_OFFSET_MS)
}

fn parse_number(text: &str, what: &str) -> Result<u32, String> {
    if text.is_empty() {
        return Err(format!("{what}为空"));
    }
    let mut value = 0u32;
    for byte in text.bytes() {
        if !byte.is_ascii_digit() {
            return Err(format!("{what}包含非数字"));
        }
        value = value
            .checked_mul(10)
            .and_then(|n| n.checked_add(u32::from(byte - b'0')))
            .ok_or_else(|| format!("{what}超出范围"))?;
    }
    Ok(value)
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]

    use super::*;

    #[test]
    fn interprets_wall_clock_as_utc_plus_8() {
        let midnight = parse_local_datetime_utc8("2026-01-01 08:00:00").unwrap();
        assert_eq!(
            midnight,
            days_from_civil(2026, 1, 1) * DAY_MS,
            "本地 08:00 等于 UTC 00:00"
        );
        let before = parse_local_datetime_utc8("2026-01-01 07:59:59").unwrap();
        assert_eq!(
            before,
            days_from_civil(2025, 12, 31) * DAY_MS + 23 * HOUR_MS + 59 * MINUTE_MS + 59 * SECOND_MS
        );
    }

    #[test]
    fn crosses_month_and_year_boundaries() {
        let march_first = parse_local_datetime_utc8("2026-03-01 00:00:00").unwrap();
        assert_eq!(
            march_first,
            days_from_civil(2026, 2, 28) * DAY_MS + 16 * HOUR_MS,
            "UTC+8 的 3 月 1 日 00:00 是 UTC 2 月 28 日 16:00"
        );
        let new_year = parse_local_datetime_utc8("2026-01-01 00:00:00").unwrap();
        assert_eq!(
            new_year,
            days_from_civil(2025, 12, 31) * DAY_MS + 16 * HOUR_MS
        );
    }

    #[test]
    fn accepts_slash_unpadded_and_missing_seconds() {
        let expected = parse_local_datetime_utc8("2026-01-02 03:04:05").unwrap();
        assert_eq!(
            parse_local_datetime_utc8("2026/1/2 3:04:05").unwrap(),
            expected
        );
        assert_eq!(
            parse_local_datetime_utc8("2026/01/02 03:04").unwrap(),
            expected - SECOND_MS * 5
        );
        assert_eq!(
            parse_local_datetime_utc8("2026-01-02").unwrap(),
            parse_local_datetime_utc8("2026-01-02 00:00:00").unwrap()
        );
    }

    #[test]
    fn rejects_impossible_dates_and_times() {
        assert!(parse_local_datetime_utc8("2026-02-30 00:00:00").is_err());
        assert!(parse_local_datetime_utc8("2026-13-01 00:00:00").is_err());
        assert!(parse_local_datetime_utc8("2026-01-01 24:00:00").is_err());
        assert!(parse_local_datetime_utc8("not a date").is_err());
        assert!(parse_local_datetime_utc8("").is_err());
    }

    #[test]
    fn converts_excel_serials() {
        // 1900-01-01 的 Excel 序列是 1。
        assert_eq!(
            parse_excel_serial_utc8(1.0).unwrap(),
            parse_local_datetime_utc8("1900-01-01 00:00:00").unwrap()
        );
        // 1900-03-01（序列 61）跨过 Excel 虚构的 1900-02-29。
        assert_eq!(
            parse_excel_serial_utc8(61.0).unwrap(),
            parse_local_datetime_utc8("1900-03-01 00:00:00").unwrap()
        );
        assert!(parse_excel_serial_utc8(f64::NAN).is_err());
        assert!(parse_excel_serial_utc8(-1.0).is_err());
    }
}
