//! 明细关联分组（v6 `detail_links`）：把多笔明细挂到同一个命名关联下。
//!
//! 只改 `details.link_id`，不改金额、账户与余额口径；删除关联时把成员解绑，
//! 明细本身保留。

use rusqlite::Connection;

use crate::repo::detail::{Detail, DetailRepo};
use crate::repo::{map_no_row, not_found};
use crate::StorageError;

/// 明细关联分组。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct DetailLink {
    /// 主键；插入时忽略
    pub id: i64,
    /// 所属账本
    pub book_id: i64,
    /// 名称
    pub name: String,
    /// 软删标记
    pub deleted: bool,
}

/// 关联分组仓储。
pub struct DetailLinkRepo<'a> {
    conn: &'a Connection,
}

impl<'a> DetailLinkRepo<'a> {
    /// 基于连接构造。
    pub fn new(conn: &'a Connection) -> Self {
        Self { conn }
    }

    fn map(row: &rusqlite::Row) -> rusqlite::Result<DetailLink> {
        Ok(DetailLink {
            id: row.get("id")?,
            book_id: row.get("book_id")?,
            name: row.get("name")?,
            deleted: row.get("deleted")?,
        })
    }

    fn validate_name(name: &str) -> Result<String, StorageError> {
        let name = name.trim();
        if name.is_empty() {
            return Err(StorageError::Invalid("关联名称不能为空".into()));
        }
        if name.chars().count() > 64 {
            return Err(StorageError::Invalid("关联名称不能超过 64 字".into()));
        }
        Ok(name.to_string())
    }

    /// 新建关联，返回 id。
    pub fn insert(&self, book_id: i64, name: &str) -> Result<i64, StorageError> {
        let name = Self::validate_name(name)?;
        self.conn.execute(
            "INSERT INTO detail_links(book_id, name, deleted) VALUES (?1, ?2, 0)",
            rusqlite::params![book_id, name],
        )?;
        Ok(self.conn.last_insert_rowid())
    }

    /// 改名。
    pub fn rename(&self, id: i64, name: &str) -> Result<(), StorageError> {
        let name = Self::validate_name(name)?;
        let n = self.conn.execute(
            "UPDATE detail_links SET name = ?1 WHERE id = ?2 AND deleted = 0",
            rusqlite::params![name, id],
        )?;
        if n == 0 {
            return Err(not_found(id, "detail_links"));
        }
        Ok(())
    }

    /// 取关联（含已软删，供内部校验）。
    pub fn get(&self, id: i64) -> Result<DetailLink, StorageError> {
        self.conn
            .query_row("SELECT * FROM detail_links WHERE id = ?1", [id], Self::map)
            .map_err(|e| map_no_row(e, id, "detail_links"))
    }

    /// 某账本下未删关联（按 id）。
    pub fn list_by_book(&self, book_id: i64) -> Result<Vec<DetailLink>, StorageError> {
        let mut stmt = self
            .conn
            .prepare("SELECT * FROM detail_links WHERE book_id = ?1 AND deleted = 0 ORDER BY id")?;
        let rows = stmt.query_map([book_id], Self::map)?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }

    /// 软删关联并解绑成员（明细保留）。
    pub fn soft_delete(&self, id: i64) -> Result<(), StorageError> {
        let tx = if self.conn.is_autocommit() {
            Some(self.conn.unchecked_transaction()?)
        } else {
            None
        };
        let conn: &Connection = match &tx {
            Some(t) => t,
            None => self.conn,
        };
        let n = conn.execute(
            "UPDATE detail_links SET deleted = 1 WHERE id = ?1 AND deleted = 0",
            [id],
        )?;
        if n == 0 {
            return Err(not_found(id, "detail_links"));
        }
        conn.execute("UPDATE details SET link_id = NULL WHERE link_id = ?1", [id])?;
        if let Some(tx) = tx {
            tx.commit()?;
        }
        Ok(())
    }

    /// 把若干明细加入关联（单事务；跨账本/不存在/已删明细整体回滚）。
    ///
    /// 已在其他关联的明细会被改挂到当前关联；已在当前关联的重复 id 幂等。
    pub fn add_details(&self, link_id: i64, ids: &[i64]) -> Result<(), StorageError> {
        if ids.is_empty() {
            return Err(StorageError::Invalid("未选择要关联的明细".into()));
        }
        let link = self.get(link_id)?;
        if link.deleted {
            return Err(StorageError::Invalid("关联已删除".into()));
        }
        let tx = if self.conn.is_autocommit() {
            Some(self.conn.unchecked_transaction()?)
        } else {
            None
        };
        let conn: &Connection = match &tx {
            Some(t) => t,
            None => self.conn,
        };
        let repo = DetailRepo::new(conn);
        for id in ids {
            let d = repo.get(*id)?;
            if d.deleted {
                return Err(StorageError::Invalid(format!("明细 {id} 已删除")));
            }
            if d.book_id != link.book_id {
                return Err(StorageError::Invalid(format!("明细 {id} 不属于同一账本")));
            }
            conn.execute(
                "UPDATE details SET link_id = ?1 WHERE id = ?2",
                rusqlite::params![link_id, id],
            )?;
        }
        if let Some(tx) = tx {
            tx.commit()?;
        }
        Ok(())
    }

    /// 从关联移除明细（清空 `link_id`；不改其他字段）。
    pub fn remove_details(&self, ids: &[i64]) -> Result<(), StorageError> {
        if ids.is_empty() {
            return Err(StorageError::Invalid("未选择要移除的明细".into()));
        }
        let tx = if self.conn.is_autocommit() {
            Some(self.conn.unchecked_transaction()?)
        } else {
            None
        };
        let conn: &Connection = match &tx {
            Some(t) => t,
            None => self.conn,
        };
        for id in ids {
            let n = conn.execute("UPDATE details SET link_id = NULL WHERE id = ?1", [id])?;
            if n == 0 {
                return Err(not_found(*id, "details"));
            }
        }
        if let Some(tx) = tx {
            tx.commit()?;
        }
        Ok(())
    }

    /// 关联内未删明细（按时间倒序、id 倒序）。
    pub fn list_details(&self, link_id: i64) -> Result<Vec<Detail>, StorageError> {
        let mut stmt = self.conn.prepare(
            "SELECT * FROM details
             WHERE link_id = ?1 AND deleted = 0
             ORDER BY time_ms DESC, id DESC",
        )?;
        let rows = stmt.query_map([link_id], DetailRepo::map)?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }

    /// 关联内未删明细的（笔数, 收入合计, 支出合计；分）。
    pub fn summary(&self, link_id: i64) -> Result<(i64, i64, i64), StorageError> {
        self.conn
            .query_row(
                "SELECT COUNT(*),
                        COALESCE(SUM(CASE WHEN detail_type = 1 THEN amount_cents END), 0),
                        COALESCE(SUM(CASE WHEN detail_type = 0 THEN amount_cents END), 0)
                 FROM details WHERE link_id = ?1 AND deleted = 0",
                [link_id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .map_err(Into::into)
    }
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]
    use super::*;
    use crate::repo::account::AccountRepo;
    use crate::testutil::seeded_conn;
    use rstar_core::detail_type;

    fn insert_expense(conn: &Connection, amount: i64, time_ms: i64) -> i64 {
        DetailRepo::new(conn)
            .insert(&Detail {
                book_id: crate::seed::DEFAULT_BOOK_ID,
                detail_type: detail_type::EXPENSE,
                time_ms,
                amount_cents: amount,
                account_id: Some(crate::seed::DEFAULT_ACCOUNT_ID),
                last_update_ms: time_ms,
                ..Default::default()
            })
            .unwrap()
    }

    #[test]
    fn link_members_roundtrip_and_summary() {
        let conn = seeded_conn();
        let repo = DetailLinkRepo::new(&conn);
        let a = insert_expense(&conn, 1_000, 1_000);
        let b = insert_expense(&conn, 2_000, 2_000);
        let link = repo.insert(crate::seed::DEFAULT_BOOK_ID, " 出差 ").unwrap();
        assert_eq!(repo.get(link).unwrap().name, "出差");
        repo.add_details(link, &[a, b]).unwrap();
        repo.add_details(link, &[a]).unwrap(); // 幂等
        let details = repo.list_details(link).unwrap();
        assert_eq!(details.len(), 2);
        assert_eq!(repo.summary(link).unwrap(), (2, 0, 3_000));
        // 移除一笔不影响明细本身
        repo.remove_details(&[b]).unwrap();
        assert_eq!(repo.summary(link).unwrap(), (1, 0, 1_000));
        assert!(DetailRepo::new(&conn).get(b).is_ok());
    }

    #[test]
    fn link_delete_unbinds_and_keeps_details() {
        let conn = seeded_conn();
        let repo = DetailLinkRepo::new(&conn);
        let id = insert_expense(&conn, 500, 1_000);
        let link = repo.insert(crate::seed::DEFAULT_BOOK_ID, "组").unwrap();
        repo.add_details(link, &[id]).unwrap();
        let accounts = AccountRepo::new(&conn);
        let before = accounts
            .recalc_balance(crate::seed::DEFAULT_ACCOUNT_ID)
            .unwrap();
        repo.soft_delete(link).unwrap();
        assert!(repo
            .list_by_book(crate::seed::DEFAULT_BOOK_ID)
            .unwrap()
            .is_empty());
        assert_eq!(DetailRepo::new(&conn).get(id).unwrap().link_id, None);
        // 余额不受关联影响
        assert_eq!(
            accounts
                .recalc_balance(crate::seed::DEFAULT_ACCOUNT_ID)
                .unwrap(),
            before
        );
    }

    #[test]
    fn cross_book_details_rejected_without_partial_link() {
        let conn = seeded_conn();
        let repo = DetailLinkRepo::new(&conn);
        let mine = insert_expense(&conn, 100, 1_000);
        let other_book = crate::repo::book::BookRepo::new(&conn)
            .insert(&crate::repo::book::Book {
                name: "另一个".into(),
                ..Default::default()
            })
            .unwrap();
        let foreign = DetailRepo::new(&conn)
            .insert(&Detail {
                book_id: other_book,
                detail_type: detail_type::EXPENSE,
                time_ms: 2_000,
                amount_cents: 200,
                last_update_ms: 2_000,
                ..Default::default()
            })
            .unwrap();
        let link = repo.insert(crate::seed::DEFAULT_BOOK_ID, "组").unwrap();
        assert!(repo.add_details(link, &[mine, foreign]).is_err());
        assert_eq!(DetailRepo::new(&conn).get(mine).unwrap().link_id, None);
        assert!(repo.insert(crate::seed::DEFAULT_BOOK_ID, "  ").is_err());
    }
}
