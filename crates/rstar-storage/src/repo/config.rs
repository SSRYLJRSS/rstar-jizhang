//! 全局配置仓储（key-value，替代原 ConfigEntity + SharedPreferences）。

use rusqlite::Connection;

use crate::StorageError;

/// 配置仓储。
pub struct ConfigRepo<'a> {
    conn: &'a Connection,
}

impl<'a> ConfigRepo<'a> {
    /// 基于连接构造。
    pub fn new(conn: &'a Connection) -> Self {
        Self { conn }
    }

    /// 读取字符串配置。
    pub fn get(&self, key: &str) -> Result<Option<String>, StorageError> {
        let found = self
            .conn
            .query_row("SELECT value FROM configs WHERE key = ?1", [key], |r| {
                r.get::<_, String>(0)
            });
        match found {
            Ok(v) => Ok(Some(v)),
            Err(rusqlite::Error::QueryReturnedNoRows) => Ok(None),
            Err(e) => Err(e.into()),
        }
    }

    /// 写入字符串配置（存在则覆盖）。
    pub fn set(&self, key: &str, value: &str) -> Result<(), StorageError> {
        self.conn.execute(
            "INSERT INTO configs(key, value) VALUES (?1, ?2)
             ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            [key, value],
        )?;
        Ok(())
    }

    /// 读取整数配置（解析失败 → Invalid）。
    pub fn get_i64(&self, key: &str) -> Result<Option<i64>, StorageError> {
        match self.get(key)? {
            None => Ok(None),
            Some(s) => s
                .parse::<i64>()
                .map(Some)
                .map_err(|_| StorageError::Invalid(format!("配置 {key} 不是整数: {s}"))),
        }
    }

    /// 写入整数配置。
    pub fn set_i64(&self, key: &str, value: i64) -> Result<(), StorageError> {
        self.set(key, &value.to_string())
    }

    /// 删除配置。
    pub fn delete(&self, key: &str) -> Result<(), StorageError> {
        self.conn
            .execute("DELETE FROM configs WHERE key = ?1", [key])?;
        Ok(())
    }

    /// 按 key 前缀列出配置（按 key 升序；WP-23a 草稿箱以 `auto_draft:` 前缀存放）。
    ///
    /// 前缀由调用方保证为内部常量（ASCII），不做 LIKE 通配符转义。
    pub fn list_prefix(&self, prefix: &str) -> Result<Vec<(String, String)>, StorageError> {
        let mut stmt = self
            .conn
            .prepare("SELECT key, value FROM configs WHERE key LIKE ?1 ORDER BY key")?;
        let pattern = format!("{prefix}%");
        let rows = stmt.query_map([pattern], |r| Ok((r.get(0)?, r.get(1)?)))?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]

    use super::*;
    use crate::testutil::seeded_conn;

    #[test]
    fn config_roundtrip_and_upsert() {
        let conn = seeded_conn();
        let repo = ConfigRepo::new(&conn);
        assert_eq!(repo.get("month_start").unwrap(), None);
        repo.set("month_start", "25").unwrap();
        assert_eq!(repo.get("month_start").unwrap(), Some("25".into()));
        repo.set("month_start", "1").unwrap();
        assert_eq!(repo.get("month_start").unwrap(), Some("1".into()));
        repo.set_i64("week_start", 2).unwrap();
        assert_eq!(repo.get_i64("week_start").unwrap(), Some(2));
        assert_eq!(repo.get_i64("missing").unwrap(), None);
        repo.set("bad", "x").unwrap();
        assert!(repo.get_i64("bad").is_err());
        repo.delete("bad").unwrap();
        assert_eq!(repo.get("bad").unwrap(), None);
    }

    #[test]
    fn list_prefix_returns_only_matching_keys_in_order() {
        let conn = seeded_conn();
        let repo = ConfigRepo::new(&conn);
        repo.set("auto_draft:20", "b").unwrap();
        repo.set("auto_draft:10", "a").unwrap();
        repo.set("auto_mode", "draft").unwrap();
        let rows = repo.list_prefix("auto_draft:").unwrap();
        assert_eq!(rows.len(), 2);
        assert_eq!(rows[0].0, "auto_draft:10");
        assert_eq!(rows[1].1, "b");
        assert!(repo.list_prefix("none:").unwrap().is_empty());
    }
}
