//! 标签仓储（原 TagEntity/TagGroupEntity）+ 明细↔标签关系表。

use rusqlite::Connection;

use crate::repo::{map_no_row, not_found};
use crate::StorageError;

/// 标签分组。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct TagGroup {
    /// 主键；插入时忽略
    pub id: i64,
    /// 所属账本
    pub book_id: i64,
    /// 名称
    pub name: String,
    /// 软删标记
    pub deleted: bool,
}

/// 标签。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Tag {
    /// 主键；插入时忽略
    pub id: i64,
    /// 所属账本
    pub book_id: i64,
    /// 所属分组（可空）
    pub group_id: Option<i64>,
    /// 名称
    pub name: String,
    /// 颜色（v6；`#RRGGBB`/`#AARRGGBB`，可空）
    pub color: Option<String>,
    /// 排序
    pub sort: i64,
    /// 软删标记
    pub deleted: bool,
}

/// 标签仓储。
pub struct TagRepo<'a> {
    conn: &'a Connection,
}

impl<'a> TagRepo<'a> {
    /// 基于连接构造。
    pub fn new(conn: &'a Connection) -> Self {
        Self { conn }
    }

    fn map_group(row: &rusqlite::Row) -> rusqlite::Result<TagGroup> {
        Ok(TagGroup {
            id: row.get("id")?,
            book_id: row.get("book_id")?,
            name: row.get("name")?,
            deleted: row.get("deleted")?,
        })
    }

    fn map(row: &rusqlite::Row) -> rusqlite::Result<Tag> {
        Ok(Tag {
            id: row.get("id")?,
            book_id: row.get("book_id")?,
            group_id: row.get("group_id")?,
            name: row.get("name")?,
            color: row.get("color")?,
            sort: row.get("sort")?,
            deleted: row.get("deleted")?,
        })
    }

    /// 插入标签分组，返回新 id。
    pub fn insert_group(&self, g: &TagGroup) -> Result<i64, StorageError> {
        self.conn.execute(
            "INSERT INTO tag_groups(book_id, name, deleted) VALUES (?1, ?2, ?3)",
            rusqlite::params![g.book_id, g.name, g.deleted],
        )?;
        Ok(self.conn.last_insert_rowid())
    }

    /// 取标签分组。
    pub fn get_group(&self, id: i64) -> Result<TagGroup, StorageError> {
        self.conn
            .query_row(
                "SELECT * FROM tag_groups WHERE id = ?1",
                [id],
                Self::map_group,
            )
            .map_err(|e| map_no_row(e, id, "tag_groups"))
    }

    /// 某账本下未删标签分组（按 id；WP-22 bridge `list_tag_groups` 用）。
    pub fn list_groups_by_book(&self, book_id: i64) -> Result<Vec<TagGroup>, StorageError> {
        let mut stmt = self
            .conn
            .prepare("SELECT * FROM tag_groups WHERE book_id = ?1 AND deleted = 0 ORDER BY id")?;
        let rows = stmt.query_map([book_id], Self::map_group)?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }

    /// 更新标签分组名称。
    pub fn update_group(&self, g: &TagGroup) -> Result<(), StorageError> {
        let n = self.conn.execute(
            "UPDATE tag_groups SET name = ?1 WHERE id = ?2",
            rusqlite::params![g.name, g.id],
        )?;
        if n == 0 {
            return Err(not_found(g.id, "tag_groups"));
        }
        Ok(())
    }

    /// 软删标签分组，并把组内标签置为未分组（保留标签本身）。
    pub fn soft_delete_group(&self, id: i64) -> Result<(), StorageError> {
        self.conn
            .execute("UPDATE tags SET group_id = NULL WHERE group_id = ?1", [id])?;
        let n = self
            .conn
            .execute("UPDATE tag_groups SET deleted = 1 WHERE id = ?1", [id])?;
        if n == 0 {
            return Err(not_found(id, "tag_groups"));
        }
        Ok(())
    }

    /// 插入标签，返回新 id。
    pub fn insert(&self, t: &Tag) -> Result<i64, StorageError> {
        self.conn.execute(
            "INSERT INTO tags(book_id, group_id, name, color, sort, deleted)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
            rusqlite::params![t.book_id, t.group_id, t.name, t.color, t.sort, t.deleted],
        )?;
        Ok(self.conn.last_insert_rowid())
    }

    /// 更新标签。
    pub fn update(&self, t: &Tag) -> Result<(), StorageError> {
        let n = self.conn.execute(
            "UPDATE tags SET book_id = ?1, group_id = ?2, name = ?3, color = ?4, sort = ?5,
             deleted = ?6 WHERE id = ?7",
            rusqlite::params![t.book_id, t.group_id, t.name, t.color, t.sort, t.deleted, t.id],
        )?;
        if n == 0 {
            return Err(not_found(t.id, "tags"));
        }
        Ok(())
    }

    /// 软删标签。
    pub fn soft_delete(&self, id: i64) -> Result<(), StorageError> {
        let n = self
            .conn
            .execute("UPDATE tags SET deleted = 1 WHERE id = ?1", [id])?;
        if n == 0 {
            return Err(not_found(id, "tags"));
        }
        Ok(())
    }

    /// 取标签。
    pub fn get(&self, id: i64) -> Result<Tag, StorageError> {
        self.conn
            .query_row("SELECT * FROM tags WHERE id = ?1", [id], Self::map)
            .map_err(|e| map_no_row(e, id, "tags"))
    }

    /// 某账本下未删标签（按 sort、id）。
    pub fn list_by_book(&self, book_id: i64) -> Result<Vec<Tag>, StorageError> {
        let mut stmt = self
            .conn
            .prepare("SELECT * FROM tags WHERE book_id = ?1 AND deleted = 0 ORDER BY sort, id")?;
        let rows = stmt.query_map([book_id], Self::map)?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }

    /// 给明细挂标签（幂等）。
    pub fn link_detail(&self, detail_id: i64, tag_id: i64) -> Result<(), StorageError> {
        self.conn.execute(
            "INSERT OR IGNORE INTO detail_tags(detail_id, tag_id) VALUES (?1, ?2)",
            [detail_id, tag_id],
        )?;
        Ok(())
    }

    /// 给明细摘除标签。
    pub fn unlink_detail(&self, detail_id: i64, tag_id: i64) -> Result<(), StorageError> {
        self.conn.execute(
            "DELETE FROM detail_tags WHERE detail_id = ?1 AND tag_id = ?2",
            [detail_id, tag_id],
        )?;
        Ok(())
    }

    /// 取明细挂的全部未删标签。
    pub fn list_for_detail(&self, detail_id: i64) -> Result<Vec<Tag>, StorageError> {
        let mut stmt = self.conn.prepare(
            "SELECT t.* FROM tags t
             JOIN detail_tags dt ON dt.tag_id = t.id
             WHERE dt.detail_id = ?1 AND t.deleted = 0
             ORDER BY t.sort, t.id",
        )?;
        let rows = stmt.query_map([detail_id], Self::map)?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }

    /// 覆盖式设置明细的标签（先清后插；WP-22 bridge `set_detail_tags` 用）。
    ///
    /// 与 [`Self::link_detail`]/[`Self::unlink_detail`] 的逐条语义互补：
    /// 编辑页一次性提交整组标签时走本方法，空切片 = 清空全部关联。
    pub fn set_detail_tags(&self, detail_id: i64, tag_ids: &[i64]) -> Result<(), StorageError> {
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
        conn.execute("DELETE FROM detail_tags WHERE detail_id = ?1", [detail_id])?;
        for tag_id in tag_ids {
            conn.execute(
                "INSERT OR IGNORE INTO detail_tags(detail_id, tag_id) VALUES (?1, ?2)",
                [detail_id, *tag_id],
            )?;
        }
        if let Some(tx) = tx {
            tx.commit()?;
        }
        Ok(())
    }
}
