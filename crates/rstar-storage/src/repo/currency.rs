//! 币种仓储（原 CurrencyEntity，id=0 固定为人民币）。

use rusqlite::Connection;

use crate::repo::{map_no_row, not_found};
use crate::StorageError;

/// 币种。`rate_x1000` 为兼容旧读取的 ×1000 镜像；高精度汇率以 `rate_e8`
/// （1 单位该币种 = rate_e8/1e8 CNY）存储，杜绝浮点。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Currency {
    /// 主键；0 = 人民币（保留 id，插入时若为 0 则自动分配）
    pub id: i64,
    /// ISO 代码（如 CNY）
    pub code: String,
    /// 显示名
    pub name: String,
    /// 对人民币汇率 ×1000（兼容镜像）
    pub rate_x1000: i64,
    /// 是否启用（原列名 `use`）
    pub enabled: bool,
    /// 是否自动更新汇率
    pub auto: bool,
    /// 是否用户自定义
    pub custom: bool,
    /// 排序
    pub sort: i64,
    /// 软删标记
    pub deleted: bool,
    /// 显示符号（可为空，显示层退化为代码）
    pub symbol: String,
    /// 小数位（仅 0 或 2）
    pub decimals: i64,
    /// 历史币种无法判定真实小数位时为 true，用于排除新选择/新写入
    pub decimals_unknown: bool,
    /// 1 单位该币种 = rate_e8/1e8 CNY（CNY 固定 1e8）
    pub rate_e8: i64,
    /// 汇率来源（base/manual/frankfurter/ecb/legacy_x1000/legacy_invalid）
    pub rate_source: String,
    /// 汇率日期（YYYY-MM-DD，空表示无日期）
    pub rate_date: String,
    /// 汇率缓存更新时间（UTC 毫秒）
    pub rate_updated_ms: i64,
}

impl Default for Currency {
    fn default() -> Self {
        Self {
            id: 0,
            code: String::new(),
            name: String::new(),
            rate_x1000: 0,
            enabled: false,
            auto: false,
            custom: false,
            sort: 0,
            deleted: false,
            symbol: String::new(),
            decimals: 2,
            decimals_unknown: false,
            rate_e8: 0,
            rate_source: String::new(),
            rate_date: String::new(),
            rate_updated_ms: 0,
        }
    }
}

/// 币种仓储。
pub struct CurrencyRepo<'a> {
    conn: &'a Connection,
}

impl<'a> CurrencyRepo<'a> {
    /// 基于连接构造。
    pub fn new(conn: &'a Connection) -> Self {
        Self { conn }
    }

    fn map(row: &rusqlite::Row) -> rusqlite::Result<Currency> {
        Ok(Currency {
            id: row.get("id")?,
            code: row.get("code")?,
            name: row.get("name")?,
            rate_x1000: row.get("rate_x1000")?,
            enabled: row.get("use")?,
            auto: row.get("auto")?,
            custom: row.get("custom")?,
            sort: row.get("sort")?,
            deleted: row.get("deleted")?,
            symbol: row.get("symbol")?,
            decimals: row.get("decimals")?,
            decimals_unknown: row.get("decimals_unknown")?,
            rate_e8: row.get("rate_e8")?,
            rate_source: row.get("rate_source")?,
            rate_date: row.get("rate_date")?,
            rate_updated_ms: row.get("rate_updated_ms")?,
        })
    }

    /// 插入，返回新 id（`id` 字段被忽略）。
    pub fn insert(&self, c: &Currency) -> Result<i64, StorageError> {
        self.conn.execute(
            "INSERT INTO currencies(
                 code, name, rate_x1000, use, auto, custom, sort, deleted,
                 symbol, decimals, decimals_unknown, rate_e8, rate_source, rate_date, rate_updated_ms)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15)",
            rusqlite::params![
                c.code,
                c.name,
                c.rate_x1000,
                c.enabled,
                c.auto,
                c.custom,
                c.sort,
                c.deleted,
                c.symbol,
                c.decimals,
                c.decimals_unknown,
                c.rate_e8,
                c.rate_source,
                c.rate_date,
                c.rate_updated_ms
            ],
        )?;
        Ok(self.conn.last_insert_rowid())
    }

    /// 按主键全量更新。
    pub fn update(&self, c: &Currency) -> Result<(), StorageError> {
        let n = self.conn.execute(
            "UPDATE currencies SET code = ?1, name = ?2, rate_x1000 = ?3, use = ?4,
             auto = ?5, custom = ?6, sort = ?7, deleted = ?8,
             symbol = ?9, decimals = ?10, decimals_unknown = ?11, rate_e8 = ?12,
             rate_source = ?13, rate_date = ?14, rate_updated_ms = ?15
             WHERE id = ?16",
            rusqlite::params![
                c.code,
                c.name,
                c.rate_x1000,
                c.enabled,
                c.auto,
                c.custom,
                c.sort,
                c.deleted,
                c.symbol,
                c.decimals,
                c.decimals_unknown,
                c.rate_e8,
                c.rate_source,
                c.rate_date,
                c.rate_updated_ms,
                c.id
            ],
        )?;
        if n == 0 {
            return Err(not_found(c.id, "currencies"));
        }
        Ok(())
    }

    /// 软删（人民币 id=0 不可删）。
    pub fn soft_delete(&self, id: i64) -> Result<(), StorageError> {
        if id == crate::seed::RMB_ID {
            return Err(StorageError::Invalid("人民币(id=0)不可删除".into()));
        }
        let n = self
            .conn
            .execute("UPDATE currencies SET deleted = 1 WHERE id = ?1", [id])?;
        if n == 0 {
            return Err(not_found(id, "currencies"));
        }
        Ok(())
    }

    /// 按主键取。
    pub fn get(&self, id: i64) -> Result<Currency, StorageError> {
        self.conn
            .query_row("SELECT * FROM currencies WHERE id = ?1", [id], Self::map)
            .map_err(|e| map_no_row(e, id, "currencies"))
    }

    /// 全部币种（含人民币，按 sort、id）。
    pub fn list_all(&self) -> Result<Vec<Currency>, StorageError> {
        let mut stmt = self
            .conn
            .prepare("SELECT * FROM currencies WHERE deleted = 0 ORDER BY sort, id")?;
        let rows = stmt.query_map([], Self::map)?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]

    use super::*;
    use crate::testutil::seeded_conn;

    #[test]
    fn currency_default_has_two_decimals() {
        let c = Currency::default();
        assert_eq!(
            c.decimals, 2,
            "默认小数位必须是 2，满足 CHECK (decimals IN (0,2))"
        );
        assert!(!c.decimals_unknown);
        assert!(c.symbol.is_empty());
        assert!(c.rate_source.is_empty());
    }

    #[test]
    fn currency_v11_fields_roundtrip_and_check_decimals() {
        let conn = seeded_conn();
        let repo = CurrencyRepo::new(&conn);
        let mut usd = Currency {
            code: "USD".into(),
            name: "美元".into(),
            rate_x1000: 7123,
            enabled: true,
            auto: true,
            symbol: "US$".into(),
            decimals: 2,
            decimals_unknown: false,
            rate_e8: 712_340_000,
            rate_source: "manual".into(),
            rate_date: String::new(),
            rate_updated_ms: 1234,
            ..Default::default()
        };
        let id = repo.insert(&usd).unwrap();
        usd.id = id;
        assert_eq!(repo.get(id).unwrap(), usd);

        let mut jpy = usd.clone();
        jpy.id = 0;
        jpy.code = "JPY".into();
        jpy.name = "日元".into();
        jpy.decimals = 0;
        jpy.rate_source = "ecb".into();
        jpy.rate_date = "2026-12-15".into();
        let jpy_id = repo.insert(&jpy).unwrap();
        let mut got = repo.get(jpy_id).unwrap();
        assert_eq!(got.decimals, 0);
        got.symbol = "¥".into();
        repo.update(&got).unwrap();
        assert_eq!(repo.get(jpy_id).unwrap().symbol, "¥");

        // CHECK (decimals IN (0,2)) 拒绝非法小数位
        let bad = Currency {
            code: "KWD".into(),
            name: "科威特第纳尔".into(),
            decimals: 3,
            ..Default::default()
        };
        assert!(repo.insert(&bad).is_err(), "3 位小数币种不得入库");
    }
}
