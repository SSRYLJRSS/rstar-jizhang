//! 本地时间字段换算与编辑器（纯逻辑，无平台依赖，WP-05 记账页时间编辑）。
//!
//! ADR-8：存储一律 i64 毫秒 UTC；本模块只做「UTC 毫秒 ↔ 本地年月日时分」
//! 的双向换算供 UI 编辑，`offset_ms` 由平台入口提供（安卓 JNI 日历 / 宿主环境变量）。
//! 日期换算复用 [`rstar_storage::timeutil`] 的纯函数。

use rstar_storage::timeutil::{civil_from_days, days_from_civil, days_in_month};

/// 一天毫秒数（自 timeutil 重新导出，方便本模块内使用）。
pub const DAY_MS: i64 = rstar_storage::timeutil::DAY_MS;

/// 一小时毫秒数。
pub const HOUR_MS: i64 = 3_600_000;

/// 一分钟毫秒数。
pub const MIN_MS: i64 = 60_000;

/// 年份编辑范围（账本场景合理区间）。
pub const YEAR_MIN: i32 = 2000;
/// 年份编辑范围上限。
pub const YEAR_MAX: i32 = 2100;

/// 本地时间的五个可编辑字段。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct LocalFields {
    /// 年
    pub year: i32,
    /// 月 1..=12
    pub month: u32,
    /// 日 1..=当月天数
    pub day: u32,
    /// 时 0..=23
    pub hour: u32,
    /// 分 0..=59
    pub minute: u32,
}

impl LocalFields {
    /// UTC 毫秒 → 本地字段（`offset_ms` = 本地相对 UTC 的偏移，东八区为 +8h）。
    pub fn from_utc_ms(ms: i64, offset_ms: i64) -> Self {
        let local = ms + offset_ms;
        let days = local.div_euclid(DAY_MS);
        let (y, m, d) = civil_from_days(days);
        let rem = local.rem_euclid(DAY_MS);
        Self {
            year: y,
            month: m,
            day: d,
            hour: (rem / HOUR_MS) as u32,
            minute: ((rem % HOUR_MS) / MIN_MS) as u32,
        }
    }

    /// 本地字段 → UTC 毫秒（日越界自动夹到当月最后一天）。
    pub fn to_utc_ms(self, offset_ms: i64) -> i64 {
        let day = self.day.clamp(1, days_in_month(self.year, self.month));
        let ms = days_from_civil(self.year, self.month, day) * DAY_MS
            + i64::from(self.hour) * HOUR_MS
            + i64::from(self.minute) * MIN_MS;
        ms - offset_ms
    }
}

/// 当前 UTC 时间（毫秒）。系统时钟早于纪元时按 0 处理。
pub fn now_utc_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| i64::try_from(d.as_millis()).unwrap_or(i64::MAX))
        .unwrap_or(0)
}

/// 时间编辑器：默认当前时间，五个字段可独立修改，修改后自动夹紧越界。
#[derive(Debug, Clone)]
pub struct TimeEditor {
    offset_ms: i64,
    fields: LocalFields,
}

impl TimeEditor {
    /// 以 `now_ms` 为初始值新建。
    pub fn new(now_ms: i64, offset_ms: i64) -> Self {
        Self {
            offset_ms,
            fields: LocalFields::from_utc_ms(now_ms, offset_ms),
        }
    }

    /// 当前字段。
    pub fn fields(&self) -> LocalFields {
        self.fields
    }

    /// 当前偏移（毫秒）。
    pub fn offset_ms(&self) -> i64 {
        self.offset_ms
    }

    /// 重置为当前时间。
    pub fn reset(&mut self, now_ms: i64) {
        self.fields = LocalFields::from_utc_ms(now_ms, self.offset_ms);
    }

    /// 设年（夹紧到 [`YEAR_MIN`]..=[`YEAR_MAX`]，日随当月天数夹紧）。
    pub fn set_year(&mut self, year: i32) {
        self.fields.year = year.clamp(YEAR_MIN, YEAR_MAX);
        self.clamp_day();
    }

    /// 设月（1..=12，日随当月天数夹紧）。
    pub fn set_month(&mut self, month: i32) {
        self.fields.month = month.clamp(1, 12) as u32;
        self.clamp_day();
    }

    /// 设日（夹紧到当月天数）。
    pub fn set_day(&mut self, day: i32) {
        self.fields.day = self.clamped_day(i64::from(day)) as u32;
    }

    /// 设时（0..=23）。
    pub fn set_hour(&mut self, hour: i32) {
        self.fields.hour = hour.clamp(0, 23) as u32;
    }

    /// 设分（0..=59）。
    pub fn set_minute(&mut self, minute: i32) {
        self.fields.minute = minute.clamp(0, 59) as u32;
    }

    /// 当前字段对应的 UTC 毫秒。
    pub fn value_ms(&self) -> i64 {
        self.fields.to_utc_ms(self.offset_ms)
    }

    fn clamp_day(&mut self) {
        self.fields.day = self.clamped_day(i64::from(self.fields.day)) as u32;
    }

    fn clamped_day(&self, day: i64) -> i64 {
        day.clamp(
            1,
            i64::from(days_in_month(self.fields.year, self.fields.month)),
        )
    }
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]

    use super::*;
    use rstar_storage::timeutil::days_from_civil;

    const CST: i64 = 8 * HOUR_MS; // 东八区

    /// UTC 毫秒快捷构造。
    fn utc_ms(y: i32, m: u32, d: u32, h: i64, mi: i64) -> i64 {
        days_from_civil(y, m, d) * DAY_MS + h * HOUR_MS + mi * MIN_MS
    }

    #[test]
    fn split_local_with_positive_offset() {
        // UTC 2025-12-31 16:00 == 北京 2026-01-01 00:00
        let f = LocalFields::from_utc_ms(utc_ms(2025, 12, 31, 16, 0), CST);
        assert_eq!(
            f,
            LocalFields {
                year: 2026,
                month: 1,
                day: 1,
                hour: 0,
                minute: 0
            }
        );
    }

    #[test]
    fn roundtrip_across_offset() {
        for offset in [-11 * HOUR_MS, 0, CST, 14 * HOUR_MS] {
            let base = utc_ms(2026, 6, 15, 9, 30);
            let f = LocalFields::from_utc_ms(base, offset);
            assert_eq!(f.to_utc_ms(offset), base);
        }
    }

    #[test]
    fn day_clamped_when_month_changes() {
        let mut ed = TimeEditor::new(utc_ms(2026, 1, 31, 10, 0), CST);
        ed.set_month(2);
        let f = ed.fields();
        assert_eq!((f.year, f.month, f.day), (2026, 2, 28));
        // 折回 1 月时日保持 28（不自动回弹 31）
        ed.set_month(1);
        assert_eq!(ed.fields().day, 28);
    }

    #[test]
    fn field_clamps() {
        let mut ed = TimeEditor::new(utc_ms(2026, 5, 20, 7, 5), CST);
        ed.set_year(100);
        assert_eq!(ed.fields().year, YEAR_MIN);
        ed.set_year(3000);
        assert_eq!(ed.fields().year, YEAR_MAX);
        ed.set_month(0);
        assert_eq!(ed.fields().month, 1);
        ed.set_month(13);
        assert_eq!(ed.fields().month, 12);
        ed.set_day(0);
        assert_eq!(ed.fields().day, 1);
        ed.set_hour(24);
        assert_eq!(ed.fields().hour, 23);
        ed.set_minute(-3);
        assert_eq!(ed.fields().minute, 0);
    }

    #[test]
    fn reset_and_value() {
        let t0 = utc_ms(2026, 3, 1, 2, 40);
        let mut ed = TimeEditor::new(t0, CST);
        ed.set_hour(18);
        ed.set_minute(59);
        let expect_local = LocalFields {
            year: 2026,
            month: 3,
            day: 1,
            hour: 18,
            minute: 59,
        };
        assert_eq!(ed.fields(), expect_local);
        assert_eq!(ed.value_ms(), expect_local.to_utc_ms(CST));
        let t1 = utc_ms(2026, 8, 9, 0, 1);
        ed.reset(t1);
        assert_eq!(LocalFields::from_utc_ms(t1, CST), ed.fields());
    }

    #[test]
    fn leap_day_handled() {
        let mut ed = TimeEditor::new(utc_ms(2028, 2, 29, 12, 0), 0);
        ed.set_year(2029); // 平年无 29 日
        assert_eq!(ed.fields().day, 28);
    }
}
