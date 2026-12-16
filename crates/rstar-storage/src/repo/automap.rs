//! 自动记账映射仓储（合并原 Auto*MapEntity：文本 → 目标 id）。

use rusqlite::Connection;

use crate::repo::map_no_row;
use crate::StorageError;

/// 映射种类常量（`map_kind` 列取值；合并原 AutoAccountMap/AutoTypeMap/AutoShopMap 等）。
pub mod kind {
    /// 文本 → 账户 id（支付方式映射）
    pub const ACCOUNT: &str = "account";
    /// 文本 → 二级分类 id
    pub const CATEGORY: &str = "category";
    /// 文本 → 商家 id
    pub const SHOP: &str = "shop";
    /// 文本 → 标签 id
    pub const TAG: &str = "tag";
    /// 文本 → 成员 id
    pub const MEMBER: &str = "member";
    /// 文本 → 账本 id
    pub const BOOK: &str = "book";
    /// 文本 → 备注
    pub const REMARK: &str = "remark";
    /// 文本 → 币种 id（预留给自动记账规则扩展）
    pub const CURRENCY: &str = "currency";
}

/// 自动记账映射。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct AutoMap {
    /// 主键；插入时忽略
    pub id: i64,
    /// 映射种类（见 [`kind`]）
    pub map_kind: String,
    /// 来源 App 包名（空串 = 全局）
    pub app_package: String,
    /// 匹配文本
    pub text: String,
    /// 目标 id（按 kind 解释）
    pub target_id: i64,
    /// 更新时间（毫秒）
    pub updated_ms: i64,
}

/// 自动记账映射仓储。
pub struct AutoMapRepo<'a> {
    conn: &'a Connection,
}

impl<'a> AutoMapRepo<'a> {
    /// 基于连接构造。
    pub fn new(conn: &'a Connection) -> Self {
        Self { conn }
    }

    fn map(row: &rusqlite::Row) -> rusqlite::Result<AutoMap> {
        Ok(AutoMap {
            id: row.get("id")?,
            map_kind: row.get("map_kind")?,
            app_package: row.get("app_package")?,
            text: row.get("text")?,
            target_id: row.get("target_id")?,
            updated_ms: row.get("updated_ms")?,
        })
    }

    /// 写入或更新映射（同 kind+app+text 覆盖目标），返回映射 id。
    ///
    /// 用 `RETURNING id` 取回真实主键：冲突走的 UPDATE 分支不会刷新
    /// `last_insert_rowid()`，那种写法会返回上一次 INSERT 的 id（错行）。
    pub fn upsert(
        &self,
        map_kind: &str,
        app_package: &str,
        text: &str,
        target_id: i64,
        updated_ms: i64,
    ) -> Result<i64, StorageError> {
        let id = self.conn.query_row(
            "INSERT INTO auto_maps(map_kind, app_package, text, target_id, updated_ms)
             VALUES (?1, ?2, ?3, ?4, ?5)
             ON CONFLICT(map_kind, app_package, text)
             DO UPDATE SET target_id = excluded.target_id, updated_ms = excluded.updated_ms
             RETURNING id",
            rusqlite::params![map_kind, app_package, text, target_id, updated_ms],
            |r| r.get(0),
        )?;
        Ok(id)
    }

    /// 精确查找一条映射的目标 id。
    pub fn find(
        &self,
        map_kind: &str,
        app_package: &str,
        text: &str,
    ) -> Result<Option<i64>, StorageError> {
        let found = self.conn.query_row(
            "SELECT target_id FROM auto_maps WHERE map_kind = ?1 AND app_package = ?2 AND text = ?3",
            [map_kind, app_package, text],
            |r| r.get::<_, i64>(0),
        );
        match found {
            Ok(id) => Ok(Some(id)),
            Err(rusqlite::Error::QueryReturnedNoRows) => Ok(None),
            Err(e) => Err(e.into()),
        }
    }

    /// 删除一条映射。
    pub fn delete(
        &self,
        map_kind: &str,
        app_package: &str,
        text: &str,
    ) -> Result<(), StorageError> {
        self.conn.execute(
            "DELETE FROM auto_maps WHERE map_kind = ?1 AND app_package = ?2 AND text = ?3",
            [map_kind, app_package, text],
        )?;
        Ok(())
    }

    /// 列出某种类全部映射。
    pub fn list_by_kind(&self, map_kind: &str) -> Result<Vec<AutoMap>, StorageError> {
        let mut stmt = self
            .conn
            .prepare("SELECT * FROM auto_maps WHERE map_kind = ?1 ORDER BY text")?;
        let rows = stmt.query_map([map_kind], Self::map)?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }

    /// 按 id 取映射。
    pub fn get(&self, id: i64) -> Result<AutoMap, StorageError> {
        self.conn
            .query_row("SELECT * FROM auto_maps WHERE id = ?1", [id], Self::map)
            .map_err(|e| map_no_row(e, id, "auto_maps"))
    }
}
