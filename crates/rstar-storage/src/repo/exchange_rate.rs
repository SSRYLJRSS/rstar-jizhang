//! 汇率仓储：`exchange_rates` 表（base 固定 CNY，rate_e8 = 1 CNY 可兑换 quote 主单位 ×1e8）。
//!
//! 读取优先规则（ADR-0077）：`rate_date <= local_date` 最近一条；同日多源
//! frankfurter 优先于 ecb；没有更早日期时取最早可得日（`> local_date`）并标记为估算。

use rusqlite::{Connection, OptionalExtension};

use crate::StorageError;

/// 单条历史汇率快照。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ExchangeRate {
    /// 汇率日期（YYYY-MM-DD）
    pub rate_date: String,
    /// 基准币种代码（CNY）
    pub base_code: String,
    /// 计价币种代码
    pub quote_code: String,
    /// 1 单位 base 可兑换的 quote 主单位 ×1e8
    pub rate_e8: i64,
    /// 来源：frankfurter / ecb
    pub source: String,
    /// 抓取时间（UTC 毫秒）
    pub fetched_ms: i64,
}

/// 某交易日的汇率解析结果。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ResolvedRate {
    /// 命中的汇率行
    pub rate: ExchangeRate,
    /// 无 `rate_date <= local_date` 的记录，回退到最早未来日期时为 true
    pub estimated: bool,
}

/// 汇率仓储。
pub struct ExchangeRateRepo<'a> {
    conn: &'a Connection,
}

impl<'a> ExchangeRateRepo<'a> {
    /// 基于连接构造。
    pub fn new(conn: &'a Connection) -> Self {
        Self { conn }
    }

    fn map(row: &rusqlite::Row) -> rusqlite::Result<ExchangeRate> {
        Ok(ExchangeRate {
            rate_date: row.get("rate_date")?,
            base_code: row.get("base_code")?,
            quote_code: row.get("quote_code")?,
            rate_e8: row.get("rate_e8")?,
            source: row.get("source")?,
            fetched_ms: row.get("fetched_ms")?,
        })
    }

    /// 写入或覆盖同主键（base, quote, date, source）的汇率行。
    pub fn upsert(&self, r: &ExchangeRate) -> Result<(), StorageError> {
        self.conn.execute(
            "INSERT OR REPLACE INTO exchange_rates(
                 rate_date, base_code, quote_code, rate_e8, source, fetched_ms)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
            rusqlite::params![
                r.rate_date,
                r.base_code,
                r.quote_code,
                r.rate_e8,
                r.source,
                r.fetched_ms
            ],
        )?;
        Ok(())
    }

    /// 取 `rate_date <= local_date` 最近一条；同日 frankfurter 优先于 ecb。
    pub fn lookup_on_or_before(
        &self,
        base_code: &str,
        quote_code: &str,
        local_date: &str,
    ) -> Result<Option<ExchangeRate>, StorageError> {
        let row = self
            .conn
            .query_row(
                "SELECT rate_date, base_code, quote_code, rate_e8, source, fetched_ms
                 FROM exchange_rates
                 WHERE base_code = ?1 AND quote_code = ?2 AND rate_date <= ?3
                 ORDER BY rate_date DESC,
                          CASE source WHEN 'frankfurter' THEN 0 ELSE 1 END
                 LIMIT 1",
                rusqlite::params![base_code, quote_code, local_date],
                Self::map,
            )
            .optional()?;
        Ok(row)
    }

    /// 取 `rate_date > local_date` 最早一条；同日 frankfurter 优先于 ecb。
    pub fn lookup_earliest_after(
        &self,
        base_code: &str,
        quote_code: &str,
        local_date: &str,
    ) -> Result<Option<ExchangeRate>, StorageError> {
        let row = self
            .conn
            .query_row(
                "SELECT rate_date, base_code, quote_code, rate_e8, source, fetched_ms
                 FROM exchange_rates
                 WHERE base_code = ?1 AND quote_code = ?2 AND rate_date > ?3
                 ORDER BY rate_date ASC,
                          CASE source WHEN 'frankfurter' THEN 0 ELSE 1 END
                 LIMIT 1",
                rusqlite::params![base_code, quote_code, local_date],
                Self::map,
            )
            .optional()?;
        Ok(row)
    }

    /// 按交易日解析：先取不晚于该日的最近一条，缺失时回退最早可得日并标 `estimated`。
    pub fn resolve_for_date(
        &self,
        base_code: &str,
        quote_code: &str,
        local_date: &str,
    ) -> Result<Option<ResolvedRate>, StorageError> {
        if let Some(rate) = self.lookup_on_or_before(base_code, quote_code, local_date)? {
            return Ok(Some(ResolvedRate {
                rate,
                estimated: false,
            }));
        }
        Ok(self
            .lookup_earliest_after(base_code, quote_code, local_date)?
            .map(|rate| ResolvedRate {
                rate,
                estimated: true,
            }))
    }

    /// 取该币种最新一条历史汇率（按日期降序、同日 frankfurter 优先），供清除手动汇率恢复缓存。
    pub fn latest(
        &self,
        base_code: &str,
        quote_code: &str,
    ) -> Result<Option<ExchangeRate>, StorageError> {
        let row = self
            .conn
            .query_row(
                "SELECT rate_date, base_code, quote_code, rate_e8, source, fetched_ms
                 FROM exchange_rates
                 WHERE base_code = ?1 AND quote_code = ?2
                 ORDER BY rate_date DESC,
                          CASE source WHEN 'frankfurter' THEN 0 ELSE 1 END
                 LIMIT 1",
                rusqlite::params![base_code, quote_code],
                Self::map,
            )
            .optional()?;
        Ok(row)
    }
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]

    use super::*;
    use crate::open_memory;

    fn rate(date: &str, quote: &str, rate_e8: i64, source: &str) -> ExchangeRate {
        ExchangeRate {
            rate_date: date.into(),
            base_code: "CNY".into(),
            quote_code: quote.into(),
            rate_e8,
            source: source.into(),
            fetched_ms: 1000,
        }
    }

    fn seeded_rates() -> Connection {
        let conn = open_memory().unwrap();
        let repo = ExchangeRateRepo::new(&conn);
        repo.upsert(&rate("2026-12-10", "USD", 710_000_000, "frankfurter"))
            .unwrap();
        repo.upsert(&rate("2026-12-12", "USD", 720_000_000, "ecb"))
            .unwrap();
        repo.upsert(&rate("2026-12-12", "USD", 730_000_000, "frankfurter"))
            .unwrap();
        repo.upsert(&rate("2026-12-15", "USD", 740_000_000, "frankfurter"))
            .unwrap();
        // 其它 base/quote 行不得混入查询结果
        repo.upsert(&ExchangeRate {
            base_code: "USD".into(),
            ..rate("2026-12-12", "USD", 999_000_000, "frankfurter")
        })
        .unwrap();
        conn
    }

    #[test]
    fn resolve_prefers_latest_date_and_frankfurter_on_same_day() {
        let conn = seeded_rates();
        let repo = ExchangeRateRepo::new(&conn);
        let same_day = repo
            .resolve_for_date("CNY", "USD", "2026-12-12")
            .unwrap()
            .unwrap();
        assert_eq!(same_day.rate.rate_date, "2026-12-12");
        assert_eq!(same_day.rate.source, "frankfurter");
        assert_eq!(same_day.rate.rate_e8, 730_000_000);
        assert!(!same_day.estimated);

        let between = repo
            .resolve_for_date("CNY", "USD", "2026-12-13")
            .unwrap()
            .unwrap();
        assert_eq!(
            between.rate.rate_date, "2026-12-12",
            "应取不晚于该日的最近一条"
        );
        assert_eq!(between.rate.rate_e8, 730_000_000);
        assert!(!between.estimated);

        let later = repo
            .resolve_for_date("CNY", "USD", "2026-12-25")
            .unwrap()
            .unwrap();
        assert_eq!(later.rate.rate_date, "2026-12-15");
        assert_eq!(later.rate.rate_e8, 740_000_000);
        assert!(!later.estimated);
    }

    #[test]
    fn resolve_uses_history_date_and_falls_back_to_earliest_future_estimated() {
        let conn = seeded_rates();
        let repo = ExchangeRateRepo::new(&conn);

        let historical = repo
            .resolve_for_date("CNY", "USD", "2026-12-11")
            .unwrap()
            .unwrap();
        assert_eq!(historical.rate.rate_date, "2026-12-10");
        assert_eq!(historical.rate.rate_e8, 710_000_000);
        assert!(!historical.estimated);

        let future = repo
            .resolve_for_date("CNY", "USD", "2026-12-09")
            .unwrap()
            .unwrap();
        assert_eq!(
            future.rate.rate_date, "2026-12-10",
            "无更早记录时取最早可得日，而不是最近未来日"
        );
        assert!(future.estimated);

        assert!(repo
            .resolve_for_date("CNY", "JPY", "2026-12-12")
            .unwrap()
            .is_none());
    }

    #[test]
    fn latest_orders_by_date_then_source_priority() {
        let conn = seeded_rates();
        let repo = ExchangeRateRepo::new(&conn);
        repo.upsert(&rate("2026-12-15", "USD", 745_000_000, "ecb"))
            .unwrap();
        let latest = repo.latest("CNY", "USD").unwrap().unwrap();
        assert_eq!(latest.rate_date, "2026-12-15");
        assert_eq!(latest.source, "frankfurter");
        assert_eq!(latest.rate_e8, 740_000_000);
        assert!(repo.latest("CNY", "JPY").unwrap().is_none());
    }

    #[test]
    fn upsert_replaces_same_key_and_rejects_invalid_rows() {
        let conn = seeded_rates();
        let repo = ExchangeRateRepo::new(&conn);
        repo.upsert(&rate("2026-12-10", "USD", 715_000_000, "frankfurter"))
            .unwrap();
        let got = repo
            .lookup_on_or_before("CNY", "USD", "2026-12-10")
            .unwrap()
            .unwrap();
        assert_eq!(got.rate_e8, 715_000_000);
        let count: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM exchange_rates
                 WHERE base_code='CNY' AND quote_code='USD'
                   AND rate_date='2026-12-10' AND source='frankfurter'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(count, 1, "同主键应覆盖而不是追加");

        assert!(
            repo.upsert(&rate("2026-12-11", "USD", 0, "frankfurter"))
                .is_err(),
            "rate_e8 必须为正"
        );
        assert!(
            repo.upsert(&rate("2026-12-11", "USD", 100, "manual"))
                .is_err(),
            "source 只允许 frankfurter/ecb"
        );
    }
}
