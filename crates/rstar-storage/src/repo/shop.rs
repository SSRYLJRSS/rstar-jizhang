//! 商家仓储（原 ShopEntity/ShopGroupEntity）。

use rusqlite::Connection;

use crate::repo::{map_no_row, not_found};
use crate::StorageError;

/// 商家分组。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ShopGroup {
    /// 主键；插入时忽略
    pub id: i64,
    /// 所属账本
    pub book_id: i64,
    /// 名称
    pub name: String,
    /// 软删标记
    pub deleted: bool,
}

/// 商家。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Shop {
    /// 主键；插入时忽略
    pub id: i64,
    /// 所属账本
    pub book_id: i64,
    /// 所属分组（可空）
    pub group_id: Option<i64>,
    /// 名称
    pub name: String,
    /// 地址（v6；普通文本，可空）
    pub address: Option<String>,
    /// 排序
    pub sort: i64,
    /// 软删标记
    pub deleted: bool,
}

/// 商家仓储。
pub struct ShopRepo<'a> {
    conn: &'a Connection,
}

impl<'a> ShopRepo<'a> {
    /// 基于连接构造。
    pub fn new(conn: &'a Connection) -> Self {
        Self { conn }
    }

    fn map_group(row: &rusqlite::Row) -> rusqlite::Result<ShopGroup> {
        Ok(ShopGroup {
            id: row.get("id")?,
            book_id: row.get("book_id")?,
            name: row.get("name")?,
            deleted: row.get("deleted")?,
        })
    }

    fn map(row: &rusqlite::Row) -> rusqlite::Result<Shop> {
        Ok(Shop {
            id: row.get("id")?,
            book_id: row.get("book_id")?,
            group_id: row.get("group_id")?,
            name: row.get("name")?,
            address: row.get("address")?,
            sort: row.get("sort")?,
            deleted: row.get("deleted")?,
        })
    }

    /// 插入商家分组，返回新 id。
    pub fn insert_group(&self, g: &ShopGroup) -> Result<i64, StorageError> {
        self.conn.execute(
            "INSERT INTO shop_groups(book_id, name, deleted) VALUES (?1, ?2, ?3)",
            rusqlite::params![g.book_id, g.name, g.deleted],
        )?;
        Ok(self.conn.last_insert_rowid())
    }

    /// 取商家分组。
    pub fn get_group(&self, id: i64) -> Result<ShopGroup, StorageError> {
        self.conn
            .query_row(
                "SELECT * FROM shop_groups WHERE id = ?1",
                [id],
                Self::map_group,
            )
            .map_err(|e| map_no_row(e, id, "shop_groups"))
    }

    /// 某账本下未删商家分组（按 id；WP-22 bridge `list_shops` 解析组名用）。
    pub fn list_groups_by_book(&self, book_id: i64) -> Result<Vec<ShopGroup>, StorageError> {
        let mut stmt = self
            .conn
            .prepare("SELECT * FROM shop_groups WHERE book_id = ?1 AND deleted = 0 ORDER BY id")?;
        let rows = stmt.query_map([book_id], Self::map_group)?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }

    /// 更新商家分组名称。
    pub fn update_group(&self, g: &ShopGroup) -> Result<(), StorageError> {
        let n = self.conn.execute(
            "UPDATE shop_groups SET name = ?1 WHERE id = ?2",
            rusqlite::params![g.name, g.id],
        )?;
        if n == 0 {
            return Err(not_found(g.id, "shop_groups"));
        }
        Ok(())
    }

    /// 软删商家分组，并把组内商家置为未分组（保留商家本身）。
    pub fn soft_delete_group(&self, id: i64) -> Result<(), StorageError> {
        self.conn
            .execute("UPDATE shops SET group_id = NULL WHERE group_id = ?1", [id])?;
        let n = self
            .conn
            .execute("UPDATE shop_groups SET deleted = 1 WHERE id = ?1", [id])?;
        if n == 0 {
            return Err(not_found(id, "shop_groups"));
        }
        Ok(())
    }

    /// 插入商家，返回新 id。
    pub fn insert(&self, s: &Shop) -> Result<i64, StorageError> {
        self.conn.execute(
            "INSERT INTO shops(book_id, group_id, name, address, sort, deleted)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
            rusqlite::params![s.book_id, s.group_id, s.name, s.address, s.sort, s.deleted],
        )?;
        Ok(self.conn.last_insert_rowid())
    }

    /// 更新商家。
    pub fn update(&self, s: &Shop) -> Result<(), StorageError> {
        let n = self.conn.execute(
            "UPDATE shops SET book_id = ?1, group_id = ?2, name = ?3, address = ?4, sort = ?5,
             deleted = ?6 WHERE id = ?7",
            rusqlite::params![s.book_id, s.group_id, s.name, s.address, s.sort, s.deleted, s.id],
        )?;
        if n == 0 {
            return Err(not_found(s.id, "shops"));
        }
        Ok(())
    }

    /// 软删商家。
    pub fn soft_delete(&self, id: i64) -> Result<(), StorageError> {
        let n = self
            .conn
            .execute("UPDATE shops SET deleted = 1 WHERE id = ?1", [id])?;
        if n == 0 {
            return Err(not_found(id, "shops"));
        }
        Ok(())
    }

    /// 取商家。
    pub fn get(&self, id: i64) -> Result<Shop, StorageError> {
        self.conn
            .query_row("SELECT * FROM shops WHERE id = ?1", [id], Self::map)
            .map_err(|e| map_no_row(e, id, "shops"))
    }

    /// 按名称在账本内找未删商家（自动记账商家归并依赖）。
    pub fn find_by_name(&self, book_id: i64, name: &str) -> Result<Option<Shop>, StorageError> {
        match self.conn.query_row(
            "SELECT * FROM shops WHERE book_id = ?1 AND name = ?2 AND deleted = 0 LIMIT 1",
            rusqlite::params![book_id, name],
            Self::map,
        ) {
            Ok(s) => Ok(Some(s)),
            Err(rusqlite::Error::QueryReturnedNoRows) => Ok(None),
            Err(e) => Err(e.into()),
        }
    }

    /// 按名称插入商家：账本内已有同名未删商家时直接返回原 id（不重复建行）。
    ///
    /// 名称按原样比较（调用方负责 trim）；口径同旧 App「商家按名归并」，
    /// 供 WP-22 bridge `insert_shop` 使用，避免自动记账/手工重复建同名商家。
    pub fn insert_unique_by_name(&self, s: &Shop) -> Result<i64, StorageError> {
        if let Some(existing) = self.find_by_name(s.book_id, &s.name)? {
            return Ok(existing.id);
        }
        self.insert(s)
    }

    /// 某账本下未删商家（按 sort、id）。
    pub fn list_by_book(&self, book_id: i64) -> Result<Vec<Shop>, StorageError> {
        let mut stmt = self
            .conn
            .prepare("SELECT * FROM shops WHERE book_id = ?1 AND deleted = 0 ORDER BY sort, id")?;
        let rows = stmt.query_map([book_id], Self::map)?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }
}
