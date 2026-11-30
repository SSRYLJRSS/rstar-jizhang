//! 版本迁移：基于 `PRAGMA user_version` 的单版本迁移框架。
//!
//! 每个迁移是一条幂等的 SQL 批处理；`v1` = 初始 schema（见 [`crate::schema::SCHEMA_SQL`]）。
//! 新增表结构变更时在 [`migrations`] 末尾追加，并在本文件内补对应单测。

use rusqlite::Connection;

use crate::schema::SCHEMA_SQL;
use crate::seed;
use crate::StorageError;

/// 当前 schema 版本 = 迁移条数。
pub const SCHEMA_VERSION: i32 = 3;

/// 迁移清单：下标 i 的迁移把库从 `user_version = i` 升到 `i + 1`。
///
/// v2（RP-01 / ADR-0026）：新增 `accounts.opening_balance_cents` 作为期初基线，
/// 并把升级时的余额反推成 `opening = 当前余额 - 明细净额`，保证升级瞬间余额不突变。
fn migrations() -> Vec<String> {
    let backfill = format!(
        "UPDATE accounts SET opening_balance_cents = balance_cents - (
            SELECT COALESCE(SUM(CASE d.detail_type
                WHEN 0 THEN -d.amount_cents
                WHEN 1 THEN d.amount_cents
                WHEN 2 THEN (CASE WHEN d.account_id = accounts.id
                                  THEN -d.amount_cents ELSE d.amount_cents END)
                WHEN 3 THEN (CASE c.name
                                  WHEN '{borrow_in}' THEN d.amount_cents
                                  WHEN '{collect}'  THEN d.amount_cents
                                  WHEN '{lend_out}' THEN -d.amount_cents
                                  WHEN '{repay}'    THEN -d.amount_cents
                                  ELSE 0 END)
                WHEN 4 THEN d.amount_cents
                ELSE 0 END), 0)
            FROM details d
            LEFT JOIN categories c ON c.id = d.category_id
            WHERE d.deleted = 0 AND d.not_include = 0
              AND (d.account_id = accounts.id OR d.target_account_id = accounts.id)
        );",
        borrow_in = seed::BORROW_IN,
        collect = seed::COLLECT,
        lend_out = seed::LEND_OUT,
        repay = seed::REPAY,
    );
    vec![
        SCHEMA_SQL.to_string(),
        format!(
            "ALTER TABLE accounts ADD COLUMN opening_balance_cents INTEGER NOT NULL DEFAULT 0;\n{backfill}"
        ),
        // v3（RP-31）：记一笔选项真实落库。`paid` 可空：NULL = 历史/内部写入视为已付；
        // `due_date_ms` 可空 = 无还款日。
        "ALTER TABLE details ADD COLUMN paid INTEGER;\n\
         ALTER TABLE details ADD COLUMN due_date_ms INTEGER;"
            .to_string(),
    ]
}

/// 读取库当前版本（`PRAGMA user_version`）。
pub fn current_version(conn: &Connection) -> Result<i32, StorageError> {
    let v: i32 = conn.query_row("PRAGMA user_version", [], |row| row.get(0))?;
    Ok(v)
}

/// 把库迁移到最新版本。重复调用是幂等的。
pub fn migrate(conn: &Connection) -> Result<(), StorageError> {
    let migrations = migrations();
    let from = current_version(conn)?;
    if from < 0 || from as usize > migrations.len() {
        return Err(StorageError::Invalid(format!(
            "user_version {from} 超出已知迁移范围（0..={})",
            migrations.len()
        )));
    }
    for (i, sql) in migrations.iter().enumerate().skip(from as usize) {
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
    fn fresh_db_migrates_to_latest_and_is_idempotent() {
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

    /// RP-01：v1 库升级到 v2 时反推期初，升级前后余额不突变，且后续重算以期初为准。
    #[test]
    fn v1_to_v2_backfills_opening_balance_without_jump() {
        let conn = Connection::open_in_memory().unwrap();
        conn.execute_batch(SCHEMA_SQL).unwrap();
        conn.pragma_update(None, "user_version", 1).unwrap();
        conn.execute(
            "INSERT INTO currencies(id, code, name) VALUES (0, 'CNY', '人民币')",
            [],
        )
        .unwrap();
        conn.execute("INSERT INTO books(id, name) VALUES (1, 'b')", [])
            .unwrap();
        // v1 语义：账户余额已被上一次重算覆盖为「明细净额」（初始 50000 被吞）
        conn.execute(
            "INSERT INTO accounts(id, book_id, name, balance_cents) VALUES (1, 1, 'cash', 45000)",
            [],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO details(book_id, detail_type, time_ms, amount_cents, account_id)
             VALUES (1, 0, 1000, 5000, 1)",
            [],
        )
        .unwrap();

        migrate(&conn).unwrap();
        assert_eq!(current_version(&conn).unwrap(), SCHEMA_VERSION);
        assert_eq!(SCHEMA_VERSION, 3);

        let (opening, balance): (i64, i64) = conn
            .query_row(
                "SELECT opening_balance_cents, balance_cents FROM accounts WHERE id = 1",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        assert_eq!(opening, 50_000, "期初反推 = 余额 - 明细净额");
        assert_eq!(balance, 45_000, "升级瞬间余额不突变");

        // 后续新增支出从期初继续累加
        conn.execute(
            "INSERT INTO details(book_id, detail_type, time_ms, amount_cents, account_id)
             VALUES (1, 0, 2000, 1000, 1)",
            [],
        )
        .unwrap();
        let after = crate::repo::AccountRepo::new(&conn)
            .recalc_balance(1)
            .unwrap();
        assert_eq!(after, 44_000);
        // 幂等：再次重算不叠加
        assert_eq!(
            crate::repo::AccountRepo::new(&conn)
                .recalc_balance(1)
                .unwrap(),
            44_000
        );
    }

    /// RP-31：v2 → v3 新增 paid / due_date_ms；历史行保持 NULL（按已付/无还款日解释）。
    #[test]
    fn v2_to_v3_adds_detail_option_columns() {
        let conn = Connection::open_in_memory().unwrap();
        conn.execute_batch(SCHEMA_SQL).unwrap();
        conn.pragma_update(None, "user_version", 1).unwrap();
        // 手工跑到 v2（与旧库结构一致）
        conn.execute_batch(
            "ALTER TABLE accounts ADD COLUMN opening_balance_cents INTEGER NOT NULL DEFAULT 0;",
        )
        .unwrap();
        conn.pragma_update(None, "user_version", 2).unwrap();
        conn.execute(
            "INSERT INTO currencies(id, code, name) VALUES (0, 'CNY', '人民币')",
            [],
        )
        .unwrap();
        conn.execute("INSERT INTO books(id, name) VALUES (1, 'b')", [])
            .unwrap();
        conn.execute(
            "INSERT INTO details(book_id, detail_type, time_ms, amount_cents)
             VALUES (1, 0, 1000, 500)",
            [],
        )
        .unwrap();

        migrate(&conn).unwrap();
        assert_eq!(current_version(&conn).unwrap(), SCHEMA_VERSION);
        let (paid, due): (Option<bool>, Option<i64>) = conn
            .query_row(
                "SELECT paid, due_date_ms FROM details WHERE id = 1",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        assert_eq!(paid, None, "历史行 paid = NULL（按已付解释）");
        assert_eq!(due, None);
        // 新列可写
        conn.execute(
            "UPDATE details SET paid = 0, due_date_ms = 123 WHERE id = 1",
            [],
        )
        .unwrap();
    }
}
