//! 账本仓储（原 AccountBookEntity）。

use std::path::Path;

use rusqlite::Connection;

use crate::repo::{map_no_row, not_found};
use crate::StorageError;

/// 账本。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Book {
    /// 主键；插入时忽略（自动分配）
    pub id: i64,
    /// 账本名
    pub name: String,
    /// 图标
    pub icon: Option<String>,
    /// 主币种（0 = 人民币）
    pub currency_id: i64,
    /// 账单月起算日 1..31（1 = 自然月）
    pub month_start: i32,
    /// 主题编号
    pub theme: i32,
    /// 排序
    pub sort: i64,
    /// 是否停用
    pub disabled: bool,
    /// 是否隐藏
    pub hidden: bool,
    /// 软删标记
    pub deleted: bool,
}

/// 账本仓储。
pub struct BookRepo<'a> {
    conn: &'a Connection,
}

impl<'a> BookRepo<'a> {
    /// 基于连接构造。
    pub fn new(conn: &'a Connection) -> Self {
        Self { conn }
    }

    fn map(row: &rusqlite::Row) -> rusqlite::Result<Book> {
        Ok(Book {
            id: row.get("id")?,
            name: row.get("name")?,
            icon: row.get("icon")?,
            currency_id: row.get("currency_id")?,
            month_start: row.get("month_start")?,
            theme: row.get("theme")?,
            sort: row.get("sort")?,
            disabled: row.get("disabled")?,
            hidden: row.get("hidden")?,
            deleted: row.get("deleted")?,
        })
    }

    /// 插入，返回新 id。
    pub fn insert(&self, b: &Book) -> Result<i64, StorageError> {
        self.conn.execute(
            "INSERT INTO books(name, icon, currency_id, month_start, theme, sort, disabled, hidden, deleted)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)",
            rusqlite::params![
                b.name,
                b.icon,
                b.currency_id,
                b.month_start,
                b.theme,
                b.sort,
                b.disabled,
                b.hidden,
                b.deleted
            ],
        )?;
        Ok(self.conn.last_insert_rowid())
    }

    /// 按主键全量更新（含软删标记）。
    pub fn update(&self, b: &Book) -> Result<(), StorageError> {
        let n = self.conn.execute(
            "UPDATE books SET name = ?1, icon = ?2, currency_id = ?3, month_start = ?4,
             theme = ?5, sort = ?6, disabled = ?7, hidden = ?8, deleted = ?9 WHERE id = ?10",
            rusqlite::params![
                b.name,
                b.icon,
                b.currency_id,
                b.month_start,
                b.theme,
                b.sort,
                b.disabled,
                b.hidden,
                b.deleted,
                b.id
            ],
        )?;
        if n == 0 {
            return Err(not_found(b.id, "books"));
        }
        Ok(())
    }

    /// 软删。
    pub fn soft_delete(&self, id: i64) -> Result<(), StorageError> {
        let n = self
            .conn
            .execute("UPDATE books SET deleted = 1 WHERE id = ?1", [id])?;
        if n == 0 {
            return Err(not_found(id, "books"));
        }
        Ok(())
    }

    /// 全部软删账本（回收站；按 sort、id）。
    pub fn list_deleted(&self) -> Result<Vec<Book>, StorageError> {
        let mut stmt = self
            .conn
            .prepare("SELECT * FROM books WHERE deleted = 1 ORDER BY sort, id")?;
        let rows = stmt.query_map([], Self::map)?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }

    /// 恢复软删账本（deleted 置 0；WP-10a 回收站）。
    pub fn restore(&self, id: i64) -> Result<(), StorageError> {
        let n = self
            .conn
            .execute("UPDATE books SET deleted = 0 WHERE id = ?1", [id])?;
        if n == 0 {
            return Err(not_found(id, "books"));
        }
        Ok(())
    }

    /// 彻底删除账本（WP-10a 仅回收站内允许）：级联物理删除其下全部子数据
    /// （明细/关联/导入批次/年费/标签/成员/商家/预算/周期/模板/分类/账户），
    /// 最后物理 DELETE 账本行。整体在一个事务内（中途失败全量回滚）。
    ///
    /// 事务提交后清理 `photo_root` 当前照片代下 `book_<id>/` 里已无引用的文件；
    /// 仍被其它账本或回收站（软删明细/成员头像）引用的文件保留。文件清理失败
    /// 会向上返回，但账本删除已提交、不回滚。
    pub fn purge(&self, id: i64, photo_root: &Path) -> Result<(), StorageError> {
        let tx = if self.conn.is_autocommit() {
            Some(self.conn.unchecked_transaction()?)
        } else {
            None
        };
        let c: &Connection = match &tx {
            Some(t) => t,
            None => self.conn,
        };
        purge_in_tx(c, id)?;
        if let Some(t) = tx {
            t.commit()?;
        }
        crate::photo_sync::remove_unreferenced_book_photos(self.conn, photo_root, id)?;
        Ok(())
    }

    /// 按主键取（不存在 → NotFound）。
    pub fn get(&self, id: i64) -> Result<Book, StorageError> {
        self.conn
            .query_row("SELECT * FROM books WHERE id = ?1", [id], Self::map)
            .map_err(|e| map_no_row(e, id, "books"))
    }

    /// 全部未删账本（按 sort、id）。
    pub fn list_all(&self) -> Result<Vec<Book>, StorageError> {
        let mut stmt = self
            .conn
            .prepare("SELECT * FROM books WHERE deleted = 0 ORDER BY sort, id")?;
        let rows = stmt.query_map([], Self::map)?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }
}

/// 在调用方事务内物理删除账本及其全部子数据。
///
/// 不自行开事务：小星导入撤销要把「删账本 + 删照片 + 清配置」放在同一事务语义里，
/// 由调用方控制提交/回滚。
///
/// id 为库内 i64 主键，格式化进 SQL 无注入风险（execute_batch 不支持绑定参数）。
/// 删除顺序必须满足 FK：budget_items → budgets → budget_groups；
/// categories → type_groups。
/// 另有 v6/v7 新增子表：details.link_id → detail_links、details.import_batch_id
/// （无 FK）、credit_fees.account_id → accounts，漏删会因 FK 失败使整库删除回滚。
pub(crate) fn purge_in_tx(conn: &Connection, id: i64) -> Result<(), StorageError> {
    let batch = format!(
        "DELETE FROM detail_members WHERE detail_id IN (SELECT id FROM details WHERE book_id = {id});
         DELETE FROM details WHERE book_id = {id};
         DELETE FROM detail_links WHERE book_id = {id};
         DELETE FROM import_batches WHERE book_id = {id};
         DELETE FROM budget_items WHERE book_id = {id};
         DELETE FROM budgets WHERE book_id = {id};
         DELETE FROM budget_groups WHERE book_id = {id};
         DELETE FROM members WHERE book_id = {id};
         DELETE FROM cycles WHERE book_id = {id};
         DELETE FROM templates WHERE book_id = {id};
         DELETE FROM categories WHERE book_id = {id};
         DELETE FROM type_groups WHERE book_id = {id};
         DELETE FROM credit_fees WHERE account_id IN (SELECT id FROM accounts WHERE book_id = {id});
         DELETE FROM accounts WHERE book_id = {id};"
    );
    conn.execute_batch(&batch)?;
    let n = conn.execute("DELETE FROM books WHERE id = ?1", [id])?;
    if n == 0 {
        return Err(not_found(id, "books"));
    }
    // 清理按 book_id 索引的关联 configs 键，防止删账本后留下孤儿配置。
    let book_str = id.to_string();
    conn.execute(
        "DELETE FROM configs WHERE key = ?1 OR key = ?2 OR key LIKE ?3",
        rusqlite::params![
            format!("book_icon_{book_str}"),
            format!("create_default_account_{book_str}"),
            format!("import_fp:{book_str}:%"),
        ],
    )?;
    conn.execute(
        "DELETE FROM configs WHERE (key = 'current_book_id' OR key = 'auto_book_id') AND value = ?1",
        [book_str],
    )?;
    Ok(())
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]
    use super::*;
    use crate::repo::account::AccountRepo;
    use crate::repo::detail::{Detail, DetailRepo};
    use crate::seed::DEFAULT_BOOK_ID;
    use crate::testutil::seeded_conn;

    /// 新建测试账本，返回 id。
    fn insert_book(conn: &rusqlite::Connection) -> i64 {
        BookRepo::new(conn)
            .insert(&Book {
                name: "旅行账本".into(),
                currency_id: 0,
                month_start: 1,
                sort: 99,
                ..Default::default()
            })
            .unwrap()
    }

    #[test]
    fn deleted_roundtrip_and_restore() {
        let conn = seeded_conn();
        let id = insert_book(&conn);
        let repo = BookRepo::new(&conn);
        repo.soft_delete(id).unwrap();
        assert!(!repo.list_all().unwrap().iter().any(|b| b.id == id));
        let deleted = repo.list_deleted().unwrap();
        assert_eq!(deleted.len(), 1);
        assert!(deleted[0].deleted);
        repo.restore(id).unwrap();
        assert!(repo.list_all().unwrap().iter().any(|b| b.id == id));
        assert!(repo.list_deleted().unwrap().is_empty());
    }

    #[test]
    fn purge_cascades_all_book_data() {
        let conn = seeded_conn();
        // seeded_conn 只建内存库、未走 apply_pragmas，外键默认 OFF；显式打开，
        // 否则漏删子表不会报错，本用例就失去回归意义。
        conn.execute_batch("PRAGMA foreign_keys = ON;").unwrap();
        let id = insert_book(&conn);
        // 账本下放：账户 + 明细 + 一级/二级分类 + 标签/成员
        let a_repo = AccountRepo::new(&conn);
        let aid = a_repo
            .insert(&crate::repo::Account {
                book_id: id,
                name: "旅费".into(),
                currency_id: 0,
                ..Default::default()
            })
            .unwrap();
        let detail_id = DetailRepo::new(&conn)
            .insert(&Detail {
                book_id: id,
                detail_type: 0,
                time_ms: 1_000,
                amount_cents: 100,
                currency_id: 0,
                currency_rate_x1000: 1000,
                account_id: Some(aid),
                last_update_ms: 1_000,
                ..Default::default()
            })
            .unwrap();
        let c_repo = crate::repo::CategoryRepo::new(&conn);
        let gid = c_repo
            .insert_group(&crate::repo::CategoryGroup {
                book_id: id,
                detail_type: 0,
                name: "旅行组".into(),
                ..Default::default()
            })
            .unwrap();
        // v6/v7 子表：detail_links.book_id / import_batches.book_id /
        // credit_fees.account_id 都是硬外键，details.link_id 还指向 detail_links。
        // 漏删任一表，purge 会因 FK 失败而整事务回滚。
        conn.execute(
            "INSERT INTO detail_links(id, book_id, name, deleted) VALUES (1, ?1, '报销', 0)",
            [id],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO import_batches(id, book_id, source, file_name, created_ms, total, imported, skipped, status, deleted)
             VALUES (1, ?1, 'alipay', 'a.csv', 1, 1, 1, 0, 1, 0)",
            [id],
        )
        .unwrap();
        conn.execute(
            "UPDATE details SET link_id = 1, import_batch_id = 1 WHERE id = ?1",
            [detail_id],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO credit_fees(account_id, type, value_count, value_cents, start_ms, deleted)
             VALUES (?1, 0, 1, 100, 1, 0)",
            [aid],
        )
        .unwrap();
        // 照片根不存在：本用例只验库内级联删除，文件清理在 photo_sync 单测覆盖。
        BookRepo::new(&conn).purge(id, Path::new("")).unwrap();
        // 账本与子数据全部物理删除（FK 不悬空 = 删除成功）
        assert!(matches!(
            BookRepo::new(&conn).get(id),
            Err(StorageError::NotFound(_, "books"))
        ));
        assert!(matches!(
            a_repo.get(aid),
            Err(StorageError::NotFound(_, "accounts"))
        ));
        assert!(matches!(
            c_repo.get_group(gid),
            Err(StorageError::NotFound(_, "type_groups"))
        ));
        assert!(DetailRepo::new(&conn).list_deleted(id).unwrap().is_empty());
        // 三张 v6/v7 子表也必须清空。
        let count =
            |sql: &str, key: i64| -> i64 { conn.query_row(sql, [key], |r| r.get(0)).unwrap() };
        assert_eq!(
            count("SELECT COUNT(*) FROM detail_links WHERE book_id = ?1", id),
            0
        );
        assert_eq!(
            count("SELECT COUNT(*) FROM import_batches WHERE book_id = ?1", id),
            0
        );
        assert_eq!(
            count(
                "SELECT COUNT(*) FROM credit_fees WHERE account_id = ?1",
                aid
            ),
            0
        );
        // 全库不得残留悬挂外键。
        let mut fk = conn.prepare("PRAGMA foreign_key_check").unwrap();
        assert_eq!(
            fk.query_map([], |_| Ok(())).unwrap().count(),
            0,
            "purge 后不得残留悬挂外键"
        );
        // 默认账本不受影响
        assert!(BookRepo::new(&conn).get(DEFAULT_BOOK_ID).is_ok());
    }

    #[test]
    fn purge_in_tx_cleans_configs_and_nests() {
        let conn = seeded_conn();
        let id = BookRepo::new(&conn)
            .insert(&Book {
                name: "待清账本".into(),
                ..Default::default()
            })
            .unwrap();
        let s = id.to_string();
        for (k, v) in [
            (format!("book_icon_{s}"), "star".to_string()),
            (format!("create_default_account_{s}"), "1".to_string()),
            (format!("import_fp:{s}:abc"), "1".to_string()),
            ("current_book_id".to_string(), s.clone()),
            ("auto_book_id".to_string(), s.clone()),
            ("unrelated_key".to_string(), s),
        ] {
            conn.execute(
                "INSERT OR REPLACE INTO configs(key, value) VALUES (?1, ?2)",
                rusqlite::params![k, v],
            )
            .unwrap();
        }
        let dir = std::env::temp_dir().join(format!("rstar-book-purge-cfg-{}", std::process::id()));
        let tx = conn.unchecked_transaction().unwrap();
        BookRepo::new(&tx).purge(id, &dir).unwrap();
        tx.commit().unwrap();
        let left: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM configs WHERE key <> 'unrelated_key' AND (key LIKE ?1 OR key LIKE ?2 OR value = ?3)",
                rusqlite::params![
                    format!("%_{id}"),
                    format!("import_fp:{id}:%"),
                    id.to_string(),
                ],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(left, 0, "删账本后关联 configs 键必须全部清理");
        let keep: String = conn
            .query_row(
                "SELECT value FROM configs WHERE key = 'unrelated_key'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(keep, id.to_string());
    }
}
