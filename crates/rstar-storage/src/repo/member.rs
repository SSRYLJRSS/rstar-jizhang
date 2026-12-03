//! 成员仓储（原 MemberEntity）+ 明细成员分摊关系表。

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

/// 明细上的成员分摊行。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct DetailMemberShare {
    /// 明细 id
    pub detail_id: i64,
    /// 成员 id
    pub member_id: i64,
    /// 分摊金额（分）
    pub amount_cents: i64,
    /// 是否自定义分摊额
    pub is_custom: bool,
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

    fn map_share(row: &rusqlite::Row) -> rusqlite::Result<DetailMemberShare> {
        Ok(DetailMemberShare {
            detail_id: row.get("detail_id")?,
            member_id: row.get("member_id")?,
            amount_cents: row.get("amount_cents")?,
            is_custom: row.get("is_custom")?,
        })
    }

    /// 插入成员，返回新 id。
    ///
    /// 不变量：同一账本内「默认成员」唯一——`is_default=true` 时先清掉同账本
    /// 其余成员的默认标记（原 App 的「自己」只允许一个）。
    pub fn insert(&self, m: &Member) -> Result<i64, StorageError> {
        let tx = self.conn.unchecked_transaction()?;
        if m.is_default {
            tx.execute(
                "UPDATE members SET is_default = 0 WHERE book_id = ?1 AND deleted = 0",
                [m.book_id],
            )?;
        }
        tx.execute(
            "INSERT INTO members(book_id, name, is_default, avatar_path, deleted)
             VALUES (?1, ?2, ?3, ?4, ?5)",
            rusqlite::params![m.book_id, m.name, m.is_default, m.avatar_path, m.deleted],
        )?;
        let id = tx.last_insert_rowid();
        tx.commit()?;
        Ok(id)
    }

    /// 更新成员。
    ///
    /// 不变量同 [`Self::insert`]：置为默认时清掉同账本其余成员的默认标记。
    pub fn update(&self, m: &Member) -> Result<(), StorageError> {
        let tx = self.conn.unchecked_transaction()?;
        if m.is_default {
            tx.execute(
                "UPDATE members SET is_default = 0
                 WHERE book_id = ?1 AND deleted = 0 AND id <> ?2",
                [m.book_id, m.id],
            )?;
        }
        let n = tx.execute(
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
        tx.commit()?;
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

    /// 记录明细的成员分摊（覆盖式：先清后插）。
    ///
    /// 不变量：非空分摊的合计必须等于明细金额（分）——编辑页只提交比例或金额，
    /// 由本方法落库前校验，避免分摊合计与账单金额脱钩。
    pub fn set_detail_shares(
        &self,
        detail_id: i64,
        shares: &[DetailMemberShare],
    ) -> Result<(), StorageError> {
        if !shares.is_empty() {
            let amount: i64 = self
                .conn
                .query_row(
                    "SELECT amount_cents FROM details WHERE id = ?1 AND deleted = 0",
                    [detail_id],
                    |r| r.get(0),
                )
                .map_err(|e| map_no_row(e, detail_id, "details"))?;
            let mut sum: i64 = 0;
            for s in shares {
                if s.amount_cents < 0 {
                    return Err(StorageError::Invalid(format!(
                        "分摊金额为负: {}",
                        s.amount_cents
                    )));
                }
                sum = sum
                    .checked_add(s.amount_cents)
                    .ok_or_else(|| StorageError::Invalid("分摊金额合计溢出".into()))?;
            }
            if sum != amount {
                return Err(StorageError::Invalid(format!(
                    "成员分摊合计 {sum} 与明细金额 {amount} 不一致"
                )));
            }
        }
        // 已在外层事务里调用时不能再次 BEGIN（save_detail_full 的统一事务），
        // 由外层事务负责原子性；独立调用时才自己开事务。
        let tx = if self.conn.is_autocommit() {
            Some(self.conn.unchecked_transaction()?)
        } else {
            None
        };
        let conn: &Connection = match &tx {
            Some(t) => t,
            None => self.conn,
        };
        conn.execute(
            "DELETE FROM detail_members WHERE detail_id = ?1",
            [detail_id],
        )?;
        for s in shares {
            conn.execute(
                "INSERT INTO detail_members(detail_id, member_id, amount_cents, is_custom)
                 VALUES (?1, ?2, ?3, ?4)",
                rusqlite::params![detail_id, s.member_id, s.amount_cents, s.is_custom],
            )?;
        }
        if let Some(tx) = tx {
            tx.commit()?;
        }
        Ok(())
    }

    /// 取明细的成员分摊行。
    pub fn list_detail_shares(
        &self,
        detail_id: i64,
    ) -> Result<Vec<DetailMemberShare>, StorageError> {
        let mut stmt = self
            .conn
            .prepare("SELECT * FROM detail_members WHERE detail_id = ?1 ORDER BY member_id")?;
        let rows = stmt.query_map([detail_id], Self::map_share)?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }
}
