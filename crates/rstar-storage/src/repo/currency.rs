//! 币种仓储（原 CurrencyEntity，id=0 固定为人民币）。

use rusqlite::Connection;

use crate::repo::{map_no_row, not_found};
use crate::StorageError;

/// 币种。汇率以 `rate_x1000`（对人民币汇率 ×1000 的整数）存储，杜绝浮点。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Currency {
    /// 主键；0 = 人民币（保留 id，插入时若为 0 则自动分配）
    pub id: i64,
    /// ISO 代码（如 CNY）
    pub code: String,
    /// 显示名
    pub name: String,
    /// 对人民币汇率 ×1000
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
        })
    }

    /// 插入，返回新 id（`id` 字段被忽略）。
    pub fn insert(&self, c: &Currency) -> Result<i64, StorageError> {
        self.conn.execute(
            "INSERT INTO currencies(code, name, rate_x1000, use, auto, custom, sort, deleted)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
            rusqlite::params![
                c.code,
                c.name,
                c.rate_x1000,
                c.enabled,
                c.auto,
                c.custom,
                c.sort,
                c.deleted
            ],
        )?;
        Ok(self.conn.last_insert_rowid())
    }

    /// 按主键全量更新。
    pub fn update(&self, c: &Currency) -> Result<(), StorageError> {
        let n = self.conn.execute(
            "UPDATE currencies SET code = ?1, name = ?2, rate_x1000 = ?3, use = ?4,
             auto = ?5, custom = ?6, sort = ?7, deleted = ?8 WHERE id = ?9",
            rusqlite::params![
                c.code,
                c.name,
                c.rate_x1000,
                c.enabled,
                c.auto,
                c.custom,
                c.sort,
                c.deleted,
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
