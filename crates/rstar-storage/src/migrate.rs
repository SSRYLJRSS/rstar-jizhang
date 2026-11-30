//! 版本迁移：基于 `PRAGMA user_version` 的单版本迁移框架。
//!
//! 每个迁移是一条幂等的 SQL 批处理；`v1` = 初始 schema（见 [`crate::schema::SCHEMA_SQL`]）。
//! 新增表结构变更时在 [`MIGRATIONS`] 末尾追加，并在本文件内补对应单测。

use rusqlite::Connection;

use crate::schema::SCHEMA_SQL;
use crate::StorageError;

/// 迁移清单：下标 i 的迁移把库从 `user_version = i` 升到 `i + 1`。
pub const MIGRATIONS: &[&str] = &[SCHEMA_SQL];

/// 当前 schema 版本 = 迁移条数。
pub const SCHEMA_VERSION: i32 = MIGRATIONS.len() as i32;

/// 读取库当前版本（`PRAGMA user_version`）。
pub fn current_version(conn: &Connection) -> Result<i32, StorageError> {
    let v: i32 = conn.query_row("PRAGMA user_version", [], |row| row.get(0))?;
    Ok(v)
}

/// 把库迁移到最新版本。重复调用是幂等的。
pub fn migrate(conn: &Connection) -> Result<(), StorageError> {
    let from = current_version(conn)?;
    if from < 0 || from as usize > MIGRATIONS.len() {
        return Err(StorageError::Invalid(format!(
            "user_version {from} 超出已知迁移范围（0..={})",
            MIGRATIONS.len()
        )));
    }
    for (i, sql) in MIGRATIONS.iter().enumerate().skip(from as usize) {
        let tx = conn.unchecked_transaction()?;
        tx.execute_batch(sql)?;
        tx.pragma_update(None, "user_version", (i + 1) as i32)?;
        tx.commit()?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]

    use super::*;
    use crate::schema::SCHEMA_SQL;
    use rusqlite::Connection;

    #[test]
    fn fresh_db_migrates_to_v1_and_is_idempotent() {
        let conn = Connection::open_in_memory().unwrap();
        assert_eq!(current_version(&conn).unwrap(), 0);
        migrate(&conn).unwrap();
        assert_eq!(current_version(&conn).unwrap(), SCHEMA_VERSION);
        // 幂等：再跑一遍版本不变
        migrate(&conn).unwrap();
        assert_eq!(current_version(&conn).unwrap(), SCHEMA_VERSION);
    }

    #[test]
    fn all_core_tables_exist_after_migrate() {
        let conn = Connection::open_in_memory().unwrap();
        migrate(&conn).unwrap();
        let expected = [
            "books",
            "currencies",
            "type_groups",
            "categories",
            "accounts",
            "details",
            "detail_tags",
            "detail_members",
            "tags",
            "tag_groups",
            "shops",
            "shop_groups",
            "members",
            "cycles",
            "templates",
            "budget_groups",
            "budgets",
            "budget_items",
            "auto_maps",
            "configs",
        ];
        for table in expected {
            let n: i64 = conn
                .query_row(
                    "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = ?1",
                    [table],
                    |r| r.get(0),
                )
                .unwrap();
            assert_eq!(n, 1, "缺表 {table}");
        }
    }

    #[test]
    fn foreign_keys_enforced_after_open() {
        let conn = Connection::open_in_memory().unwrap();
        crate::apply_pragmas(&conn, false).unwrap();
        migrate(&conn).unwrap();
        // books 引用 currencies(id)：currency 0 尚不存在时应被外键拒绝
        let err = conn.execute("INSERT INTO books(name) VALUES ('x')", []);
        assert!(err.is_err(), "外键未生效：currency_id=0 不存在也应能插入");
        // 插入人民币后即可成功
        conn.execute(
            "INSERT INTO currencies(id, code, name) VALUES (0, 'CNY', '人民币')",
            [],
        )
        .unwrap();
        conn.execute("INSERT INTO books(name) VALUES ('x')", [])
            .unwrap();
        let _ = SCHEMA_SQL;
    }
}
