//! 成员仓储（原 MemberEntity）+ 借贷对方引用表（`detail_members` 单行）。

use rusqlite::Connection;

use crate::repo::{map_no_row, not_found};
use crate::StorageError;

/// 成员。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Member {
    /// 主键；插入时忽略
    pub id: i64,
    /// 所属账本
    pub book_id: i64,
    /// 名称
    pub name: String,
    /// 是否默认成员（自己）
    pub is_default: bool,
    /// 头像相对路径（v7）
    pub avatar_path: Option<String>,
    /// 软删标记
    pub deleted: bool,
}

/// 明细的借贷对方引用（旧已软删成员仍可显示）。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct DetailCounterparty {
    /// 成员 id
    pub member_id: i64,
    /// 成员名
    pub member_name: String,
    /// 成员是否已软删
    pub deleted: bool,
}

/// 成员仓储。
pub struct MemberRepo<'a> {
    conn: &'a Connection,
}

impl<'a> MemberRepo<'a> {
    /// 基于连接构造。
    pub fn new(conn: &'a Connection) -> Self {
        Self { conn }
    }

    fn map(row: &rusqlite::Row) -> rusqlite::Result<Member> {
        Ok(Member {
            id: row.get("id")?,
            book_id: row.get("book_id")?,
            name: row.get("name")?,
            is_default: row.get("is_default")?,
            avatar_path: row.get("avatar_path")?,
            deleted: row.get("deleted")?,
        })
    }

    /// 插入成员，返回新 id。
    ///
    /// 不变量：同一账本内「默认成员」唯一——`is_default=true` 时先清掉同账本
    /// 其余成员的默认标记（原 App 的「自己」只允许一个）。
    pub fn insert(&self, m: &Member) -> Result<i64, StorageError> {
        let tx = if self.conn.is_autocommit() {
            Some(self.conn.unchecked_transaction()?)
        } else {
            None
        };
        let c: &Connection = match &tx {
            Some(t) => t,
            None => self.conn,
        };
        if m.is_default {
            c.execute(
                "UPDATE members SET is_default = 0 WHERE book_id = ?1 AND deleted = 0",
                [m.book_id],
            )?;
        }
        c.execute(
            "INSERT INTO members(book_id, name, is_default, avatar_path, deleted)
             VALUES (?1, ?2, ?3, ?4, ?5)",
            rusqlite::params![m.book_id, m.name, m.is_default, m.avatar_path, m.deleted],
        )?;
        let id = c.last_insert_rowid();
        if let Some(t) = tx {
            t.commit()?;
        }
        Ok(id)
    }

    /// 更新成员。
    ///
    /// 不变量同 [`Self::insert`]：置为默认时清掉同账本其余成员的默认标记。
    pub fn update(&self, m: &Member) -> Result<(), StorageError> {
        let tx = if self.conn.is_autocommit() {
            Some(self.conn.unchecked_transaction()?)
        } else {
            None
        };
        let c: &Connection = match &tx {
            Some(t) => t,
            None => self.conn,
        };
        if m.is_default {
            c.execute(
                "UPDATE members SET is_default = 0
                 WHERE book_id = ?1 AND deleted = 0 AND id <> ?2",
                [m.book_id, m.id],
            )?;
        }
        let n = c.execute(
            "UPDATE members SET book_id = ?1, name = ?2, is_default = ?3,
             avatar_path = ?4, deleted = ?5 WHERE id = ?6",
            rusqlite::params![
                m.book_id,
                m.name,
                m.is_default,
                m.avatar_path,
                m.deleted,
                m.id
            ],
        )?;
        if n == 0 {
            return Err(not_found(m.id, "members"));
        }
        if let Some(t) = tx {
            t.commit()?;
        }
        Ok(())
    }

    /// 软删成员。
    pub fn soft_delete(&self, id: i64) -> Result<(), StorageError> {
        let n = self
            .conn
            .execute("UPDATE members SET deleted = 1 WHERE id = ?1", [id])?;
        if n == 0 {
            return Err(not_found(id, "members"));
        }
        Ok(())
    }

    /// 取成员。
    pub fn get(&self, id: i64) -> Result<Member, StorageError> {
        self.conn
            .query_row("SELECT * FROM members WHERE id = ?1", [id], Self::map)
            .map_err(|e| map_no_row(e, id, "members"))
    }

    /// 某账本下未删成员（按 id）。
    pub fn list_by_book(&self, book_id: i64) -> Result<Vec<Member>, StorageError> {
        let mut stmt = self
            .conn
            .prepare("SELECT * FROM members WHERE book_id = ?1 AND deleted = 0 ORDER BY id")?;
        let rows = stmt.query_map([book_id], Self::map)?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }

    /// 取成员（不存在返回 `None`）。
    pub fn find(&self, id: i64) -> Result<Option<Member>, StorageError> {
        use rusqlite::OptionalExtension;
        Ok(self
            .conn
            .query_row("SELECT * FROM members WHERE id = ?1", [id], Self::map)
            .optional()?)
    }

    /// 账本内是否存在 live（`deleted=0`）成员。
    pub fn live_members_exist(&self, book_id: i64) -> Result<bool, StorageError> {
        let n: i64 = self.conn.query_row(
            "SELECT COUNT(*) FROM members WHERE book_id = ?1 AND deleted = 0",
            [book_id],
            |r| r.get(0),
        )?;
        Ok(n > 0)
    }

    /// 取明细的借贷对方引用（无引用返回 `None`）。
    pub fn get_detail_counterparty(
        &self,
        detail_id: i64,
    ) -> Result<Option<DetailCounterparty>, StorageError> {
        use rusqlite::OptionalExtension;
        Ok(self
            .conn
            .query_row(
                "SELECT m.id, m.name, m.deleted FROM detail_members dm
                 JOIN members m ON m.id = dm.member_id
                 WHERE dm.detail_id = ?1",
                [detail_id],
                |r| {
                    Ok(DetailCounterparty {
                        member_id: r.get(0)?,
                        member_name: r.get(1)?,
                        deleted: r.get::<_, i64>(2)? != 0,
                    })
                },
            )
            .optional()?)
    }

    /// 取明细的借贷对方成员 id（无引用返回 `None`）。
    pub fn detail_counterparty_id(&self, detail_id: i64) -> Result<Option<i64>, StorageError> {
        use rusqlite::OptionalExtension;
        Ok(self
            .conn
            .query_row(
                "SELECT member_id FROM detail_members WHERE detail_id = ?1",
                [detail_id],
                |r| r.get(0),
            )
            .optional()?)
    }

    /// 覆盖写入明细的借贷对方引用（`None` = 清除）。
    ///
    /// 不自行开事务；调用方负责原子性与校验。
    pub fn set_detail_counterparty(
        &self,
        detail_id: i64,
        member_id: Option<i64>,
    ) -> Result<(), StorageError> {
        self.conn.execute(
            "DELETE FROM detail_members WHERE detail_id = ?1",
            [detail_id],
        )?;
        if let Some(member_id) = member_id {
            self.conn.execute(
                "INSERT INTO detail_members(detail_id, member_id) VALUES (?1, ?2)",
                rusqlite::params![detail_id, member_id],
            )?;
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]
    use super::*;
    use crate::testutil::seeded_conn;

    #[test]
    fn insert_and_update_nest_inside_outer_transaction() {
        let conn = seeded_conn();
        let tx = conn.unchecked_transaction().unwrap();
        let repo = MemberRepo::new(&tx);
        let mid = repo
            .insert(&Member {
                book_id: crate::seed::DEFAULT_BOOK_ID,
                name: "嵌套成员".into(),
                is_default: true,
                deleted: false,
                ..Default::default()
            })
            .unwrap();
        let mut m = repo.get(mid).unwrap();
        m.name = "已改名".into();
        repo.update(&m).unwrap();
        tx.commit().unwrap();
        assert_eq!(MemberRepo::new(&conn).get(mid).unwrap().name, "已改名");
    }
}
