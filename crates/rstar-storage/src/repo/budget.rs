//! 预算仓储：分组（BudgetGroupEntity）+ 月度预算（BudgetEntity）+ 周期预算项（BudgetItemEntity）。

use rusqlite::types::Value;
use rusqlite::{params_from_iter, Connection};

use crate::repo::{map_no_row, not_found};
use crate::StorageError;

/// 预算分组。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct BudgetGroup {
    /// 主键；插入时忽略
    pub id: i64,
    /// 所属账本
    pub book_id: i64,
    /// 名称
    pub name: String,
    /// 排序
    pub sort: i64,
    /// 软删标记
    pub deleted: bool,
}

/// 月度预算（原 BudgetEntity：某月总额或分类限额；`month` 为 "yyyy-MM" 文本，对齐原 App）。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Budget {
    /// 主键；插入时忽略
    pub id: i64,
    /// 所属账本
    pub book_id: i64,
    /// 预算月份 "yyyy-MM"
    pub month: String,
    /// 预算类型（0总额/1一级分类/2二级分类）
    pub kind: i32,
    /// 限额（分）
    pub limit_cents: i64,
    /// 类型为 1 时关联的一级分类
    pub class_group_id: Option<i64>,
    /// 类型为 2 时关联的二级分类
    pub class_category_id: Option<i64>,
    /// 排序
    pub sort: i64,
    /// 软删标记
    pub deleted: bool,
}

/// 周期预算项（原 BudgetItemEntity：带起止与结转的预算定义）。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct BudgetItem {
    /// 主键；插入时忽略
    pub id: i64,
    /// 所属账本
    pub book_id: i64,
    /// 所属分组
    pub group_id: Option<i64>,
    /// 名称
    pub name: String,
    /// 图标
    pub icon: Option<String>,
    /// 预算额（分）
    pub amount_cents: i64,
    /// 账单类型
    pub detail_type: i32,
    /// 起始时间（毫秒）
    pub start_ms: Option<i64>,
    /// 结束时间（毫秒）
    pub end_ms: Option<i64>,
    /// 是否周期重复
    pub is_repeat: bool,
    /// 周期类型（原 type：0月/1年/2周/3日；4=自定义 N 天）
    pub period_type: i32,
    /// 自定义周期天数（period_type=4）
    pub period_num: i32,
    /// 五维范围 JSON（v7；空 = 不限）
    pub scope_json: Option<String>,
    /// 排序（v7；修复 list_items_by_book ORDER BY sort）
    pub sort: i64,
    /// 是否结转
    pub is_carry_over: bool,
    /// 下次结转时间（毫秒）
    pub next_carry_over_ms: Option<i64>,
    /// 结转金额（分）
    pub carry_over_cents: i64,
    /// 预算转出（正 = 转出，负 = 转入；v6）
    pub transfer_amount_cents: i64,
    /// 转账有效期（毫秒）
    pub transfer_valid_ms: Option<i64>,
    /// 是否在首页显示
    pub show_home: bool,
    /// 是否默认预算项
    pub is_default: bool,
    /// 软删标记
    pub deleted: bool,
}

/// 周期预算的三维范围（v12）。维度内 OR、维度间 AND；空 = 不限。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct BudgetScope {
    /// 一级分类（含其下二级分类）
    pub groups: Vec<i64>,
    /// 二级分类
    pub categories: Vec<i64>,
    /// 出账账户
    pub accounts: Vec<i64>,
}

impl BudgetScope {
    /// 解析 `scope_json`；空/`NULL` = 不限。只读 `groups/categories/accounts` 三维，旧键忽略。
    pub fn parse(scope_json: Option<&str>) -> Result<Self, StorageError> {
        let Some(text) = scope_json.map(str::trim).filter(|s| !s.is_empty()) else {
            return Ok(Self::default());
        };
        Ok(Self {
            groups: json_ids(text, "groups")?,
            categories: json_ids(text, "categories")?,
            accounts: json_ids(text, "accounts")?,
        })
    }

    /// 是否所有维度都为空（= 不限）。
    pub fn is_empty(&self) -> bool {
        self.groups.is_empty() && self.categories.is_empty() && self.accounts.is_empty()
    }

    /// 规范 JSON（仅三维；空范围返回 `None`，按现有口径写 `NULL`）。
    pub fn to_scope_json(&self) -> Option<String> {
        if self.is_empty() {
            return None;
        }
        Some(format!(
            "{{\"groups\":{},\"categories\":{},\"accounts\":{}}}",
            id_array_json(&self.groups),
            id_array_json(&self.categories),
            id_array_json(&self.accounts),
        ))
    }
}

fn id_array_json(ids: &[i64]) -> String {
    let body = ids
        .iter()
        .map(|v| v.to_string())
        .collect::<Vec<_>>()
        .join(",");
    format!("[{body}]")
}

/// 在对象文本内提取 `"key":[1,2]` 的整数数组；缺失键 = 空数组。
fn json_ids(text: &str, key: &str) -> Result<Vec<i64>, StorageError> {
    let pat = format!("\"{key}\"");
    let Some(start) = text.find(&pat) else {
        return Ok(Vec::new());
    };
    let rest = text[start + pat.len()..].trim_start();
    let rest = rest
        .strip_prefix(':')
        .ok_or_else(|| StorageError::Invalid(format!("预算范围 {key} 缺少冒号")))?;
    let rest = rest.trim_start();
    let rest = rest
        .strip_prefix('[')
        .ok_or_else(|| StorageError::Invalid(format!("预算范围 {key} 必须是数组")))?;
    let Some(end) = rest.find(']') else {
        return Err(StorageError::Invalid(format!("预算范围 {key} 缺少 ]")));
    };
    let body = &rest[..end];
    let mut out = Vec::new();
    for part in body.split(',') {
        let part = part.trim();
        if part.is_empty() {
            continue;
        }
        let id = part
            .parse::<i64>()
            .map_err(|_| StorageError::Invalid(format!("预算范围 {key} 含非法 id: {part}")))?;
        if id <= 0 {
            return Err(StorageError::Invalid(format!(
                "预算范围 {key} 的 id 必须 > 0"
            )));
        }
        if !out.contains(&id) {
            out.push(id);
        }
    }
    Ok(out)
}

/// 预算区间统计（分）。
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct BudgetStats {
    /// 支出（沿用预算口径：报销/待报销/pre 不计）
    pub expense_cents: i64,
    /// 收入
    pub income_cents: i64,
    /// 结余 = 收入 − 支出
    pub balance_cents: i64,
    /// 命中明细数
    pub detail_count: i64,
}

/// 预算仓储。
pub struct BudgetRepo<'a> {
    conn: &'a Connection,
}

impl<'a> BudgetRepo<'a> {
    /// 基于连接构造。
    pub fn new(conn: &'a Connection) -> Self {
        Self { conn }
    }

    fn map_group(row: &rusqlite::Row) -> rusqlite::Result<BudgetGroup> {
        Ok(BudgetGroup {
            id: row.get("id")?,
            book_id: row.get("book_id")?,
            name: row.get("name")?,
            sort: row.get("sort")?,
            deleted: row.get("deleted")?,
        })
    }

    fn map_budget(row: &rusqlite::Row) -> rusqlite::Result<Budget> {
        Ok(Budget {
            id: row.get("id")?,
            book_id: row.get("book_id")?,
            month: row.get("month")?,
            kind: row.get("type")?,
            limit_cents: row.get("limit_cents")?,
            class_group_id: row.get("class_group_id")?,
            class_category_id: row.get("class_category_id")?,
            sort: row.get("sort")?,
            deleted: row.get("deleted")?,
        })
    }

    fn map_item(row: &rusqlite::Row) -> rusqlite::Result<BudgetItem> {
        Ok(BudgetItem {
            id: row.get("id")?,
            book_id: row.get("book_id")?,
            group_id: row.get("group_id")?,
            name: row.get("name")?,
            icon: row.get("icon")?,
            amount_cents: row.get("amount_cents")?,
            detail_type: row.get("detail_type")?,
            start_ms: row.get("start_ms")?,
            end_ms: row.get("end_ms")?,
            is_repeat: row.get("is_repeat")?,
            period_type: row.get("period_type")?,
            period_num: row.get("period_num")?,
            scope_json: row.get("scope_json")?,
            sort: row.get("sort")?,
            is_carry_over: row.get("is_carry_over")?,
            next_carry_over_ms: row.get("next_carry_over_ms")?,
            carry_over_cents: row.get("carry_over_cents")?,
            transfer_amount_cents: row.get("transfer_amount_cents")?,
            transfer_valid_ms: row.get("transfer_valid_ms")?,
            show_home: row.get("show_home")?,
            is_default: row.get("is_default")?,
            deleted: row.get("deleted")?,
        })
    }

    /// 插入预算分组，返回新 id。
    pub fn insert_group(&self, g: &BudgetGroup) -> Result<i64, StorageError> {
        self.conn.execute(
            "INSERT INTO budget_groups(book_id, name, sort, deleted) VALUES (?1, ?2, ?3, ?4)",
            rusqlite::params![g.book_id, g.name, g.sort, g.deleted],
        )?;
        Ok(self.conn.last_insert_rowid())
    }

    /// 插入月度预算，返回新 id。
    pub fn insert_budget(&self, b: &Budget) -> Result<i64, StorageError> {
        self.conn.execute(
            "INSERT INTO budgets(book_id, month, type, limit_cents, class_group_id,
                 class_category_id, sort, deleted)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
            rusqlite::params![
                b.book_id,
                b.month,
                b.kind,
                b.limit_cents,
                b.class_group_id,
                b.class_category_id,
                b.sort,
                b.deleted
            ],
        )?;
        Ok(self.conn.last_insert_rowid())
    }

    /// 插入周期预算项，返回新 id。
    pub fn insert_item(&self, i: &BudgetItem) -> Result<i64, StorageError> {
        self.conn.execute(
            "INSERT INTO budget_items(book_id, group_id, name, icon, amount_cents, detail_type,
                 start_ms, end_ms, is_repeat, period_type, period_num, scope_json, sort,
                 is_carry_over, next_carry_over_ms, carry_over_cents, transfer_amount_cents,
                 transfer_valid_ms, show_home, is_default, deleted)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16,
                     ?17, ?18, ?19, ?20, ?21)",
            rusqlite::params![
                i.book_id,
                i.group_id,
                i.name,
                i.icon,
                i.amount_cents,
                i.detail_type,
                i.start_ms,
                i.end_ms,
                i.is_repeat,
                i.period_type,
                i.period_num,
                i.scope_json,
                i.sort,
                i.is_carry_over,
                i.next_carry_over_ms,
                i.carry_over_cents,
                i.transfer_amount_cents,
                i.transfer_valid_ms,
                i.show_home,
                i.is_default,
                i.deleted
            ],
        )?;
        Ok(self.conn.last_insert_rowid())
    }

    /// 更新月度预算。
    pub fn update_budget(&self, b: &Budget) -> Result<(), StorageError> {
        let n = self.conn.execute(
            "UPDATE budgets SET book_id = ?1, month = ?2, type = ?3, limit_cents = ?4,
             class_group_id = ?5, class_category_id = ?6, sort = ?7, deleted = ?8 WHERE id = ?9",
            rusqlite::params![
                b.book_id,
                b.month,
                b.kind,
                b.limit_cents,
                b.class_group_id,
                b.class_category_id,
                b.sort,
                b.deleted,
                b.id
            ],
        )?;
        if n == 0 {
            return Err(not_found(b.id, "budgets"));
        }
        Ok(())
    }

    /// 更新周期预算项。
    pub fn update_item(&self, i: &BudgetItem) -> Result<(), StorageError> {
        let n = self.conn.execute(
            "UPDATE budget_items SET book_id = ?1, group_id = ?2, name = ?3, icon = ?4,
             amount_cents = ?5, detail_type = ?6, start_ms = ?7, end_ms = ?8, is_repeat = ?9,
             period_type = ?10, period_num = ?11, scope_json = ?12, sort = ?13,
             is_carry_over = ?14, next_carry_over_ms = ?15, carry_over_cents = ?16,
             transfer_amount_cents = ?17, transfer_valid_ms = ?18, show_home = ?19,
             is_default = ?20, deleted = ?21 WHERE id = ?22",
            rusqlite::params![
                i.book_id,
                i.group_id,
                i.name,
                i.icon,
                i.amount_cents,
                i.detail_type,
                i.start_ms,
                i.end_ms,
                i.is_repeat,
                i.period_type,
                i.period_num,
                i.scope_json,
                i.sort,
                i.is_carry_over,
                i.next_carry_over_ms,
                i.carry_over_cents,
                i.transfer_amount_cents,
                i.transfer_valid_ms,
                i.show_home,
                i.is_default,
                i.deleted,
                i.id
            ],
        )?;
        if n == 0 {
            return Err(not_found(i.id, "budget_items"));
        }
        Ok(())
    }

    /// 软删预算分组。
    pub fn soft_delete_group(&self, id: i64) -> Result<(), StorageError> {
        let n = self
            .conn
            .execute("UPDATE budget_groups SET deleted = 1 WHERE id = ?1", [id])?;
        if n == 0 {
            return Err(not_found(id, "budget_groups"));
        }
        Ok(())
    }

    /// 软删月度预算。
    pub fn soft_delete_budget(&self, id: i64) -> Result<(), StorageError> {
        let n = self
            .conn
            .execute("UPDATE budgets SET deleted = 1 WHERE id = ?1", [id])?;
        if n == 0 {
            return Err(not_found(id, "budgets"));
        }
        Ok(())
    }

    /// 软删周期预算项。
    pub fn soft_delete_item(&self, id: i64) -> Result<(), StorageError> {
        let n = self
            .conn
            .execute("UPDATE budget_items SET deleted = 1 WHERE id = ?1", [id])?;
        if n == 0 {
            return Err(not_found(id, "budget_items"));
        }
        Ok(())
    }

    /// 取预算分组。
    pub fn get_group(&self, id: i64) -> Result<BudgetGroup, StorageError> {
        self.conn
            .query_row(
                "SELECT * FROM budget_groups WHERE id = ?1",
                [id],
                Self::map_group,
            )
            .map_err(|e| map_no_row(e, id, "budget_groups"))
    }

    /// 取月度预算。
    pub fn get_budget(&self, id: i64) -> Result<Budget, StorageError> {
        self.conn
            .query_row(
                "SELECT * FROM budgets WHERE id = ?1",
                [id],
                Self::map_budget,
            )
            .map_err(|e| map_no_row(e, id, "budgets"))
    }

    /// 取周期预算项。
    pub fn get_item(&self, id: i64) -> Result<BudgetItem, StorageError> {
        self.conn
            .query_row(
                "SELECT * FROM budget_items WHERE id = ?1",
                [id],
                Self::map_item,
            )
            .map_err(|e| map_no_row(e, id, "budget_items"))
    }

    /// 某账本某月的未删预算（按 sort、id）。
    pub fn list_budgets_by_month(
        &self,
        book_id: i64,
        month: &str,
    ) -> Result<Vec<Budget>, StorageError> {
        let mut stmt = self.conn.prepare(
            "SELECT * FROM budgets WHERE book_id = ?1 AND month = ?2 AND deleted = 0
             ORDER BY sort, id",
        )?;
        let rows = stmt.query_map(rusqlite::params![book_id, month], Self::map_budget)?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }

    /// 某账本下未删周期预算项（按 sort、id）。
    pub fn list_items_by_book(&self, book_id: i64) -> Result<Vec<BudgetItem>, StorageError> {
        let mut stmt = self.conn.prepare(
            "SELECT * FROM budget_items WHERE book_id = ?1 AND deleted = 0 ORDER BY sort, id",
        )?;
        let rows = stmt.query_map([book_id], Self::map_item)?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }

    /// 按三维范围统计区间明细（支出预算口径 / 收入 / 结余）。
    ///
    /// 维度内 OR、维度间 AND；一级分类范围包含其下二级分类；空范围 = 不限。
    /// 支出沿用 `Detail::budget_spent_delta` 的排除口径（报销/待报销/pre 不计）。
    pub fn stats(
        &self,
        book_id: i64,
        scope: &BudgetScope,
        start_ms: i64,
        end_ms: i64,
    ) -> Result<BudgetStats, StorageError> {
        if start_ms >= end_ms {
            return Err(StorageError::Invalid("预算窗口必须左闭右开且非空".into()));
        }
        let mut sql = String::from(
            "SELECT d.detail_type, d.amount_cents, d.refund_amount_cents,
                    d.is_reimburse, d.bx_state, d.is_pre, d.paid
             FROM details d
             WHERE d.book_id = ?1 AND d.time_ms >= ?2 AND d.time_ms < ?3
               AND d.deleted = 0 AND d.detail_type IN (0, 1)
               AND d.budget_exclude = 0",
        );
        let mut params: Vec<Value> = vec![
            Value::Integer(book_id),
            Value::Integer(start_ms),
            Value::Integer(end_ms),
        ];
        let placeholders = |n: usize| vec!["?"; n].join(", ");
        if !scope.groups.is_empty() {
            let p = placeholders(scope.groups.len());
            sql.push_str(&format!(
                " AND (d.group_id IN ({p}) OR d.category_id IN
                   (SELECT id FROM categories WHERE group_id IN ({p})))"
            ));
            params.extend(scope.groups.iter().map(|v| Value::Integer(*v)));
            params.extend(scope.groups.iter().map(|v| Value::Integer(*v)));
        }
        if !scope.categories.is_empty() {
            sql.push_str(&format!(
                " AND d.category_id IN ({})",
                placeholders(scope.categories.len())
            ));
            params.extend(scope.categories.iter().map(|v| Value::Integer(*v)));
        }
        if !scope.accounts.is_empty() {
            sql.push_str(&format!(
                " AND d.account_id IN ({})",
                placeholders(scope.accounts.len())
            ));
            params.extend(scope.accounts.iter().map(|v| Value::Integer(*v)));
        }
        let mut stmt = self.conn.prepare(&sql)?;
        let mut rows = stmt.query(params_from_iter(params.iter()))?;
        let mut stats = BudgetStats::default();
        while let Some(row) = rows.next()? {
            let detail_type: i32 = row.get(0)?;
            let amount: i64 = row.get(1)?;
            let refund: Option<i64> = row.get(2)?;
            let is_reimburse: bool = row.get(3)?;
            let bx_state: i32 = row.get(4)?;
            let is_pre: bool = row.get(5)?;
            let paid: Option<bool> = row.get(6)?;
            if is_pre && paid == Some(false) {
                continue;
            }
            let net = amount - refund.unwrap_or(0);
            if detail_type == 0 {
                if !is_reimburse && bx_state == 0 {
                    stats.detail_count += 1;
                    stats.expense_cents += net;
                }
            } else if detail_type == 1 {
                stats.detail_count += 1;
                stats.income_cents += net;
            }
        }
        stats.balance_cents = stats.income_cents - stats.expense_cents;
        Ok(stats)
    }

    // ------------------------------------------------------------------
    // WP-10b：预算组管理 + 回收站（list_deleted / restore / purge）。
    // purge 一律物理 DELETE，语义对齐 WP-10a 四类 repo（仅回收站内允许调用）。
    // ------------------------------------------------------------------

    /// 某账本下未删预算组（按 sort、id；WP-10b 预算页/回收站）。
    pub fn list_groups(&self, book_id: i64) -> Result<Vec<BudgetGroup>, StorageError> {
        let mut stmt = self.conn.prepare(
            "SELECT * FROM budget_groups WHERE book_id = ?1 AND deleted = 0 ORDER BY sort, id",
        )?;
        let rows = stmt.query_map([book_id], Self::map_group)?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }

    /// 更新预算组（改名 / 排序）。
    pub fn update_group(&self, g: &BudgetGroup) -> Result<(), StorageError> {
        let n = self.conn.execute(
            "UPDATE budget_groups SET book_id = ?1, name = ?2, sort = ?3, deleted = ?4
             WHERE id = ?5",
            rusqlite::params![g.book_id, g.name, g.sort, g.deleted, g.id],
        )?;
        if n == 0 {
            return Err(not_found(g.id, "budget_groups"));
        }
        Ok(())
    }

    /// 某账本下全部软删预算（回收站；按 sort、id）。
    pub fn list_deleted_budgets(&self, book_id: i64) -> Result<Vec<Budget>, StorageError> {
        let mut stmt = self.conn.prepare(
            "SELECT * FROM budgets WHERE book_id = ?1 AND deleted = 1 ORDER BY sort, id",
        )?;
        let rows = stmt.query_map([book_id], Self::map_budget)?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }

    /// 恢复软删预算（deleted 置 0；WP-10b 回收站）。
    pub fn restore_budget(&self, id: i64) -> Result<(), StorageError> {
        let n = self
            .conn
            .execute("UPDATE budgets SET deleted = 0 WHERE id = ?1", [id])?;
        if n == 0 {
            return Err(not_found(id, "budgets"));
        }
        Ok(())
    }

    /// 彻底删除预算（物理 DELETE；WP-10b 仅回收站内允许）。
    pub fn purge_budget(&self, id: i64) -> Result<(), StorageError> {
        let n = self
            .conn
            .execute("DELETE FROM budgets WHERE id = ?1", [id])?;
        if n == 0 {
            return Err(not_found(id, "budgets"));
        }
        Ok(())
    }

    /// 某账本下全部软删预算组（回收站；按 sort、id）。
    pub fn list_deleted_groups(&self, book_id: i64) -> Result<Vec<BudgetGroup>, StorageError> {
        let mut stmt = self.conn.prepare(
            "SELECT * FROM budget_groups WHERE book_id = ?1 AND deleted = 1 ORDER BY sort, id",
        )?;
        let rows = stmt.query_map([book_id], Self::map_group)?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }

    /// 恢复软删预算组（deleted 置 0；WP-10b 回收站）。
    pub fn restore_group(&self, id: i64) -> Result<(), StorageError> {
        let n = self
            .conn
            .execute("UPDATE budget_groups SET deleted = 0 WHERE id = ?1", [id])?;
        if n == 0 {
            return Err(not_found(id, "budget_groups"));
        }
        Ok(())
    }

    /// 彻底删除预算组（物理 DELETE；WP-10b 仅回收站内允许）。
    ///
    /// 先把 `budget_items.group_id` 对本组的引用置 NULL（对齐 WP-10a
    /// 「账户/分类 purge 先解引用」的惯例，避免外键约束失败）。
    pub fn purge_group(&self, id: i64) -> Result<(), StorageError> {
        let tx = if self.conn.is_autocommit() {
            Some(self.conn.unchecked_transaction()?)
        } else {
            None
        };
        let c: &Connection = match &tx {
            Some(t) => t,
            None => self.conn,
        };
        c.execute(
            "UPDATE budget_items SET group_id = NULL WHERE group_id = ?1",
            [id],
        )?;
        let n = c.execute("DELETE FROM budget_groups WHERE id = ?1", [id])?;
        if n == 0 {
            return Err(not_found(id, "budget_groups"));
        }
        if let Some(t) = tx {
            t.commit()?;
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]
    use super::*;
    use crate::testutil::seeded_conn;

    const BOOK: i64 = crate::seed::DEFAULT_BOOK_ID;

    #[test]
    fn scope_stats_or_within_dimension_and_across_dimensions() {
        let conn = seeded_conn();
        let repo = BudgetRepo::new(&conn);
        conn.execute_batch(
            "INSERT INTO type_groups(id, book_id, name, detail_type)
                 VALUES (901, 1, '餐饮', 0), (902, 1, '交通', 0);
             INSERT INTO categories(id, book_id, group_id, name, detail_type)
                 VALUES (911, 1, 901, '早餐', 0), (912, 1, 901, '午餐', 0),
                        (921, 1, 902, '地铁', 0);
             INSERT INTO details(book_id, detail_type, time_ms, amount_cents, group_id, category_id, account_id, budget_exclude)
                 VALUES (1, 0, 100, 1000, 901, 911, 1, 0),
                        (1, 0, 100, 2000, 901, 912, 1, 0),
                        (1, 0, 100, 4000, 902, 921, 1, 0),
                        (1, 1, 100, 5000, NULL, NULL, 1, 0),
                        (1, 0, 100, 8000, 901, 911, 1, 1);",
        )
        .unwrap();
        let scope =
            BudgetScope::parse(Some(r#"{"groups":[901],"accounts":[1],"categories":[]}"#)).unwrap();
        // 一级分类含子类；分类与账户维度 AND；收入不计入支出。
        let stats = repo.stats(1, &scope, 0, 200).unwrap();
        assert_eq!(stats.expense_cents, 3000);
        assert_eq!(stats.income_cents, 0);
        assert_eq!(stats.detail_count, 2);

        // 多分类 OR：同一维度内任一命中。
        let scope2 = BudgetScope::parse(Some(
            r#"{"groups":[],"categories":[911,921],"accounts":[],"budget_exclude":false}"#,
        ))
        .unwrap();
        assert_eq!(repo.stats(1, &scope2, 0, 200).unwrap().expense_cents, 5000);
    }

    #[test]
    fn budget_item_sort_is_persisted_and_ordered() {
        let conn = seeded_conn();
        let repo = BudgetRepo::new(&conn);
        let a = repo
            .insert_item(&BudgetItem {
                book_id: BOOK,
                name: "b".into(),
                amount_cents: 1,
                sort: 20,
                ..Default::default()
            })
            .unwrap();
        let b = repo
            .insert_item(&BudgetItem {
                book_id: BOOK,
                name: "a".into(),
                amount_cents: 1,
                sort: 10,
                ..Default::default()
            })
            .unwrap();
        let items = repo.list_items_by_book(BOOK).unwrap();
        assert_eq!(items.iter().map(|i| i.id).collect::<Vec<_>>(), vec![b, a]);
    }

    #[test]
    fn budget_deleted_restore_roundtrip() {
        let conn = seeded_conn();
        let repo = BudgetRepo::new(&conn);
        let id = repo
            .insert_budget(&Budget {
                book_id: BOOK,
                month: "2026-11".into(),
                kind: 0,
                limit_cents: 100_000,
                sort: 0,
                ..Default::default()
            })
            .unwrap();
        // 正常列表可见
        assert_eq!(
            repo.list_budgets_by_month(BOOK, "2026-11").unwrap().len(),
            1
        );
        // 软删后：正常列表不可见、回收站可见
        repo.soft_delete_budget(id).unwrap();
        assert!(repo
            .list_budgets_by_month(BOOK, "2026-11")
            .unwrap()
            .is_empty());
        let deleted = repo.list_deleted_budgets(BOOK).unwrap();
        assert_eq!(deleted.len(), 1);
        assert!(deleted[0].deleted);
        // 恢复后回到正常列表
        repo.restore_budget(id).unwrap();
        assert_eq!(
            repo.list_budgets_by_month(BOOK, "2026-11").unwrap().len(),
            1
        );
        assert!(repo.list_deleted_budgets(BOOK).unwrap().is_empty());
    }

    #[test]
    fn budget_purge_physically_removes() {
        let conn = seeded_conn();
        let repo = BudgetRepo::new(&conn);
        let id = repo
            .insert_budget(&Budget {
                book_id: BOOK,
                month: "2026-11".into(),
                limit_cents: 1,
                ..Default::default()
            })
            .unwrap();
        repo.purge_budget(id).unwrap();
        assert!(matches!(
            repo.get_budget(id),
            Err(StorageError::NotFound(_, "budgets"))
        ));
        // 再次 purge → NotFound
        assert!(matches!(
            repo.purge_budget(id),
            Err(StorageError::NotFound(_, "budgets"))
        ));
    }

    #[test]
    fn group_update_and_deleted_restore() {
        let conn = seeded_conn();
        let repo = BudgetRepo::new(&conn);
        let gid = repo
            .insert_group(&BudgetGroup {
                book_id: BOOK,
                name: "日常".into(),
                sort: 0,
                ..Default::default()
            })
            .unwrap();
        assert_eq!(repo.list_groups(BOOK).unwrap().len(), 1);
        // 改名生效
        let mut g = repo.get_group(gid).unwrap();
        g.name = "大额".into();
        repo.update_group(&g).unwrap();
        assert_eq!(repo.get_group(gid).unwrap().name, "大额");
        // 软删 → 回收站 → 恢复
        repo.soft_delete_group(gid).unwrap();
        assert!(repo.list_groups(BOOK).unwrap().is_empty());
        assert_eq!(repo.list_deleted_groups(BOOK).unwrap().len(), 1);
        repo.restore_group(gid).unwrap();
        assert_eq!(repo.list_groups(BOOK).unwrap().len(), 1);
    }

    #[test]
    fn purge_group_nulls_item_references() {
        let conn = seeded_conn();
        let repo = BudgetRepo::new(&conn);
        let gid = repo
            .insert_group(&BudgetGroup {
                book_id: BOOK,
                name: "组".into(),
                ..Default::default()
            })
            .unwrap();
        let iid = repo
            .insert_item(&BudgetItem {
                book_id: BOOK,
                group_id: Some(gid),
                name: "项".into(),
                amount_cents: 500,
                ..Default::default()
            })
            .unwrap();
        // 彻底删除组：budget_items.group_id 先置 NULL，随后物理 DELETE
        repo.purge_group(gid).unwrap();
        assert!(matches!(
            repo.get_group(gid),
            Err(StorageError::NotFound(_, "budget_groups"))
        ));
        let item = repo.get_item(iid).unwrap();
        assert_eq!(item.group_id, None, "purge 组后引用必须解绑");
    }

    #[test]
    fn stats_detail_count_counts_only_effective_rows_and_purge_group_nests() {
        let conn = seeded_conn();
        let insert_row = |dt: i32, amount: i64, is_reimb: i64, bx: i64, is_pre: i64, paid: i64| {
            conn.execute(
                "INSERT INTO details(book_id, detail_type, from_src, time_ms, amount_cents, account_id,
                    is_reimburse, bx_state, is_pre, paid, deleted)
                 VALUES (?1, ?2, 0, 1000, ?3, 1, ?4, ?5, ?6, ?7, 0)",
                rusqlite::params![BOOK, dt, amount, is_reimb, bx, is_pre, paid],
            )
            .unwrap();
        };
        insert_row(0, 500, 0, 0, 0, 1); // 有效支出 (+1)
        insert_row(0, 600, 1, 0, 0, 1); // 报销标记排除
        insert_row(0, 700, 0, 1, 0, 1); // 待报销排除
        insert_row(0, 800, 0, 0, 1, 0); // 未付预记排除
        insert_row(1, 900, 0, 0, 0, 1); // 有效收入 (+1)
        insert_row(2, 100, 0, 0, 0, 1); // 转账不计入 detail_count
        let stats = BudgetRepo::new(&conn)
            .stats(BOOK, &BudgetScope::default(), 0, 2000)
            .unwrap();
        assert_eq!(stats.detail_count, 2);
        assert_eq!(stats.expense_cents, 500);
        assert_eq!(stats.income_cents, 900);

        // purge_group 在外层事务内可嵌套执行且不报 cannot start a transaction
        let gid = BudgetRepo::new(&conn)
            .insert_group(&BudgetGroup {
                book_id: BOOK,
                name: "嵌套组".into(),
                ..Default::default()
            })
            .unwrap();
        let tx = conn.unchecked_transaction().unwrap();
        BudgetRepo::new(&tx).purge_group(gid).unwrap();
        tx.commit().unwrap();
        assert!(matches!(
            BudgetRepo::new(&conn).get_group(gid),
            Err(StorageError::NotFound(_, "budget_groups"))
        ));
    }

    #[test]
    fn stats_includes_not_include_rows_in_budget() {
        let conn = seeded_conn();
        // 普通支出 500 + 不计收支支出 700 + 不计收支但显式不计预算 900
        conn.execute(
            "INSERT INTO details(book_id, detail_type, from_src, time_ms, amount_cents, account_id,
                not_include, budget_exclude, deleted)
             VALUES (?1, 0, 0, 1000, 500, 1, 0, 0, 0),
                    (?1, 0, 0, 1001, 700, 1, 1, 0, 0),
                    (?1, 0, 0, 1002, 900, 1, 1, 1, 0),
                    (?1, 1, 0, 1003, 400, 1, 1, 0, 0)",
            [BOOK],
        )
        .unwrap();
        let stats = BudgetRepo::new(&conn)
            .stats(BOOK, &BudgetScope::default(), 0, 2000)
            .unwrap();
        // A02: not_include = 1 仍进入预算统计；budget_exclude = 1 仍排除。
        assert_eq!(stats.expense_cents, 1_200);
        assert_eq!(stats.income_cents, 400);
        assert_eq!(stats.detail_count, 3);
    }
}
