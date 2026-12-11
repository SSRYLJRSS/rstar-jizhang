//! 源日期文本 → UTC 毫秒。
//!
//! 小星导出的日期是本地墙钟文本 `yyyy-MM-dd HH:mm:ss`，没有时区。本卡按
//! **固定 UTC+8** 解释（不取设备当前 offset，也不依赖 tz 数据库）：
//! `utc_ms = 本地墙钟 - 8h`。跨月/跨年由减法自然得到。

use crate::timeutil::{days_from_civil, days_in_month, DAY_MS};

const HOUR_MS: i64 = 3_600_000;
const MINUTE_MS: i64 = 60_000;
const SECOND_MS: i64 = 1_000;
const UTC8_OFFSET_MS: i64 = 8 * HOUR_MS;

/// 解析 `yyyy-MM-dd HH:mm:ss` 文本，按 UTC+8 返回 UTC 毫秒。
pub fn parse_local_datetime_utc8(text: &str) -> Result<i64, String> {
    let bytes = text.as_bytes();
    if bytes.len() != 19 {
        return Err("必须是 yyyy-MM-dd HH:mm:ss 文本".to_string());
    }
    if bytes[4] != b'-'
        || bytes[7] != b'-'
        || bytes[10] != b' '
        || bytes[13] != b':'
        || bytes[16] != b':'
    {
        return Err("必须是 yyyy-MM-dd HH:mm:ss 文本".to_string());
    }
    let year = digits(bytes, 0, 4)?;
    let month = digits(bytes, 5, 2)?;
    let day = digits(bytes, 8, 2)?;
    let hour = digits(bytes, 11, 2)?;
    let minute = digits(bytes, 14, 2)?;
    let second = digits(bytes, 17, 2)?;
    if !(1900..=9999).contains(&year) {
        return Err("年份超出范围".to_string());
    }
    if !(1..=12).contains(&month) {
        return Err("月份非法".to_string());
    }
    if day == 0 || day > days_in_month(year as i32, month) {
        return Err("日期非法".to_string());
    }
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

fn digits(bytes: &[u8], start: usize, len: usize) -> Result<u32, String> {
    let part = bytes
        .get(start..start + len)
        .ok_or_else(|| "日期截断".to_string())?;
    let mut value = 0u32;
    for byte in part {
        if !byte.is_ascii_digit() {
            return Err("日期包含非数字".to_string());
        }
        value = value * 10 + u32::from(byte - b'0');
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
    fn rejects_invalid_or_numeric_dates() {
        assert!(parse_local_datetime_utc8("2026-02-30 00:00:00").is_err());
        assert!(parse_local_datetime_utc8("2026-13-01 00:00:00").is_err());
        assert!(parse_local_datetime_utc8("2026-01-01 24:00:00").is_err());
        assert!(parse_local_datetime_utc8("2026/01/01 00:00:00").is_err());
        assert!(parse_local_datetime_utc8("2026-01-01").is_err());
        assert!(parse_local_datetime_utc8("2026-01-01 00:00").is_err());
    }
}
