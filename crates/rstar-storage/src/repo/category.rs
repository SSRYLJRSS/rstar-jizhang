//! 分类仓储：一级分类（原 TypeEntity）+ 二级分类（原 ItemTypeEntity）。

use std::collections::{HashMap, HashSet};

use rusqlite::Connection;

use crate::repo::{map_no_row, not_found};
use crate::StorageError;

/// 分类检查节点种类：一级组。
pub const CATEGORY_CHECK_NODE_GROUP: i64 = 0;
/// 分类检查节点种类：二级分类。
pub const CATEGORY_CHECK_NODE_CATEGORY: i64 = 1;

/// 分类检查问题枚举（非位掩码）：一级组重名。
pub const CATEGORY_ISSUE_DUP_GROUP: i64 = 1;
/// 分类检查问题枚举（非位掩码）：二级分类重名。
pub const CATEGORY_ISSUE_DUP_CATEGORY: i64 = 2;
/// 分类检查问题枚举（非位掩码）：空白或仅零宽不可见字符名称。
pub const CATEGORY_ISSUE_BLANK_LIKE: i64 = 3;
/// 分类检查问题枚举（非位掩码）：父组行不存在（孤儿）。
pub const CATEGORY_ISSUE_ORPHAN_MISSING: i64 = 4;
/// 分类检查问题枚举（非位掩码）：父组已软删（孤儿）。
pub const CATEGORY_ISSUE_ORPHAN_DELETED: i64 = 5;
/// 分类检查问题枚举（非位掩码）：分类存储账本与父组归属不一致。
pub const CATEGORY_ISSUE_BOOK_MISMATCH: i64 = 6;
/// 分类检查问题枚举（非位掩码）：分类账单类型与父组不一致。
pub const CATEGORY_ISSUE_TYPE_MISMATCH: i64 = 7;
/// 分类检查/批量清理的稳定机器错误码前缀（Dart 按 `<前缀><code>:` 映射文案）。
pub const CATEGORY_CHECK_ERR_PREFIX: &str = "CATEGORY_CHECK_ERR:";
/// 分类检查结果已变更（需重新检查后重试）的稳定错误码。
pub const CATEGORY_CHECK_ERR_STALE: &str = "stale";

/// 节点归属与有效账单类型解析结果（检查与批量删除共用同一口径）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CategoryNodeScope {
    /// 节点种类：0=一级组，1=二级分类
    pub node_kind: i64,
    /// 节点自身存储账本 id
    pub stored_book_id: i64,
    /// 节点自身存储账单类型
    pub stored_detail_type: i32,
    /// 解析后的检查/删除作用域账本 id
    pub scope_book_id: i64,
    /// 解析后的有效账单类型
    pub effective_detail_type: i32,
    /// 父组行是否存在（一级组恒为 false）
    pub parent_exists: bool,
    /// 父组行是否已软删（一级组/父组不存在时恒为 false）
    pub parent_deleted: bool,
}

/// 共享 resolver：一级组取自身存储归属与类型；二级分类在父组行存在（无论
/// live 还是软删）时取父组 `book_id + detail_type`，父组行不存在（FK 关闭/手工库）
/// 时回退分类自身存储值。
///
/// 检查与批量软删必须共用本函数，避免「检查归父组、删除按自身」的错位。
pub fn resolve_category_scope(
    node_kind: i64,
    stored_book_id: i64,
    stored_detail_type: i32,
    parent: Option<&CategoryGroup>,
) -> Result<CategoryNodeScope, StorageError> {
    match node_kind {
        CATEGORY_CHECK_NODE_GROUP => Ok(CategoryNodeScope {
            node_kind,
            stored_book_id,
            stored_detail_type,
            scope_book_id: stored_book_id,
            effective_detail_type: stored_detail_type,
            parent_exists: false,
            parent_deleted: false,
        }),
        CATEGORY_CHECK_NODE_CATEGORY => match parent {
            Some(parent) => Ok(CategoryNodeScope {
                node_kind,
                stored_book_id,
                stored_detail_type,
                scope_book_id: parent.book_id,
                effective_detail_type: parent.detail_type,
                parent_exists: true,
                parent_deleted: parent.deleted,
            }),
            None => Ok(CategoryNodeScope {
                node_kind,
                stored_book_id,
                stored_detail_type,
                scope_book_id: stored_book_id,
                effective_detail_type: stored_detail_type,
                parent_exists: false,
                parent_deleted: false,
            }),
        },
        other => Err(StorageError::Invalid(format!("未知分类节点类型: {other}"))),
    }
}

/// 分类检查报告中的一个问题节点（每个 live 节点至多一条，多问题合并在 issues）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CategoryCheckNode {
    /// 0=一级组，1=二级分类
    pub node_kind: i64,
    /// 节点主键
    pub id: i64,
    /// 原始名称
    pub name: String,
    /// 节点自身存储账本 id
    pub stored_book_id: i64,
    /// 节点自身存储账单类型
    pub stored_detail_type: i32,
    /// 解析后的作用域账本 id
    pub scope_book_id: i64,
    /// 解析后的有效账单类型
    pub effective_detail_type: i32,
    /// 父组 id（一级组为 0）
    pub parent_group_id: i64,
    /// 父组名称（无父组为空串）
    pub parent_group_name: String,
    /// 父组行是否存在
    pub parent_exists: bool,
    /// 父组行是否已软删
    pub parent_deleted: bool,
    /// 问题枚举集合（升序且不重复）
    pub issues: Vec<i64>,
    /// 重复聚类 key（仅 live 父组下的重名项且非空白时非空）
    pub duplicate_group_key: Option<String>,
    /// 一级组：其下 live 二级分类数；二级分类为 0
    pub descendant_live_count: i64,
    /// 关联未软删明细笔数；一级组为其下 live 二级分类合计，二级分类为自身引用数
    pub used_detail_count: i64,
    /// 一级组前 3 个 live 二级分类名称（按 id 升序）；二级分类为空
    pub sample_children: Vec<String>,
    /// 当前作用域下是否可被批量删除
    pub deletable: bool,
}

/// 分类检查报告。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CategoryCheckReport {
    /// 本次检查的账本 id
    pub scope_book_id: i64,
    /// 该账本当前是否可写
    pub scope_writable: bool,
    /// 只含 issues 非空的 live 节点
    pub nodes: Vec<CategoryCheckNode>,
}

/// 批量软删结果（ID 升序去重，只含实际由 live→deleted 的行）。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct CategoryCleanupOutcome {
    /// 实际软删的一级组 id
    pub affected_group_ids: Vec<i64>,
    /// 实际软删的二级分类 id（含组级联）
    pub affected_category_ids: Vec<i64>,
}

/// 一级分类（原 TypeEntity）。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct CategoryGroup {
    /// 主键；插入时忽略
    pub id: i64,
    /// 所属账本
    pub book_id: i64,
    /// 账单类型（0支出/1收入/2转账/3借贷/4系统）
    pub detail_type: i32,
    /// 图标名
    pub icon: Option<String>,
    /// 名称
    pub name: String,
    /// 颜色
    pub color: Option<String>,
    /// 排序
    pub sort: i64,
    /// 软删标记
    pub deleted: bool,
}

/// 二级分类（原 ItemTypeEntity）。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Category {
    /// 主键；插入时忽略
    pub id: i64,
    /// 所属账本
    pub book_id: i64,
    /// 账单类型
    pub detail_type: i32,
    /// 所属一级分类
    pub group_id: i64,
    /// 图标名
    pub icon: Option<String>,
    /// 名称
    pub name: String,
    /// 颜色
    pub color: Option<String>,
    /// 排序
    pub sort: i64,
    /// 常用排序（原 commonlyOrder）
    pub common_sort: i64,
    /// 使用次数
    pub use_count: i64,
    /// 软删标记
    pub deleted: bool,
}

/// 按名称解析分类的结果（歧义绝不取第一条）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CategoryMatch {
    /// 0 条匹配
    None,
    /// 唯一匹配
    One(Category),
    /// 多条匹配（跨组同名）
    Ambiguous,
}

/// 分类仓储。
pub struct CategoryRepo<'a> {
    conn: &'a Connection,
}

impl<'a> CategoryRepo<'a> {
    /// 基于连接构造。
    pub fn new(conn: &'a Connection) -> Self {
        Self { conn }
    }

    fn map_group(row: &rusqlite::Row) -> rusqlite::Result<CategoryGroup> {
        Ok(CategoryGroup {
            id: row.get("id")?,
            book_id: row.get("book_id")?,
            detail_type: row.get("detail_type")?,
            icon: row.get("icon")?,
            name: row.get("name")?,
            color: row.get("color")?,
            sort: row.get("sort")?,
            deleted: row.get("deleted")?,
        })
    }

    fn map_category(row: &rusqlite::Row) -> rusqlite::Result<Category> {
        Ok(Category {
            id: row.get("id")?,
            book_id: row.get("book_id")?,
            detail_type: row.get("detail_type")?,
            group_id: row.get("group_id")?,
            icon: row.get("icon")?,
            name: row.get("name")?,
            color: row.get("color")?,
            sort: row.get("sort")?,
            common_sort: row.get("common_sort")?,
            use_count: row.get("use_count")?,
            deleted: row.get("deleted")?,
        })
    }

    /// 插入一级分类，返回新 id。
    pub fn insert_group(&self, g: &CategoryGroup) -> Result<i64, StorageError> {
        self.conn.execute(
            "INSERT INTO type_groups(book_id, detail_type, icon, name, color, sort, deleted)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
            rusqlite::params![
                g.book_id,
                g.detail_type,
                g.icon,
                g.name,
                g.color,
                g.sort,
                g.deleted
            ],
        )?;
        Ok(self.conn.last_insert_rowid())
    }

    /// 插入二级分类，返回新 id。
    pub fn insert_category(&self, c: &Category) -> Result<i64, StorageError> {
        self.conn.execute(
            "INSERT INTO categories(book_id, detail_type, group_id, icon, name, color, sort, common_sort, use_count, deleted)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)",
            rusqlite::params![
                c.book_id,
                c.detail_type,
                c.group_id,
                c.icon,
                c.name,
                c.color,
                c.sort,
                c.common_sort,
                c.use_count,
                c.deleted
            ],
        )?;
        Ok(self.conn.last_insert_rowid())
    }

    /// 更新一级分类。
    pub fn update_group(&self, g: &CategoryGroup) -> Result<(), StorageError> {
        let n = self.conn.execute(
            "UPDATE type_groups SET book_id = ?1, detail_type = ?2, icon = ?3, name = ?4,
             color = ?5, sort = ?6, deleted = ?7 WHERE id = ?8",
            rusqlite::params![
                g.book_id,
                g.detail_type,
                g.icon,
                g.name,
                g.color,
                g.sort,
                g.deleted,
                g.id
            ],
        )?;
        if n == 0 {
            return Err(not_found(g.id, "type_groups"));
        }
        Ok(())
    }

    /// 更新二级分类。
    pub fn update_category(&self, c: &Category) -> Result<(), StorageError> {
        let n = self.conn.execute(
            "UPDATE categories SET book_id = ?1, detail_type = ?2, group_id = ?3, icon = ?4,
             name = ?5, color = ?6, sort = ?7, common_sort = ?8, use_count = ?9, deleted = ?10
             WHERE id = ?11",
            rusqlite::params![
                c.book_id,
                c.detail_type,
                c.group_id,
                c.icon,
                c.name,
                c.color,
                c.sort,
                c.common_sort,
                c.use_count,
                c.deleted,
                c.id
            ],
        )?;
        if n == 0 {
            return Err(not_found(c.id, "categories"));
        }
        Ok(())
    }

    /// 设置二级分类的图标/颜色（只改展示属性，不动名称/排序/使用次数）。
    ///
    /// 空串表示清空为默认（由 UI 按分类名/id 兜底）；不校验具体图标名或颜色格式，
    /// 以便兼容导入数据里的原生资源名（如 `iw7c_123`）。
    pub fn set_style(&self, id: i64, icon: &str, color: &str) -> Result<(), StorageError> {
        let n = self.conn.execute(
            "UPDATE categories SET icon = ?1, color = ?2 WHERE id = ?3 AND deleted = 0",
            rusqlite::params![icon, color, id],
        )?;
        if n == 0 {
            return Err(not_found(id, "categories"));
        }
        Ok(())
    }

    /// 某账本下全部未删二级分类（含图标/颜色；分类样式页一次取全）。
    pub fn list_styles(&self, book_id: i64) -> Result<Vec<Category>, StorageError> {
        let mut stmt = self
            .conn
            .prepare("SELECT * FROM categories WHERE book_id = ?1 AND deleted = 0 ORDER BY id")?;
        let rows = stmt.query_map([book_id], Self::map_category)?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }

    /// 软删一级分类，并级联软删其下全部二级分类。
    pub fn soft_delete_group(&self, id: i64) -> Result<(), StorageError> {
        let tx = if self.conn.is_autocommit() {
            Some(self.conn.unchecked_transaction()?)
        } else {
            None
        };
        let c: &Connection = match &tx {
            Some(t) => t,
            None => self.conn,
        };
        let n = c.execute("UPDATE type_groups SET deleted = 1 WHERE id = ?1", [id])?;
        if n == 0 {
            return Err(not_found(id, "type_groups"));
        }
        c.execute(
            "UPDATE categories SET deleted = 1 WHERE group_id = ?1",
            [id],
        )?;
        if let Some(t) = tx {
            t.commit()?;
        }
        Ok(())
    }

    /// 软删二级分类。
    pub fn soft_delete_category(&self, id: i64) -> Result<(), StorageError> {
        let n = self
            .conn
            .execute("UPDATE categories SET deleted = 1 WHERE id = ?1", [id])?;
        if n == 0 {
            return Err(not_found(id, "categories"));
        }
        Ok(())
    }

    /// 某账本下全部软删一级分类（回收站；按 sort、id）。
    pub fn list_deleted_groups(&self, book_id: i64) -> Result<Vec<CategoryGroup>, StorageError> {
        let mut stmt = self.conn.prepare(
            "SELECT * FROM type_groups WHERE book_id = ?1 AND deleted = 1 ORDER BY sort, id",
        )?;
        let rows = stmt.query_map([book_id], Self::map_group)?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }

    /// 某账本下全部软删二级分类（回收站；按 common_sort、sort、id）。
    pub fn list_deleted_categories(&self, book_id: i64) -> Result<Vec<Category>, StorageError> {
        let mut stmt = self.conn.prepare(
            "SELECT * FROM categories WHERE book_id = ?1 AND deleted = 1
             ORDER BY common_sort, sort, id",
        )?;
        let rows = stmt.query_map([book_id], Self::map_category)?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }

    /// 恢复软删一级分类（deleted 置 0；WP-10a 回收站）。
    ///
    /// 不级联恢复其下二级分类——软删时级联、恢复时各自独立（原 App 回收站四级独立语义）。
    pub fn restore_group(&self, id: i64) -> Result<(), StorageError> {
        let n = self
            .conn
            .execute("UPDATE type_groups SET deleted = 0 WHERE id = ?1", [id])?;
        if n == 0 {
            return Err(not_found(id, "type_groups"));
        }
        Ok(())
    }

    /// 恢复软删二级分类（deleted 置 0；WP-10a 回收站）。
    pub fn restore_category(&self, id: i64) -> Result<(), StorageError> {
        let n = self
            .conn
            .execute("UPDATE categories SET deleted = 0 WHERE id = ?1", [id])?;
        if n == 0 {
            return Err(not_found(id, "categories"));
        }
        Ok(())
    }

    /// 彻底删除一级分类（WP-10a 仅回收站内允许）：级联物理删除其下全部二级分类
    /// 与所有绑定该组/子分类的预算（ADR-0062），引用明细的 `group_id` /
    /// `category_id` 置 NULL（保留账单记录）。
    pub fn purge_group(&self, id: i64) -> Result<(), StorageError> {
        // 解绑、删预算、删二级分类、删一级分类同事务：末步失败不得丢掉二级分类。
        let tx = if self.conn.is_autocommit() {
            Some(self.conn.unchecked_transaction()?)
        } else {
            None
        };
        let conn: &Connection = match &tx {
            Some(t) => t,
            None => self.conn,
        };
        // budgets 的 class_* 是硬外键且无 ON DELETE；必须先删，否则 DELETE 分类会 FK 失败。
        // 预算属于配置而非历史账目，目标分类永久删除后已无法再命名/统计，故级联删除
        // （ADR-0062）；明细则保留并解绑。
        conn.execute(
            "DELETE FROM budgets
             WHERE class_group_id = ?1
                OR class_category_id IN (SELECT id FROM categories WHERE group_id = ?1)",
            [id],
        )?;
        conn.execute(
            "UPDATE details SET category_id = NULL
             WHERE category_id IN (SELECT id FROM categories WHERE group_id = ?1)",
            [id],
        )?;
        conn.execute(
            "UPDATE details SET group_id = NULL WHERE group_id = ?1",
            [id],
        )?;
        conn.execute("DELETE FROM categories WHERE group_id = ?1", [id])?;
        let n = conn.execute("DELETE FROM type_groups WHERE id = ?1", [id])?;
        if n == 0 {
            return Err(not_found(id, "type_groups"));
        }
        if let Some(t) = tx {
            t.commit()?;
        }
        Ok(())
    }

    /// 彻底删除二级分类（WP-10a 仅回收站内允许）：
    /// 删除所有绑定该分类的预算（ADR-0062），引用明细的 `category_id` 置 NULL
    /// （保留账单记录）后物理 DELETE。
    pub fn purge_category(&self, id: i64) -> Result<(), StorageError> {
        // 解绑、删预算与删除同事务：DELETE 失败时明细/预算引用必须保持原样。
        let tx = if self.conn.is_autocommit() {
            Some(self.conn.unchecked_transaction()?)
        } else {
            None
        };
        let conn: &Connection = match &tx {
            Some(t) => t,
            None => self.conn,
        };
        // budgets.class_category_id 是硬外键且无 ON DELETE，必须先删（ADR-0062）。
        conn.execute("DELETE FROM budgets WHERE class_category_id = ?1", [id])?;
        conn.execute(
            "UPDATE details SET category_id = NULL WHERE category_id = ?1",
            [id],
        )?;
        let n = conn.execute("DELETE FROM categories WHERE id = ?1", [id])?;
        if n == 0 {
            return Err(not_found(id, "categories"));
        }
        if let Some(t) = tx {
            t.commit()?;
        }
        Ok(())
    }

    /// 取一级分类。
    pub fn get_group(&self, id: i64) -> Result<CategoryGroup, StorageError> {
        self.conn
            .query_row(
                "SELECT * FROM type_groups WHERE id = ?1",
                [id],
                Self::map_group,
            )
            .map_err(|e| map_no_row(e, id, "type_groups"))
    }

    /// 取二级分类。
    pub fn get_category(&self, id: i64) -> Result<Category, StorageError> {
        self.conn
            .query_row(
                "SELECT * FROM categories WHERE id = ?1",
                [id],
                Self::map_category,
            )
            .map_err(|e| map_no_row(e, id, "categories"))
    }

    /// 某账本某账单类型下未删的一级分类（按 sort、id）。
    pub fn list_groups(
        &self,
        book_id: i64,
        detail_type: i32,
    ) -> Result<Vec<CategoryGroup>, StorageError> {
        let mut stmt = self.conn.prepare(
            "SELECT * FROM type_groups WHERE book_id = ?1 AND detail_type = ?2 AND deleted = 0
             ORDER BY sort, id",
        )?;
        let rows = stmt.query_map([book_id, i64::from(detail_type)], Self::map_group)?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }

    /// 某一级分类下未删的二级分类（按 common_sort、sort、id）。
    pub fn list_categories_by_group(&self, group_id: i64) -> Result<Vec<Category>, StorageError> {
        let mut stmt = self.conn.prepare(
            "SELECT * FROM categories WHERE group_id = ?1 AND deleted = 0
             ORDER BY common_sort, sort, id",
        )?;
        let rows = stmt.query_map([group_id], Self::map_category)?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }

    /// 某账本某账单类型下未删的二级分类。
    pub fn list_categories_by_book(
        &self,
        book_id: i64,
        detail_type: i32,
    ) -> Result<Vec<Category>, StorageError> {
        let mut stmt = self.conn.prepare(
            "SELECT * FROM categories WHERE book_id = ?1 AND detail_type = ?2 AND deleted = 0
             ORDER BY common_sort, sort, id",
        )?;
        let rows = stmt.query_map([book_id, i64::from(detail_type)], Self::map_category)?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }

    /// 某账本某账单类型下是否已有同名的未删一级分类（名称 `trim()` 后比较）。
    ///
    /// `exclude_id` 供改名时排除自身；只查未删行——回收站里的同名分类不会被
    /// `resolve_category` 命中，不应阻止新建（ADR-0072）。
    pub fn group_name_exists(
        &self,
        book_id: i64,
        detail_type: i32,
        name: &str,
        exclude_id: Option<i64>,
    ) -> Result<bool, StorageError> {
        let name = name.trim();
        let mut stmt = self.conn.prepare(
            "SELECT id, name FROM type_groups
             WHERE book_id = ?1 AND detail_type = ?2 AND deleted = 0",
        )?;
        let rows = stmt.query_map([book_id, i64::from(detail_type)], |row| {
            Ok((row.get::<_, i64>(0)?, row.get::<_, String>(1)?))
        })?;
        for row in rows {
            let (id, existing) = row?;
            if Some(id) == exclude_id {
                continue;
            }
            if existing.trim() == name {
                return Ok(true);
            }
        }
        Ok(false)
    }

    /// 某账本某账单类型下是否已有同名的未删二级分类（名称 `trim()` 后比较）。
    ///
    /// 可见性以一级组所属账本/类型为准（与 [`Self::resolve_category`] 一致），
    /// 因此按 `type_groups` 联查，而不是只看 `categories.book_id`（导入数据的
    /// 分类行可能与组不一致）。`exclude_id` 供改名时排除自身。
    pub fn category_name_exists(
        &self,
        book_id: i64,
        detail_type: i32,
        name: &str,
        exclude_id: Option<i64>,
    ) -> Result<bool, StorageError> {
        let name = name.trim();
        let mut stmt = self.conn.prepare(
            "SELECT c.id, c.name FROM categories c
             JOIN type_groups g ON g.id = c.group_id
             WHERE g.book_id = ?1 AND g.detail_type = ?2
               AND c.deleted = 0 AND g.deleted = 0",
        )?;
        let rows = stmt.query_map([book_id, i64::from(detail_type)], |row| {
            Ok((row.get::<_, i64>(0)?, row.get::<_, String>(1)?))
        })?;
        for row in rows {
            let (id, existing) = row?;
            if Some(id) == exclude_id {
                continue;
            }
            if existing.trim() == name {
                return Ok(true);
            }
        }
        Ok(false)
    }

    /// 某账本某类型下一级组可用的队尾 `sort`（全体行含回收站，取最大值 + 1）。
    pub fn next_group_sort(&self, book_id: i64, detail_type: i32) -> Result<i64, StorageError> {
        let tail = self.conn.query_row(
            "SELECT COALESCE(MAX(sort), -1) + 1 FROM type_groups
             WHERE book_id = ?1 AND detail_type = ?2",
            [book_id, i64::from(detail_type)],
            |row| row.get::<_, i64>(0),
        )?;
        Ok(tail)
    }

    /// 某一级组下二级分类可用的队尾排序值（`sort` 与 `common_sort` 同值）。
    ///
    /// 取 `sort` 与 `common_sort` 两个最大值中的较大者 + 1：`move_category` 会把
    /// 两者同步重编号，新建必须同时写到队尾，否则 `common_sort` 默认 0 会让新分类
    /// 排到被重编号过的组最前面（ADR-0072）。
    pub fn next_category_sort(&self, group_id: i64) -> Result<i64, StorageError> {
        let (sort_tail, common_tail) = self.conn.query_row(
            "SELECT COALESCE(MAX(sort), -1) + 1, COALESCE(MAX(common_sort), -1) + 1
             FROM categories WHERE group_id = ?1",
            [group_id],
            |row| Ok((row.get::<_, i64>(0)?, row.get::<_, i64>(1)?)),
        )?;
        Ok(sort_tail.max(common_tail))
    }

    /// 重排同一 `book_id + detail_type` 下的一级组（ADR-0072）。
    ///
    /// `group_ids` 必须恰好是该范围内**全部未删一级组**的目标顺序：重复、不存在、
    /// 已软删、跨类型/账本、少传或多传都整批拒绝，不写任何一行。校验全部通过后
    /// 在同一事务里把 `sort` 重编号 0..N，组外顺序与其他字段不动。
    pub fn reorder_groups(&self, group_ids: &[i64]) -> Result<(), StorageError> {
        if group_ids.is_empty() {
            return Ok(());
        }
        let mut seen = HashSet::with_capacity(group_ids.len());
        let mut scope: Option<(i64, i32)> = None;
        for &id in group_ids {
            if !seen.insert(id) {
                return Err(StorageError::Invalid(format!("排序一级分类 id 重复: {id}")));
            }
            let group = self.get_group(id)?;
            if group.deleted {
                return Err(StorageError::Invalid(format!(
                    "已删除一级分类不能排序: {id}"
                )));
            }
            let current = (group.book_id, group.detail_type);
            match scope {
                Some(expected) if expected != current => {
                    return Err(StorageError::Invalid(
                        "排序一级分类不属于同一账本/账单类型".into(),
                    ));
                }
                None => scope = Some(current),
                _ => {}
            }
        }
        let Some((book_id, detail_type)) = scope else {
            return Ok(());
        };
        let current = self.list_groups(book_id, detail_type)?;
        if !covers_all(group_ids, current.iter().map(|g| g.id)) {
            return Err(StorageError::Invalid(
                "排序一级分类必须覆盖该账本/类型下全部未删一级分类".into(),
            ));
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
        for (sort, &id) in group_ids.iter().enumerate() {
            conn.execute(
                "UPDATE type_groups SET sort = ?1 WHERE id = ?2",
                rusqlite::params![sort as i64, id],
            )?;
        }
        if let Some(t) = tx {
            t.commit()?;
        }
        Ok(())
    }

    /// 重排同一一级组内的二级分类（ADR-0072）。
    ///
    /// `category_ids` 必须恰好是该组下**全部未删二级分类**的目标顺序：重复、
    /// 不存在、已软删、跨组、少传或多传都整批拒绝，不写任何一行。校验全部通过后
    /// 在同一事务里把 `sort` 与 `common_sort` 同步重编号 0..N——读取顺序是
    /// `common_sort, sort, id`，只改一个字段顺序不会生效。金额/明细/使用次数与
    /// 组外顺序不动。
    pub fn reorder_categories(&self, category_ids: &[i64]) -> Result<(), StorageError> {
        if category_ids.is_empty() {
            return Ok(());
        }
        let mut seen = HashSet::with_capacity(category_ids.len());
        let mut group_id: Option<i64> = None;
        for &id in category_ids {
            if !seen.insert(id) {
                return Err(StorageError::Invalid(format!("排序二级分类 id 重复: {id}")));
            }
            let category = self.get_category(id)?;
            if category.deleted {
                return Err(StorageError::Invalid(format!(
                    "已删除二级分类不能排序: {id}"
                )));
            }
            match group_id {
                Some(expected) if expected != category.group_id => {
                    return Err(StorageError::Invalid(
                        "排序二级分类不属于同一一级分类".into(),
                    ));
                }
                None => group_id = Some(category.group_id),
                _ => {}
            }
        }
        let Some(group_id) = group_id else {
            return Ok(());
        };
        let current = self.list_categories_by_group(group_id)?;
        if !covers_all(category_ids, current.iter().map(|c| c.id)) {
            return Err(StorageError::Invalid(
                "排序二级分类必须覆盖该组全部未删二级分类".into(),
            ));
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
        for (sort, &id) in category_ids.iter().enumerate() {
            conn.execute(
                "UPDATE categories SET sort = ?1, common_sort = ?1 WHERE id = ?2",
                rusqlite::params![sort as i64, id],
            )?;
        }
        if let Some(t) = tx {
            t.commit()?;
        }
        Ok(())
    }

    /// 按名称解析二级分类（RP-03/RP-22 共享语义）。
    ///
    /// 归属以一级组为准（`g.book_id + g.detail_type`）：分类管理页与记账页都按
    /// 「组所属账本/类型」展示二级分类；导入数据的 `categories.book_id` 可能与组
    /// 不一致，若仍按 `c.book_id` 过滤，界面看得到的分类会解析不到（自动记账会
    /// 记成「未分类」）。
    ///
    /// 名称在 Rust 侧 `trim()` 后比较：导入名称可能带首尾空白，界面看不出来，
    /// 精确 SQL 比较会漏。`group_name` 只用于进一步收窄一级组。
    ///
    /// 0 条 = 未匹配，1 条 = 成功，>1 条 = 歧义（调用方不得随便取第一条）。
    pub fn resolve_category(
        &self,
        book_id: i64,
        detail_type: i32,
        name: &str,
        group_name: Option<&str>,
    ) -> Result<CategoryMatch, StorageError> {
        let name = name.trim();
        if name.is_empty() {
            return Ok(CategoryMatch::None);
        }
        let group_name = group_name.map(str::trim).filter(|s| !s.is_empty());
        let mut stmt = self.conn.prepare(
            "SELECT c.* FROM categories c
             JOIN type_groups g ON g.id = c.group_id
             WHERE g.book_id = ?1 AND c.deleted = 0 AND g.deleted = 0
               AND g.detail_type = ?2
               AND (?3 IS NULL OR TRIM(g.name) = ?3)
             ORDER BY c.id",
        )?;
        let rows = stmt.query_map(
            rusqlite::params![book_id, i64::from(detail_type), group_name],
            Self::map_category,
        )?;
        let mut first: Option<Category> = None;
        for row in rows {
            let c = row?;
            if c.name.trim() != name {
                continue;
            }
            if first.is_some() {
                return Ok(CategoryMatch::Ambiguous);
            }
            first = Some(c);
        }
        Ok(match first {
            Some(c) => CategoryMatch::One(c),
            None => CategoryMatch::None,
        })
    }

    /// 按名称在本账本内查二级分类（历史兼容；仅按名称，可能跨收支命中）。
    ///
    /// 新代码请用 [`CategoryRepo::resolve_category`]，必须带 `detail_type`。
    pub fn find_category_by_name(
        &self,
        book_id: i64,
        name: &str,
    ) -> Result<Option<Category>, StorageError> {
        let found = self.conn.query_row(
            "SELECT * FROM categories WHERE book_id = ?1 AND name = ?2 AND deleted = 0 LIMIT 1",
            rusqlite::params![book_id, name],
            Self::map_category,
        );
        match found {
            Ok(c) => Ok(Some(c)),
            Err(rusqlite::Error::QueryReturnedNoRows) => Ok(None),
            Err(e) => Err(e.into()),
        }
    }

    /// 检查某账本全部类型的分类问题（只读一致快照）。
    ///
    /// 只返回 issues 非空的 live 节点；`scope_writable` 由调用方按账本写门判定，
    /// 这里只据此计算每个节点的 `deletable`。多条 SELECT 在单个读事务内完成，
    /// 其他连接并发写入时不会读到分类/父组半态。
    pub fn inspect_check(
        &self,
        scope_book_id: i64,
        scope_writable: bool,
    ) -> Result<CategoryCheckReport, StorageError> {
        let tx = if self.conn.is_autocommit() {
            Some(rusqlite::Transaction::new_unchecked(
                self.conn,
                rusqlite::TransactionBehavior::Deferred,
            )?)
        } else {
            None
        };
        let conn: &Connection = match &tx {
            Some(t) => t,
            None => self.conn,
        };
        let report = inspect_check_inner(conn, scope_book_id, scope_writable)?;
        if let Some(t) = tx {
            t.commit()?;
        }
        Ok(report)
    }

    /// 分类检查结果的批量软删（调用方已开 IMMEDIATE 事务并在同一事务内完成
    /// 完整账本写门）。
    ///
    /// 事务内按与 [`CategoryRepo::inspect_check`] 同一套规则重新评估全部
    /// live 节点（同一 resolver 与问题判定，并使用调用方传入的实际
    /// `scope_writable`），显式选中的组/分类必须仍存在 issue 且
    /// `deletable == true`（存储账本与作用域均为请求账本、未软删），任一
    /// 不满足整批返回可重检错误，由外层事务回滚、零写入。级联只处理当前
    /// live 子分类且要求其存储账本与作用域一致；只写 `deleted=1`，组级联
    /// SQL 严格带 `AND deleted = 0`，不调用 purge，不动明细/预算。
    pub fn soft_delete_check_items(
        &self,
        scope_book_id: i64,
        scope_writable: bool,
        group_ids: &[i64],
        category_ids: &[i64],
    ) -> Result<CategoryCleanupOutcome, StorageError> {
        let group_ids = dedupe_i64(group_ids);
        let category_ids = dedupe_i64(category_ids);
        if group_ids.is_empty() && category_ids.is_empty() {
            return Ok(CategoryCleanupOutcome::default());
        }

        let all_groups = load_all_groups(self.conn)?;
        let groups_by_id: HashMap<i64, &CategoryGroup> =
            all_groups.iter().map(|g| (g.id, g)).collect();
        let all_live_categories = load_all_live_categories(self.conn)?;

        // 写门与事务之间账本可能被并发软删；与检查同一快照重读，删除要求
        // 目标账本仍 live。
        let book = crate::repo::BookRepo::new(self.conn)
            .get(scope_book_id)
            .map_err(|e| match e {
                StorageError::NotFound(..) => {
                    recheck_err(format!("目标账本不存在: {scope_book_id}"))
                }
                other => other,
            })?;
        if book.deleted {
            return Err(recheck_err(format!("目标账本已删除: {scope_book_id}")));
        }

        // 与 inspect_check 共用的唯一问题判定入口：检查后被并发改名/换父组/
        // 软删/跨账本修改的节点，按其当前状态重新判定。
        // 删除二次校验不依赖明细引用数，避免在写事务内多跑一次分组统计。
        let no_detail_counts: HashMap<i64, i64> = HashMap::new();
        let report = evaluate_category_check(
            &all_groups,
            &all_live_categories,
            &no_detail_counts,
            scope_book_id,
            scope_writable,
        )?;
        let issue_nodes: HashMap<(i64, i64), &CategoryCheckNode> = report
            .nodes
            .iter()
            .map(|n| ((n.node_kind, n.id), n))
            .collect();

        let mut cascaded_category_ids: HashSet<i64> = HashSet::new();
        let mut selected_group_ids: Vec<i64> = Vec::with_capacity(group_ids.len());
        for &gid in &group_ids {
            let Some(node) = issue_nodes.get(&(CATEGORY_CHECK_NODE_GROUP, gid)).copied() else {
                return Err(recheck_err(format!("一级组当前不在检查问题中: {gid}")));
            };
            if node.scope_book_id != scope_book_id || node.stored_book_id != scope_book_id {
                return Err(recheck_err(format!("一级组不属于当前账本: {gid}")));
            }
            let Some(group) = groups_by_id.get(&gid).copied() else {
                return Err(recheck_err(format!("一级组不存在: {gid}")));
            };
            for child in all_live_categories.iter().filter(|c| c.group_id == gid) {
                let child_scope = resolve_category_scope(
                    CATEGORY_CHECK_NODE_CATEGORY,
                    child.book_id,
                    child.detail_type,
                    Some(group),
                )?;
                if child_scope.scope_book_id != scope_book_id {
                    return Err(recheck_err(format!(
                        "级联子分类不属于当前账本: {gid}/{}",
                        child.id
                    )));
                }
                if child.book_id != scope_book_id {
                    return Err(recheck_err(format!(
                        "一级组含其它存储账本子分类: group={gid} category={}",
                        child.id
                    )));
                }
                cascaded_category_ids.insert(child.id);
            }
            if !node.deletable {
                return Err(recheck_err(format!("一级组当前不可删除: {gid}")));
            }
            selected_group_ids.push(gid);
        }

        let mut explicit_category_ids: Vec<i64> = Vec::with_capacity(category_ids.len());
        for &cid in &category_ids {
            let Some(node) = issue_nodes
                .get(&(CATEGORY_CHECK_NODE_CATEGORY, cid))
                .copied()
            else {
                return Err(recheck_err(format!("二级分类当前不在检查问题中: {cid}")));
            };
            if node.scope_book_id != scope_book_id {
                return Err(recheck_err(format!("二级分类不属于当前账本: {cid}")));
            }
            if node.stored_book_id != scope_book_id {
                return Err(recheck_err(format!(
                    "二级分类存储于其它账本，禁止跨账本删除: {cid}"
                )));
            }
            if !node.deletable {
                return Err(recheck_err(format!("二级分类当前不可删除: {cid}")));
            }
            explicit_category_ids.push(cid);
        }

        let mut affected_group_ids = selected_group_ids;
        affected_group_ids.sort_unstable();
        for &gid in &affected_group_ids {
            // 只动 live 子分类，避免误改已软删且存储于其它账本的子分类行；
            // 该口径独立于既有单删 `soft_delete_group`，不改后者语义。
            self.conn.execute(
                "UPDATE categories SET deleted = 1 WHERE group_id = ?1 AND deleted = 0",
                [gid],
            )?;
            let changed = self.conn.execute(
                "UPDATE type_groups SET deleted = 1 WHERE id = ?1 AND deleted = 0",
                [gid],
            )?;
            if changed == 0 {
                return Err(recheck_err(format!("一级组状态已变更: {gid}")));
            }
        }

        let mut affected_categories: HashSet<i64> = cascaded_category_ids;
        for &cid in &explicit_category_ids {
            if affected_categories.contains(&cid) {
                continue;
            }
            let changed = self.conn.execute(
                "UPDATE categories SET deleted = 1 WHERE id = ?1 AND deleted = 0",
                [cid],
            )?;
            if changed == 0 {
                return Err(recheck_err(format!("二级分类状态已变更: {cid}")));
            }
            affected_categories.insert(cid);
        }
        let mut affected_category_ids: Vec<i64> = affected_categories.into_iter().collect();
        affected_category_ids.sort_unstable();
        Ok(CategoryCleanupOutcome {
            affected_group_ids,
            affected_category_ids,
        })
    }
}

fn recheck_err(detail: impl Into<String>) -> StorageError {
    StorageError::Invalid(format!(
        "{CATEGORY_CHECK_ERR_PREFIX}{CATEGORY_CHECK_ERR_STALE}: 分类检查结果已变更，请重新检查后重试: {}",
        detail.into()
    ))
}

fn dedupe_i64(ids: &[i64]) -> Vec<i64> {
    let mut seen = HashSet::with_capacity(ids.len());
    let mut out = Vec::with_capacity(ids.len());
    for &id in ids {
        if seen.insert(id) {
            out.push(id);
        }
    }
    out
}

fn load_all_groups(conn: &Connection) -> Result<Vec<CategoryGroup>, StorageError> {
    let mut stmt = conn.prepare("SELECT * FROM type_groups ORDER BY id")?;
    let rows = stmt.query_map([], CategoryRepo::map_group)?;
    Ok(rows.collect::<Result<Vec<_>, _>>()?)
}

fn load_all_live_categories(conn: &Connection) -> Result<Vec<Category>, StorageError> {
    let mut stmt = conn.prepare("SELECT * FROM categories WHERE deleted = 0 ORDER BY id")?;
    let rows = stmt.query_map([], CategoryRepo::map_category)?;
    Ok(rows.collect::<Result<Vec<_>, _>>()?)
}

/// 单条 `GROUP BY category_id` 走 `idx_details_category`，统计未软删明细对每个二级分类的引用数。
fn load_category_detail_counts(conn: &Connection) -> Result<HashMap<i64, i64>, StorageError> {
    let mut stmt = conn.prepare(
        "SELECT category_id, COUNT(*) FROM details
         WHERE category_id IS NOT NULL AND deleted = 0
         GROUP BY category_id",
    )?;
    let rows = stmt.query_map([], |row| Ok((row.get::<_, i64>(0)?, row.get::<_, i64>(1)?)))?;
    let mut counts = HashMap::new();
    for row in rows {
        let (category_id, count) = row?;
        counts.insert(category_id, count);
    }
    Ok(counts)
}

fn is_blank_like(name: &str) -> bool {
    name.chars().all(|c| {
        c.is_whitespace() || matches!(c, '\u{200B}' | '\u{200C}' | '\u{200D}' | '\u{FEFF}')
    })
}

/// 等价 Dart `Uri.encodeComponent`：仅保留 unreserved `A-Za-z0-9-_.!~*'()`,
/// 其余 UTF-8 字节按 `%XX` 大写编码；用于重复聚类 key 的整串等值比较。
fn encode_uri_component(input: &str) -> String {
    const HEX: &[u8; 16] = b"0123456789ABCDEF";
    let mut out = String::with_capacity(input.len());
    for &byte in input.as_bytes() {
        let keep = byte.is_ascii_alphanumeric()
            || matches!(
                byte,
                b'-' | b'_' | b'.' | b'!' | b'~' | b'*' | b'\'' | b'(' | b')'
            );
        if keep {
            out.push(char::from(byte));
        } else {
            out.push('%');
            out.push(char::from(HEX[usize::from(byte >> 4)]));
            out.push(char::from(HEX[usize::from(byte & 0x0F)]));
        }
    }
    out
}

fn duplicate_key(
    prefix: &str,
    scope_book_id: i64,
    effective_detail_type: i32,
    name: &str,
) -> String {
    format!(
        "{prefix}:{scope_book_id}:{effective_detail_type}:{}",
        encode_uri_component(name.trim())
    )
}

#[cfg(test)]
thread_local! {
    /// 检查/解析单测钩子：在快照内完成首个 SELECT 后、读取其余表前触发，
    /// 用于验证第二连接提交写入时报告仍基于同一只读快照。
    pub(crate) static CATEGORY_INSPECT_TEST_HOOK: std::cell::RefCell<Option<Box<dyn FnOnce()>>> =
        const { std::cell::RefCell::new(None) };
}

fn inspect_check_inner(
    conn: &Connection,
    scope_book_id: i64,
    scope_writable: bool,
) -> Result<CategoryCheckReport, StorageError> {
    // 账本必须存在（调用方通常已先过 ensure_book_writable）。
    crate::repo::BookRepo::new(conn).get(scope_book_id)?;
    // 先读一级组，再触发测试钩子（若有），最后读二级分类：同一事务内两次读
    // 共享固定快照，第二连接并发提交也不会读到半态。
    let all_groups = load_all_groups(conn)?;
    #[cfg(test)]
    CATEGORY_INSPECT_TEST_HOOK.with(|slot| {
        if let Some(hook) = slot.borrow_mut().take() {
            hook();
        }
    });
    let all_categories_live = load_all_live_categories(conn)?;
    let detail_counts = load_category_detail_counts(conn)?;
    evaluate_category_check(
        &all_groups,
        &all_categories_live,
        &detail_counts,
        scope_book_id,
        scope_writable,
    )
}

/// 检查规则唯一判定入口：`inspect_check` 与批量删除的二次校验共用同一份
/// resolver / 问题判定，避免删除侧另写一套口径。
fn evaluate_category_check(
    all_groups: &[CategoryGroup],
    all_categories_live: &[Category],
    detail_counts: &HashMap<i64, i64>,
    scope_book_id: i64,
    scope_writable: bool,
) -> Result<CategoryCheckReport, StorageError> {
    let groups_by_id: HashMap<i64, &CategoryGroup> = all_groups.iter().map(|g| (g.id, g)).collect();

    // 一级组重名计数：同 scope + effective_detail_type + trim(name) 非空。
    let mut group_dup_counts: HashMap<(i64, i32, String), usize> = HashMap::new();
    for g in all_groups.iter().filter(|g| !g.deleted) {
        let trimmed = g.name.trim();
        if trimmed.is_empty() {
            continue;
        }
        *group_dup_counts
            .entry((g.book_id, g.detail_type, trimmed.to_string()))
            .or_insert(0) += 1;
    }

    // 二级分类重名计数：仅 live 父组下的 live 分类（与 category_name_exists /
    // resolve_category 的 g.deleted=0 口径一致）；孤儿不参与判重。
    let mut cat_dup_counts: HashMap<(i64, i32, String), usize> = HashMap::new();
    for c in all_categories_live {
        let Some(parent) = groups_by_id.get(&c.group_id) else {
            continue;
        };
        if parent.deleted {
            continue;
        }
        let trimmed = c.name.trim();
        if trimmed.is_empty() {
            continue;
        }
        *cat_dup_counts
            .entry((parent.book_id, parent.detail_type, trimmed.to_string()))
            .or_insert(0) += 1;
    }

    let mut live_children_by_group: HashMap<i64, Vec<&Category>> = HashMap::new();
    for c in all_categories_live {
        live_children_by_group
            .entry(c.group_id)
            .or_default()
            .push(c);
    }

    let mut nodes: Vec<CategoryCheckNode> = Vec::new();

    for g in all_groups
        .iter()
        .filter(|g| !g.deleted && g.book_id == scope_book_id)
    {
        let scope =
            resolve_category_scope(CATEGORY_CHECK_NODE_GROUP, g.book_id, g.detail_type, None)?;
        let trimmed = g.name.trim();
        let blank_like = is_blank_like(&g.name);
        let duplicate = !trimmed.is_empty()
            && group_dup_counts
                .get(&(
                    scope.scope_book_id,
                    scope.effective_detail_type,
                    trimmed.to_string(),
                ))
                .copied()
                .unwrap_or(0)
                > 1;
        let mut issues = Vec::new();
        if duplicate {
            issues.push(CATEGORY_ISSUE_DUP_GROUP);
        }
        if blank_like {
            issues.push(CATEGORY_ISSUE_BLANK_LIKE);
        }
        if issues.is_empty() {
            continue;
        }
        let children = live_children_by_group.get(&g.id);
        let descendant_live_count = children.map_or(0, |v| v.len() as i64);
        let used_detail_count = children.map_or(0, |v| {
            v.iter()
                .map(|c| detail_counts.get(&c.id).copied().unwrap_or(0))
                .sum()
        });
        let sample_children = children.map_or_else(Vec::new, |v| {
            v.iter().take(3).map(|c| c.name.clone()).collect()
        });
        let children_all_same_book = children
            .map(|v| v.iter().all(|c| c.book_id == scope_book_id))
            .unwrap_or(true);
        let deletable = scope_writable && g.book_id == scope_book_id && children_all_same_book;
        let duplicate_group_key = if duplicate && !blank_like {
            Some(duplicate_key(
                "group",
                scope.scope_book_id,
                scope.effective_detail_type,
                &g.name,
            ))
        } else {
            None
        };
        nodes.push(CategoryCheckNode {
            node_kind: CATEGORY_CHECK_NODE_GROUP,
            id: g.id,
            name: g.name.clone(),
            stored_book_id: scope.stored_book_id,
            stored_detail_type: scope.stored_detail_type,
            scope_book_id: scope.scope_book_id,
            effective_detail_type: scope.effective_detail_type,
            parent_group_id: 0,
            parent_group_name: String::new(),
            parent_exists: scope.parent_exists,
            parent_deleted: scope.parent_deleted,
            issues,
            duplicate_group_key,
            descendant_live_count,
            used_detail_count,
            sample_children,
            deletable,
        });
    }

    for c in all_categories_live {
        let parent = groups_by_id.get(&c.group_id).copied();
        let scope = resolve_category_scope(
            CATEGORY_CHECK_NODE_CATEGORY,
            c.book_id,
            c.detail_type,
            parent,
        )?;
        if scope.scope_book_id != scope_book_id {
            continue;
        }
        let trimmed = c.name.trim();
        let blank_like = is_blank_like(&c.name);
        let parent_live = scope.parent_exists && !scope.parent_deleted;
        let duplicate = parent_live
            && !trimmed.is_empty()
            && cat_dup_counts
                .get(&(
                    scope.scope_book_id,
                    scope.effective_detail_type,
                    trimmed.to_string(),
                ))
                .copied()
                .unwrap_or(0)
                > 1;
        let mut issues = Vec::new();
        if duplicate {
            issues.push(CATEGORY_ISSUE_DUP_CATEGORY);
        }
        if blank_like {
            issues.push(CATEGORY_ISSUE_BLANK_LIKE);
        }
        if !scope.parent_exists {
            issues.push(CATEGORY_ISSUE_ORPHAN_MISSING);
        } else if scope.parent_deleted {
            issues.push(CATEGORY_ISSUE_ORPHAN_DELETED);
        }
        if let Some(parent) = parent {
            if c.book_id != parent.book_id {
                issues.push(CATEGORY_ISSUE_BOOK_MISMATCH);
            }
            if c.detail_type != parent.detail_type {
                issues.push(CATEGORY_ISSUE_TYPE_MISMATCH);
            }
        }
        if issues.is_empty() {
            continue;
        }
        let deletable = scope_writable && c.book_id == scope_book_id;
        let used_detail_count = detail_counts.get(&c.id).copied().unwrap_or(0);
        let duplicate_group_key = if duplicate && !blank_like {
            Some(duplicate_key(
                "cat",
                scope.scope_book_id,
                scope.effective_detail_type,
                &c.name,
            ))
        } else {
            None
        };
        nodes.push(CategoryCheckNode {
            node_kind: CATEGORY_CHECK_NODE_CATEGORY,
            id: c.id,
            name: c.name.clone(),
            stored_book_id: scope.stored_book_id,
            stored_detail_type: scope.stored_detail_type,
            scope_book_id: scope.scope_book_id,
            effective_detail_type: scope.effective_detail_type,
            parent_group_id: c.group_id,
            parent_group_name: parent.map(|p| p.name.clone()).unwrap_or_default(),
            parent_exists: scope.parent_exists,
            parent_deleted: scope.parent_deleted,
            issues,
            duplicate_group_key,
            descendant_live_count: 0,
            used_detail_count,
            sample_children: Vec::new(),
            deletable,
        });
    }

    nodes.sort_by(|a, b| {
        (a.effective_detail_type, a.node_kind, a.name.trim(), a.id).cmp(&(
            b.effective_detail_type,
            b.node_kind,
            b.name.trim(),
            b.id,
        ))
    });

    Ok(CategoryCheckReport {
        scope_book_id,
        scope_writable,
        nodes,
    })
}

/// `ids` 是否与 `existing` 恰好是同一集合（重排批次必须覆盖父下全部未删子项）。
fn covers_all(ids: &[i64], existing: impl Iterator<Item = i64>) -> bool {
    let existing: HashSet<i64> = existing.collect();
    ids.len() == existing.len() && ids.iter().all(|id| existing.contains(id))
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]
    use super::*;
    use crate::testutil::seeded_conn;

    /// 新建一组测试一级 + 二级分类，返回 (组 id, 二级 id)。
    fn insert_pair(conn: &rusqlite::Connection) -> (i64, i64) {
        let repo = CategoryRepo::new(conn);
        let gid = repo
            .insert_group(&CategoryGroup {
                book_id: crate::seed::DEFAULT_BOOK_ID,
                detail_type: 0,
                name: "测试组".into(),
                ..Default::default()
            })
            .unwrap();
        let cid = repo
            .insert_category(&Category {
                book_id: crate::seed::DEFAULT_BOOK_ID,
                detail_type: 0,
                group_id: gid,
                name: "测试类".into(),
                ..Default::default()
            })
            .unwrap();
        (gid, cid)
    }

    /// 分类页/记账页按「一级组所属账本」展示二级分类；导入数据若出现
    /// `categories.book_id` 与组不一致，解析必须仍能命中，否则界面看得到的
    /// 分类会被自动记账判成「未分类」。
    #[test]
    fn resolve_category_uses_group_book_not_category_book() {
        let conn = seeded_conn();
        let repo = CategoryRepo::new(&conn);
        let income_group = repo
            .list_groups(crate::seed::DEFAULT_BOOK_ID, 1)
            .unwrap()
            .into_iter()
            .find(|g| g.name == "收入")
            .unwrap();
        conn.execute(
            "INSERT INTO books(id, name, currency_id, month_start, theme, sort)
             VALUES (2, 'ztest', 0, 1, 1, 0)",
            [],
        )
        .unwrap();
        // 可见性以组为准：list_categories_by_group 不看 categories.book_id。
        let cid = repo
            .insert_category(&Category {
                book_id: 2,
                detail_type: 1,
                group_id: income_group.id,
                name: "跨账本红包".into(),
                ..Default::default()
            })
            .unwrap();
        assert!(repo
            .list_categories_by_group(income_group.id)
            .unwrap()
            .iter()
            .any(|c| c.id == cid));
        assert_eq!(
            repo.resolve_category(crate::seed::DEFAULT_BOOK_ID, 1, "跨账本红包", None)
                .unwrap(),
            CategoryMatch::One(repo.get_category(cid).unwrap())
        );
    }

    /// 导入的分类名可能带首尾空白（含全角空格）；界面看不出来，精确比较会漏。
    #[test]
    fn resolve_category_trims_name_whitespace() {
        let conn = seeded_conn();
        let repo = CategoryRepo::new(&conn);
        let income_group = repo
            .list_groups(crate::seed::DEFAULT_BOOK_ID, 1)
            .unwrap()
            .into_iter()
            .find(|g| g.name == "收入")
            .unwrap();
        for (name, query) in [
            ("空白红包 ", "空白红包"),
            ("\u{3000}空白红包二", "空白红包二"),
            ("\t空白红包三\n", "空白红包三"),
        ] {
            let cid = repo
                .insert_category(&Category {
                    book_id: crate::seed::DEFAULT_BOOK_ID,
                    detail_type: 1,
                    group_id: income_group.id,
                    name: name.into(),
                    ..Default::default()
                })
                .unwrap();
            assert_eq!(
                repo.resolve_category(crate::seed::DEFAULT_BOOK_ID, 1, query, None)
                    .unwrap(),
                CategoryMatch::One(repo.get_category(cid).unwrap()),
                "{name:?}"
            );
        }
    }

    /// 同名分类仍必须报歧义，不能取第一条（回归：不能为修 whitespace 放松成首条命中）。
    #[test]
    fn resolve_category_still_reports_duplicate_names_as_ambiguous() {
        let conn = seeded_conn();
        let repo = CategoryRepo::new(&conn);
        let mut groups = repo.list_groups(crate::seed::DEFAULT_BOOK_ID, 1).unwrap();
        let second = repo
            .insert_group(&CategoryGroup {
                book_id: crate::seed::DEFAULT_BOOK_ID,
                detail_type: 1,
                name: "收入二".into(),
                ..Default::default()
            })
            .unwrap();
        groups.push(repo.get_group(second).unwrap());
        for g in [groups[0].id, second] {
            repo.insert_category(&Category {
                book_id: crate::seed::DEFAULT_BOOK_ID,
                detail_type: 1,
                group_id: g,
                name: "双份红包".into(),
                ..Default::default()
            })
            .unwrap();
        }
        assert_eq!(
            repo.resolve_category(crate::seed::DEFAULT_BOOK_ID, 1, "双份红包", None)
                .unwrap(),
            CategoryMatch::Ambiguous
        );
    }

    #[test]
    fn group_soft_delete_list_restore() {
        let conn = seeded_conn();
        let (gid, cid) = insert_pair(&conn);
        let repo = CategoryRepo::new(&conn);
        // 级联软删：组与二级一起进回收站
        repo.soft_delete_group(gid).unwrap();
        assert_eq!(repo.list_deleted_groups(1).unwrap().len(), 1);
        assert_eq!(repo.list_deleted_categories(1).unwrap().len(), 1);
        // 恢复组不级联恢复二级（回收站四级独立）
        repo.restore_group(gid).unwrap();
        assert!(repo.list_deleted_groups(1).unwrap().is_empty());
        assert_eq!(repo.list_deleted_categories(1).unwrap().len(), 1);
        repo.restore_category(cid).unwrap();
        assert!(repo.list_deleted_categories(1).unwrap().is_empty());
    }

    #[test]
    fn purge_group_cascades_and_unlinks_details() {
        let conn = seeded_conn();
        let (gid, cid) = insert_pair(&conn);
        let repo = CategoryRepo::new(&conn);
        // 引用明细：group_id 与 category_id 都指向被删分类
        crate::repo::DetailRepo::new(&conn)
            .insert(&crate::repo::Detail {
                book_id: crate::seed::DEFAULT_BOOK_ID,
                detail_type: 0,
                time_ms: 1_000,
                amount_cents: 100,
                currency_id: 0,
                currency_rate_x1000: 1000,
                group_id: Some(gid),
                category_id: Some(cid),
                last_update_ms: 1_000,
                ..Default::default()
            })
            .unwrap();
        repo.purge_group(gid).unwrap();
        // 组与二级均物理删除；明细保留但引用置 NULL
        assert!(matches!(
            repo.get_group(gid),
            Err(StorageError::NotFound(_, "type_groups"))
        ));
        assert!(matches!(
            repo.get_category(cid),
            Err(StorageError::NotFound(_, "categories"))
        ));
        let d = crate::repo::DetailRepo::new(&conn)
            .list_by_range(crate::seed::DEFAULT_BOOK_ID, 0, 2_000)
            .unwrap();
        assert_eq!(d.len(), 1);
        assert_eq!(d[0].group_id, None);
        assert_eq!(d[0].category_id, None);
    }

    #[test]
    fn purge_category_unlinks_details() {
        let conn = seeded_conn();
        let (gid, cid) = insert_pair(&conn);
        let repo = CategoryRepo::new(&conn);
        crate::repo::DetailRepo::new(&conn)
            .insert(&crate::repo::Detail {
                book_id: crate::seed::DEFAULT_BOOK_ID,
                detail_type: 0,
                time_ms: 1_000,
                amount_cents: 100,
                currency_id: 0,
                currency_rate_x1000: 1000,
                group_id: Some(gid),
                category_id: Some(cid),
                last_update_ms: 1_000,
                ..Default::default()
            })
            .unwrap();
        repo.purge_category(cid).unwrap();
        assert!(matches!(
            repo.get_category(cid),
            Err(StorageError::NotFound(_, "categories"))
        ));
        // 组仍在（软删态亦可查）
        assert!(repo.get_group(gid).is_ok());
        let d = crate::repo::DetailRepo::new(&conn)
            .list_by_range(crate::seed::DEFAULT_BOOK_ID, 0, 2_000)
            .unwrap();
        assert_eq!(d[0].category_id, None);
        assert_eq!(d[0].group_id, Some(gid));
    }

    /// ADR-0062：彻底删除一级分类时，绑定该组/其子分类的预算全部删除；
    /// kind=0 与兄弟分类的预算保留。
    #[test]
    fn purge_group_deletes_bound_budgets() {
        use crate::repo::budget::{Budget, BudgetRepo};
        let conn = seeded_conn();
        // 必须在事务开始前开 FK，否则漏删预算不会失败，测试失去意义。
        conn.execute_batch("PRAGMA foreign_keys = ON;").unwrap();
        let (gid, cid) = insert_pair(&conn);
        let (_sib_gid, sib_cid) = insert_pair(&conn);
        let repo = BudgetRepo::new(&conn);
        let mk = |kind: i32, g: Option<i64>, c: Option<i64>, month: &str, deleted: bool| Budget {
            book_id: crate::seed::DEFAULT_BOOK_ID,
            month: month.into(),
            kind,
            limit_cents: 1_000,
            class_group_id: g,
            class_category_id: c,
            deleted,
            ..Default::default()
        };
        let group_budget = repo
            .insert_budget(&mk(1, Some(gid), None, "2026-01", false))
            .unwrap();
        let child_budget = repo
            .insert_budget(&mk(2, None, Some(cid), "2026-02", false))
            .unwrap();
        let recycled = repo
            .insert_budget(&mk(2, None, Some(cid), "2026-03", true))
            .unwrap();
        let total_budget = repo
            .insert_budget(&mk(0, None, None, "2026-01", false))
            .unwrap();
        let sibling_budget = repo
            .insert_budget(&mk(2, None, Some(sib_cid), "2026-01", false))
            .unwrap();

        CategoryRepo::new(&conn).purge_group(gid).unwrap();

        let exists = |id: i64| -> i64 {
            conn.query_row("SELECT COUNT(*) FROM budgets WHERE id = ?1", [id], |r| {
                r.get(0)
            })
            .unwrap()
        };
        for id in [group_budget, child_budget, recycled] {
            assert_eq!(exists(id), 0, "绑定该组/子分类的预算应删除（含回收站）");
        }
        for id in [total_budget, sibling_budget] {
            assert_eq!(exists(id), 1, "kind=0 与兄弟分类预算必须保留");
        }
        let mut fk = conn.prepare("PRAGMA foreign_key_check").unwrap();
        assert_eq!(fk.query_map([], |_| Ok(())).unwrap().count(), 0);
    }

    /// ADR-0062：彻底删除二级分类时只删绑定该分类的预算，组预算/其他分类保留。
    #[test]
    fn purge_category_deletes_bound_budgets() {
        use crate::repo::budget::{Budget, BudgetRepo};
        let conn = seeded_conn();
        conn.execute_batch("PRAGMA foreign_keys = ON;").unwrap();
        let (gid, cid) = insert_pair(&conn);
        let (_sib_gid, sib_cid) = insert_pair(&conn);
        let repo = BudgetRepo::new(&conn);
        let mk = |kind: i32, g: Option<i64>, c: Option<i64>| Budget {
            book_id: crate::seed::DEFAULT_BOOK_ID,
            month: "2026-01".into(),
            kind,
            limit_cents: 1_000,
            class_group_id: g,
            class_category_id: c,
            ..Default::default()
        };
        let cat_budget = repo.insert_budget(&mk(2, None, Some(cid))).unwrap();
        let other_month = repo
            .insert_budget(&Budget {
                month: "2026-02".into(),
                ..mk(2, None, Some(cid))
            })
            .unwrap();
        let recycled = repo
            .insert_budget(&Budget {
                deleted: true,
                ..mk(2, None, Some(cid))
            })
            .unwrap();
        let group_budget = repo.insert_budget(&mk(1, Some(gid), None)).unwrap();
        let total_budget = repo.insert_budget(&mk(0, None, None)).unwrap();
        let sibling_budget = repo.insert_budget(&mk(2, None, Some(sib_cid))).unwrap();

        CategoryRepo::new(&conn).purge_category(cid).unwrap();

        let exists = |id: i64| -> i64 {
            conn.query_row("SELECT COUNT(*) FROM budgets WHERE id = ?1", [id], |r| {
                r.get(0)
            })
            .unwrap()
        };
        for id in [cat_budget, other_month, recycled] {
            assert_eq!(exists(id), 0, "绑定该二级分类的预算应删除（含跨月/回收站）");
        }
        for id in [group_budget, total_budget, sibling_budget] {
            assert_eq!(exists(id), 1, "其他预算必须保留");
        }
        let mut fk = conn.prepare("PRAGMA foreign_key_check").unwrap();
        assert_eq!(fk.query_map([], |_| Ok(())).unwrap().count(), 0);
    }

    /// R1b 审 B4a：一级分类彻底删除在最后一步失败时应整体回滚。
    ///
    /// 回归：`purge_group` 现用外围事务包住删预算/解绑明细/删二级/删一级；
    /// 注入失败后分类与明细引用保持原样，`foreign_key_check` 为空。
    #[test]
    fn r1b_b4a_group_purge_is_atomic_on_failure() {
        let conn = seeded_conn();
        let (gid, cid) = insert_pair(&conn);
        let repo = CategoryRepo::new(&conn);
        let did = crate::repo::DetailRepo::new(&conn)
            .insert(&crate::repo::Detail {
                book_id: crate::seed::DEFAULT_BOOK_ID,
                detail_type: 0,
                time_ms: 1_000,
                amount_cents: 100,
                currency_id: 0,
                currency_rate_x1000: 1000,
                group_id: Some(gid),
                category_id: Some(cid),
                last_update_ms: 1_000,
                ..Default::default()
            })
            .unwrap();
        conn.execute_batch(
            "CREATE TRIGGER r1b_b4a_block_group_delete
             BEFORE DELETE ON type_groups
             BEGIN SELECT RAISE(ABORT, 'r1b_b4a injected'); END;",
        )
        .unwrap();
        assert!(repo.purge_group(gid).is_err(), "注入失败应向上返回错误");
        let fk_violations: i64 = conn
            .prepare("PRAGMA foreign_key_check")
            .unwrap()
            .query_map([], |_| Ok(()))
            .unwrap()
            .count() as i64;
        let detail = crate::repo::DetailRepo::new(&conn).get(did).unwrap();
        let mut leaked = Vec::new();
        if repo.get_group(gid).is_err() {
            leaked.push("一级分类被删除".to_string());
        }
        if repo.get_category(cid).is_err() {
            leaked.push("二级分类被删除".to_string());
        }
        if detail.group_id != Some(gid) {
            leaked.push(format!("明细 group_id 已解绑：{:?}", detail.group_id));
        }
        if detail.category_id != Some(cid) {
            leaked.push(format!("明细 category_id 已解绑：{:?}", detail.category_id));
        }
        if fk_violations != 0 {
            leaked.push(format!("外键检查非空：{fk_violations}"));
        }
        conn.execute_batch("DROP TRIGGER r1b_b4a_block_group_delete")
            .unwrap();
        assert!(leaked.is_empty(), "B4a 组 purge 反例：{leaked:#?}");
    }

    /// R1b 审 B4a 反例：二级分类彻底删除在最后一步失败时应整体回滚。
    #[test]
    fn r1b_b4a_category_purge_is_atomic_on_failure() {
        let conn = seeded_conn();
        let (_gid, cid) = insert_pair(&conn);
        let repo = CategoryRepo::new(&conn);
        let did = crate::repo::DetailRepo::new(&conn)
            .insert(&crate::repo::Detail {
                book_id: crate::seed::DEFAULT_BOOK_ID,
                detail_type: 0,
                time_ms: 1_000,
                amount_cents: 100,
                currency_id: 0,
                currency_rate_x1000: 1000,
                category_id: Some(cid),
                last_update_ms: 1_000,
                ..Default::default()
            })
            .unwrap();
        conn.execute_batch(
            "CREATE TRIGGER r1b_b4a_block_category_delete
             BEFORE DELETE ON categories
             BEGIN SELECT RAISE(ABORT, 'r1b_b4a injected'); END;",
        )
        .unwrap();
        assert!(repo.purge_category(cid).is_err(), "注入失败应向上返回错误");
        let fk_violations: i64 = conn
            .prepare("PRAGMA foreign_key_check")
            .unwrap()
            .query_map([], |_| Ok(()))
            .unwrap()
            .count() as i64;
        let detail = crate::repo::DetailRepo::new(&conn).get(did).unwrap();
        let mut leaked = Vec::new();
        if repo.get_category(cid).is_err() {
            leaked.push("二级分类被删除".to_string());
        }
        if detail.category_id != Some(cid) {
            leaked.push(format!("明细 category_id 已解绑：{:?}", detail.category_id));
        }
        if fk_violations != 0 {
            leaked.push(format!("外键检查非空：{fk_violations}"));
        }
        conn.execute_batch("DROP TRIGGER r1b_b4a_block_category_delete")
            .unwrap();
        assert!(leaked.is_empty(), "B4a 分类 purge 反例：{leaked:#?}");
    }

    /// 在指定组内插一条二级分类（合成数据；`sort`/`common_sort` 同值）。
    fn add_category(conn: &Connection, group_id: i64, name: &str) -> i64 {
        CategoryRepo::new(conn)
            .insert_category(&Category {
                book_id: crate::seed::DEFAULT_BOOK_ID,
                detail_type: 0,
                group_id,
                name: name.into(),
                ..Default::default()
            })
            .unwrap()
    }

    /// ADR-0072：组内合法重排后顺序按目标排列，`sort`/`common_sort` 同步重编号，
    /// 使用次数与组外分类不受影响。
    #[test]
    fn reorder_categories_renumbers_within_group() {
        let conn = seeded_conn();
        let repo = CategoryRepo::new(&conn);
        let (gid, first) = insert_pair(&conn);
        let second = add_category(&conn, gid, "乙");
        let third = add_category(&conn, gid, "丙");
        let (_other_gid, other) = insert_pair(&conn);
        conn.execute("UPDATE categories SET use_count = 7 WHERE id = ?1", [first])
            .unwrap();

        repo.reorder_categories(&[third, second, first]).unwrap();

        let order: Vec<i64> = repo
            .list_categories_by_group(gid)
            .unwrap()
            .iter()
            .map(|c| c.id)
            .collect();
        assert_eq!(order, vec![third, second, first]);
        for (pos, id) in [third, second, first].iter().enumerate() {
            let row = repo.get_category(*id).unwrap();
            assert_eq!(row.sort, pos as i64);
            assert_eq!(row.common_sort, pos as i64);
        }
        assert_eq!(repo.get_category(first).unwrap().use_count, 7);
        let untouched = repo.get_category(other).unwrap();
        assert_eq!((untouched.sort, untouched.common_sort), (0, 0));
    }

    /// 跨组 id 必须整批拒绝，且两组顺序都保持原样。
    #[test]
    fn reorder_categories_rejects_cross_group_without_writing() {
        let conn = seeded_conn();
        let repo = CategoryRepo::new(&conn);
        let (gid_a, cat_a) = insert_pair(&conn);
        let (gid_b, cat_b) = insert_pair(&conn);

        let err = repo.reorder_categories(&[cat_a, cat_b]).unwrap_err();
        assert!(matches!(err, StorageError::Invalid(ref m) if m.contains("同一一级分类")));
        assert_eq!(repo.list_categories_by_group(gid_a).unwrap()[0].id, cat_a);
        assert_eq!(repo.list_categories_by_group(gid_b).unwrap()[0].id, cat_b);
    }

    /// 含软删 id 的批次整批拒绝（回收站里的分类不能参与排序）。
    #[test]
    fn reorder_categories_rejects_soft_deleted_id() {
        let conn = seeded_conn();
        let repo = CategoryRepo::new(&conn);
        let (gid, alive) = insert_pair(&conn);
        let deleted = add_category(&conn, gid, "已删");
        repo.soft_delete_category(deleted).unwrap();

        let err = repo.reorder_categories(&[alive, deleted]).unwrap_err();
        assert!(matches!(err, StorageError::Invalid(ref m) if m.contains("已删除二级分类")));
        assert_eq!(repo.list_categories_by_group(gid).unwrap()[0].id, alive);
    }

    /// 重复 id 整批拒绝。
    #[test]
    fn reorder_categories_rejects_duplicate_ids() {
        let conn = seeded_conn();
        let repo = CategoryRepo::new(&conn);
        let (_gid, cat) = insert_pair(&conn);
        let err = repo.reorder_categories(&[cat, cat]).unwrap_err();
        assert!(matches!(err, StorageError::Invalid(ref m) if m.contains("id 重复")));
    }

    /// 少传（不覆盖全组）整批拒绝，避免未传分类与目标顺序交错。
    #[test]
    fn reorder_categories_rejects_incomplete_batch() {
        let conn = seeded_conn();
        let repo = CategoryRepo::new(&conn);
        let (gid, first) = insert_pair(&conn);
        let _second = add_category(&conn, gid, "乙");
        let err = repo.reorder_categories(&[first]).unwrap_err();
        assert!(matches!(err, StorageError::Invalid(ref m) if m.contains("必须覆盖")));
    }

    /// ADR-0072：一级组在 `book_id + detail_type` 内整批重排并重编号 0..N。
    #[test]
    fn reorder_groups_renumbers_within_book_type() {
        let conn = seeded_conn();
        let repo = CategoryRepo::new(&conn);
        let mut ids: Vec<i64> = repo
            .list_groups(crate::seed::DEFAULT_BOOK_ID, 0)
            .unwrap()
            .iter()
            .map(|g| g.id)
            .collect();
        assert!(ids.len() > 1);
        ids.reverse();

        repo.reorder_groups(&ids).unwrap();

        let groups = repo.list_groups(crate::seed::DEFAULT_BOOK_ID, 0).unwrap();
        assert_eq!(groups.iter().map(|g| g.id).collect::<Vec<_>>(), ids);
        for (pos, g) in groups.iter().enumerate() {
            assert_eq!(g.sort, pos as i64);
        }
    }

    /// 跨账单类型的一批 id 整批拒绝（一级组只在同一 `book_id + detail_type` 内重排）。
    #[test]
    fn reorder_groups_rejects_cross_type() {
        let conn = seeded_conn();
        let repo = CategoryRepo::new(&conn);
        let expense = repo.list_groups(crate::seed::DEFAULT_BOOK_ID, 0).unwrap()[0].id;
        let income = repo.list_groups(crate::seed::DEFAULT_BOOK_ID, 1).unwrap()[0].id;
        let err = repo.reorder_groups(&[expense, income]).unwrap_err();
        assert!(matches!(err, StorageError::Invalid(ref m) if m.contains("同一账本/账单类型")));
    }

    /// 软删一级组或重复 id 的批次拒绝（含组时其余组顺序不变）。
    #[test]
    fn reorder_groups_rejects_soft_deleted_and_duplicate() {
        let conn = seeded_conn();
        let repo = CategoryRepo::new(&conn);
        let mut ids: Vec<i64> = repo
            .list_groups(crate::seed::DEFAULT_BOOK_ID, 0)
            .unwrap()
            .iter()
            .map(|g| g.id)
            .collect();
        let before: Vec<i64> = ids.clone();
        let deleted = ids[0];
        repo.soft_delete_group(deleted).unwrap();
        let err = repo.reorder_groups(&ids).unwrap_err();
        assert!(matches!(err, StorageError::Invalid(ref m) if m.contains("已删除一级分类")));
        assert_eq!(
            repo.list_groups(crate::seed::DEFAULT_BOOK_ID, 0)
                .unwrap()
                .iter()
                .map(|g| g.id)
                .collect::<Vec<_>>(),
            before[1..].to_vec()
        );
        // 重复 id
        ids.remove(0);
        let dup = vec![ids[0], ids[0]];
        let err = repo.reorder_groups(&dup).unwrap_err();
        assert!(matches!(err, StorageError::Invalid(ref m) if m.contains("id 重复")));
    }

    #[test]
    fn soft_delete_group_nests_inside_outer_transaction() {
        let conn = seeded_conn();
        let gid = CategoryRepo::new(&conn)
            .list_groups(crate::seed::DEFAULT_BOOK_ID, 0)
            .unwrap()[0]
            .id;
        let tx = conn.unchecked_transaction().unwrap();
        CategoryRepo::new(&tx).soft_delete_group(gid).unwrap();
        tx.commit().unwrap();
        assert!(CategoryRepo::new(&conn).get_group(gid).unwrap().deleted);
    }

    #[test]
    fn resolve_category_scope_matches_contract() {
        let conn = seeded_conn();
        let repo = CategoryRepo::new(&conn);
        let gid = repo.list_groups(crate::seed::DEFAULT_BOOK_ID, 0).unwrap()[0].id;
        let group = repo.get_group(gid).unwrap();
        let group_scope = resolve_category_scope(CATEGORY_CHECK_NODE_GROUP, 1, 0, None).unwrap();
        assert_eq!(group_scope.scope_book_id, 1);
        assert_eq!(group_scope.effective_detail_type, 0);
        assert!(!group_scope.parent_exists);
        assert!(!group_scope.parent_deleted);

        let live_scope =
            resolve_category_scope(CATEGORY_CHECK_NODE_CATEGORY, 99, 3, Some(&group)).unwrap();
        assert_eq!(live_scope.scope_book_id, group.book_id);
        assert_eq!(live_scope.effective_detail_type, group.detail_type);
        assert_eq!(live_scope.stored_book_id, 99);
        assert_eq!(live_scope.stored_detail_type, 3);
        assert!(live_scope.parent_exists);
        assert!(!live_scope.parent_deleted);

        let mut deleted_group = group.clone();
        deleted_group.deleted = true;
        let deleted_scope =
            resolve_category_scope(CATEGORY_CHECK_NODE_CATEGORY, 1, 0, Some(&deleted_group))
                .unwrap();
        assert_eq!(deleted_scope.scope_book_id, group.book_id);
        assert!(deleted_scope.parent_exists);
        assert!(deleted_scope.parent_deleted);

        let orphan_scope =
            resolve_category_scope(CATEGORY_CHECK_NODE_CATEGORY, 7, 2, None).unwrap();
        assert_eq!(orphan_scope.scope_book_id, 7);
        assert_eq!(orphan_scope.effective_detail_type, 2);
        assert!(!orphan_scope.parent_exists);
        assert!(!orphan_scope.parent_deleted);
        assert!(resolve_category_scope(9, 1, 0, None).is_err());
    }

    #[test]
    fn inspect_check_clean_seeded_book_has_no_issue_nodes() {
        let conn = seeded_conn();
        let report = CategoryRepo::new(&conn).inspect_check(1, true).unwrap();
        assert_eq!(report.scope_book_id, 1);
        assert!(report.scope_writable);
        assert!(report.nodes.is_empty(), "{:?}", report.nodes);
    }

    #[test]
    fn inspect_check_used_detail_count_and_sample_children() {
        let conn = seeded_conn();
        let repo = CategoryRepo::new(&conn);
        let g1 = repo
            .insert_group(&CategoryGroup {
                book_id: 1,
                detail_type: 0,
                name: "重名组".into(),
                ..Default::default()
            })
            .unwrap();
        let g2 = repo
            .insert_group(&CategoryGroup {
                book_id: 1,
                detail_type: 0,
                name: "重名组".into(),
                ..Default::default()
            })
            .unwrap();
        let add_category = |group_id: i64, name: &str, deleted: bool| {
            repo.insert_category(&Category {
                book_id: 1,
                detail_type: 0,
                group_id,
                name: name.into(),
                deleted,
                ..Default::default()
            })
            .unwrap()
        };
        let c1 = add_category(g1, "子一", false);
        let c2 = add_category(g1, "子二", false);
        let _c3 = add_category(g1, "子三", false);
        let c4 = add_category(g1, "子四", false);
        let c_deleted = add_category(g1, "已删子", true);

        // 跨组重名二级分类：分别验证按分类 id 的明细引用计数。
        let dg1 = repo
            .insert_group(&CategoryGroup {
                book_id: 1,
                detail_type: 0,
                name: "分类组甲".into(),
                ..Default::default()
            })
            .unwrap();
        let dg2 = repo
            .insert_group(&CategoryGroup {
                book_id: 1,
                detail_type: 0,
                name: "分类组乙".into(),
                ..Default::default()
            })
            .unwrap();
        let dup1 = add_category(dg1, "重名类", false);
        let _dup2 = add_category(dg2, "重名类", false);

        let add_detail = |category_id: i64, deleted: bool| {
            crate::repo::DetailRepo::new(&conn)
                .insert(&crate::repo::Detail {
                    book_id: 1,
                    detail_type: 0,
                    time_ms: 1_000,
                    amount_cents: 100,
                    currency_id: 0,
                    currency_rate_x1000: 1000,
                    category_id: Some(category_id),
                    deleted,
                    last_update_ms: 1_000,
                    ..Default::default()
                })
                .unwrap();
        };
        add_detail(c1, false);
        add_detail(c1, false);
        add_detail(c1, true); // 已软删明细不计入
        add_detail(c2, false);
        add_detail(c4, false);
        add_detail(c_deleted, false); // 非 live 子分类不计入组合计
        for _ in 0..5 {
            add_detail(dup1, false);
        }

        let report = repo.inspect_check(1, true).unwrap();
        let node = |kind: i64, id: i64| {
            report
                .nodes
                .iter()
                .find(|n| n.node_kind == kind && n.id == id)
                .unwrap()
        };
        let n_g1 = node(CATEGORY_CHECK_NODE_GROUP, g1);
        assert_eq!(n_g1.descendant_live_count, 4);
        assert_eq!(n_g1.used_detail_count, 2 + 1 + 1);
        assert_eq!(n_g1.sample_children, vec!["子一", "子二", "子三"]);
        let n_g2 = node(CATEGORY_CHECK_NODE_GROUP, g2);
        assert_eq!(n_g2.used_detail_count, 0);
        assert!(n_g2.sample_children.is_empty());
        let n_dup1 = node(CATEGORY_CHECK_NODE_CATEGORY, dup1);
        assert_eq!(n_dup1.used_detail_count, 5);
        assert!(n_dup1.sample_children.is_empty());
    }

    #[test]
    fn inspect_check_read_snapshot_isolated_from_concurrent_writer() {
        let dir = std::env::temp_dir().join(format!(
            "rstar-cat-snapshot-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_nanos())
                .unwrap_or(0)
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("ledger.db");
        let conn = crate::open_new(&path).unwrap();
        crate::seed::seed_default_data(&conn).unwrap();
        let gid = CategoryRepo::new(&conn)
            .insert_group(&CategoryGroup {
                book_id: 1,
                detail_type: 0,
                name: "并发组".into(),
                ..Default::default()
            })
            .unwrap();
        CategoryRepo::new(&conn)
            .insert_category(&Category {
                book_id: 1,
                detail_type: 0,
                group_id: gid,
                name: "重名项".into(),
                ..Default::default()
            })
            .unwrap();
        let writer_path = path.clone();
        CATEGORY_INSPECT_TEST_HOOK.with(|slot| {
            *slot.borrow_mut() = Some(Box::new(move || {
                let writer = crate::open(&writer_path).unwrap();
                CategoryRepo::new(&writer)
                    .insert_category(&Category {
                        book_id: 1,
                        detail_type: 0,
                        group_id: gid,
                        name: "重名项".into(),
                        ..Default::default()
                    })
                    .unwrap();
            }));
        });
        let report = CategoryRepo::new(&conn).inspect_check(1, true).unwrap();
        assert!(
            report.nodes.is_empty(),
            "单读快照不得看到钩子中提交的新重名: {:?}",
            report.nodes
        );
        // 钩子内提交的写入已落盘，下一次检查能看到重名问题。
        let after = CategoryRepo::new(&conn).inspect_check(1, true).unwrap();
        assert_eq!(after.nodes.len(), 2, "{:?}", after.nodes);
        assert!(after
            .nodes
            .iter()
            .all(|n| n.issues == vec![CATEGORY_ISSUE_DUP_CATEGORY]));
        drop(conn);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
