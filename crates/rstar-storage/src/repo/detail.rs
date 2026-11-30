//! 明细/账单仓储（原 DetailEntity）+ 月度区间查询与收支聚合 SQL。

use rusqlite::Connection;

use rstar_core::detail_type;

use crate::repo::{map_no_row, not_found};
use crate::StorageError;

/// 明细/账单。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Detail {
    /// 主键；插入时忽略
    pub id: i64,
    /// 所属账本
    pub book_id: i64,
    /// 账单类型（见 [`rstar_core::detail_type`]）
    pub detail_type: i32,
    /// 来源（0手动/1语音/2自动/3周期/4导入）
    pub from_src: i32,
    /// 发生时间（毫秒 UTC）
    pub time_ms: i64,
    /// 基准币种金额（分）
    pub amount_cents: i64,
    /// 币种
    pub currency_id: i64,
    /// 原币种金额（分；多币种时）
    pub currency_amount_cents: Option<i64>,
    /// 原币种对基准币种汇率 ×1000
    pub currency_rate_x1000: i64,
    /// 一级分类
    pub group_id: Option<i64>,
    /// 二级分类
    pub category_id: Option<i64>,
    /// 账户
    pub account_id: Option<i64>,
    /// 转账对方账户
    pub target_account_id: Option<i64>,
    /// 商家
    pub shop_id: Option<i64>,
    /// 商家名快照
    pub shop_name: Option<String>,
    /// 备注
    pub remark: Option<String>,
    /// 图片 JSON
    pub img_json: Option<String>,
    /// 成员分摊 JSON
    pub member_amount_json: Option<String>,
    /// 退款账户
    pub refund_account_id: Option<i64>,
    /// 退款金额（分）
    pub refund_amount_cents: Option<i64>,
    /// 报销状态（0无/1等待/2完成）
    pub bx_state: i32,
    /// 是否报销单
    pub is_reimburse: bool,
    /// 不计入收支（原 isNotInclude）
    pub not_include: bool,
    /// 已付款/已收款（`None` = 历史/内部写入，按已付处理；RP-31）
    pub paid: Option<bool>,
    /// 还款日（毫秒 UTC；`None` = 无；RP-31）
    pub due_date_ms: Option<i64>,
    /// 预付标记
    pub is_pre: bool,
    /// 期数
    pub installment: Option<i32>,
    /// 来源周期账单
    pub cycle_id: Option<i64>,
    /// 借款日（毫秒）
    pub borrow_date: Option<i64>,
    /// 最后更新时间（毫秒）
    pub last_update_ms: i64,
    /// 软删标记
    pub deleted: bool,
}

/// 月度收支聚合结果。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct MonthSummary {
    /// 收入合计（分）
    pub income_cents: i64,
    /// 支出合计（分）
    pub expense_cents: i64,
    /// 转出合计（分，不含在收支内）
    pub transfer_cents: i64,
}

/// 明细仓储。
pub struct DetailRepo<'a> {
    conn: &'a Connection,
}

impl<'a> DetailRepo<'a> {
    /// 基于连接构造。
    pub fn new(conn: &'a Connection) -> Self {
        Self { conn }
    }

    /// 行 → 明细（crate 内搜索仓储复用，保证列映射单一来源）。
    pub(crate) fn map(row: &rusqlite::Row) -> rusqlite::Result<Detail> {
        Ok(Detail {
            id: row.get("id")?,
            book_id: row.get("book_id")?,
            detail_type: row.get("detail_type")?,
            from_src: row.get("from_src")?,
            time_ms: row.get("time_ms")?,
            amount_cents: row.get("amount_cents")?,
            currency_id: row.get("currency_id")?,
            currency_amount_cents: row.get("currency_amount_cents")?,
            currency_rate_x1000: row.get("currency_rate_x1000")?,
            group_id: row.get("group_id")?,
            category_id: row.get("category_id")?,
            account_id: row.get("account_id")?,
            target_account_id: row.get("target_account_id")?,
            shop_id: row.get("shop_id")?,
            shop_name: row.get("shop_name")?,
            remark: row.get("remark")?,
            img_json: row.get("img_json")?,
            member_amount_json: row.get("member_amount_json")?,
            refund_account_id: row.get("refund_account_id")?,
            refund_amount_cents: row.get("refund_amount_cents")?,
            bx_state: row.get("bx_state")?,
            is_reimburse: row.get("is_reimburse")?,
            not_include: row.get("not_include")?,
            paid: row.get("paid")?,
            due_date_ms: row.get("due_date_ms")?,
            is_pre: row.get("is_pre")?,
            installment: row.get("installment")?,
            cycle_id: row.get("cycle_id")?,
            borrow_date: row.get("borrow_date")?,
            last_update_ms: row.get("last_update_ms")?,
            deleted: row.get("deleted")?,
        })
    }

    /// 插入，返回新 id。
    ///
    /// 不变量：金额非负；转账必须有对方账户（与 [`rstar_core::DraftBill::validated`] 一致）。
    pub fn insert(&self, d: &Detail) -> Result<i64, StorageError> {
        if d.amount_cents < 0 {
            return Err(StorageError::Invalid(format!(
                "明细金额为负: {}",
                d.amount_cents
            )));
        }
        if d.detail_type == detail_type::TRANSFER && d.target_account_id.is_none() {
            return Err(StorageError::Invalid("转账缺少对方账户".into()));
        }
        self.conn.execute(
            "INSERT INTO details(book_id, detail_type, from_src, time_ms, amount_cents,
                 currency_id, currency_amount_cents, currency_rate_x1000, group_id, category_id,
                 account_id, target_account_id, shop_id, shop_name, remark, img_json,
                 member_amount_json, refund_account_id, refund_amount_cents, bx_state,
                 is_reimburse, not_include, paid, due_date_ms, is_pre, installment, cycle_id,
                 borrow_date, last_update_ms, deleted)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17,
                     ?18, ?19, ?20, ?21, ?22, ?23, ?24, ?25, ?26, ?27, ?28, ?29, ?30)",
            rusqlite::params![
                d.book_id,
                d.detail_type,
                d.from_src,
                d.time_ms,
                d.amount_cents,
                d.currency_id,
                d.currency_amount_cents,
                d.currency_rate_x1000,
                d.group_id,
                d.category_id,
                d.account_id,
                d.target_account_id,
                d.shop_id,
                d.shop_name,
                d.remark,
                d.img_json,
                d.member_amount_json,
                d.refund_account_id,
                d.refund_amount_cents,
                d.bx_state,
                d.is_reimburse,
                d.not_include,
                d.paid,
                d.due_date_ms,
                d.is_pre,
                d.installment,
                d.cycle_id,
                d.borrow_date,
                d.last_update_ms,
                d.deleted
            ],
        )?;
        Ok(self.conn.last_insert_rowid())
    }

    /// 按主键全量更新。
    pub fn update(&self, d: &Detail) -> Result<(), StorageError> {
        let n = self.conn.execute(
            "UPDATE details SET book_id = ?1, detail_type = ?2, from_src = ?3, time_ms = ?4,
             amount_cents = ?5, currency_id = ?6, currency_amount_cents = ?7,
             currency_rate_x1000 = ?8, group_id = ?9, category_id = ?10, account_id = ?11,
             target_account_id = ?12, shop_id = ?13, shop_name = ?14, remark = ?15,
             img_json = ?16, member_amount_json = ?17, refund_account_id = ?18,
             refund_amount_cents = ?19, bx_state = ?20, is_reimburse = ?21, not_include = ?22,
             paid = ?23, due_date_ms = ?24, is_pre = ?25, installment = ?26, cycle_id = ?27,
             borrow_date = ?28, last_update_ms = ?29, deleted = ?30 WHERE id = ?31",
            rusqlite::params![
                d.book_id,
                d.detail_type,
                d.from_src,
                d.time_ms,
                d.amount_cents,
                d.currency_id,
                d.currency_amount_cents,
                d.currency_rate_x1000,
                d.group_id,
                d.category_id,
                d.account_id,
                d.target_account_id,
                d.shop_id,
                d.shop_name,
                d.remark,
                d.img_json,
                d.member_amount_json,
                d.refund_account_id,
                d.refund_amount_cents,
                d.bx_state,
                d.is_reimburse,
                d.not_include,
                d.paid,
                d.due_date_ms,
                d.is_pre,
                d.installment,
                d.cycle_id,
                d.borrow_date,
                d.last_update_ms,
                d.deleted,
                d.id
            ],
        )?;
        if n == 0 {
            return Err(not_found(d.id, "details"));
        }
        Ok(())
    }

    /// 软删。
    pub fn soft_delete(&self, id: i64) -> Result<(), StorageError> {
        let n = self
            .conn
            .execute("UPDATE details SET deleted = 1 WHERE id = ?1", [id])?;
        if n == 0 {
            return Err(not_found(id, "details"));
        }
        Ok(())
    }

    /// 某账本下全部软删明细（回收站；按时间倒序）。
    pub fn list_deleted(&self, book_id: i64) -> Result<Vec<Detail>, StorageError> {
        let mut stmt = self.conn.prepare(
            "SELECT * FROM details WHERE book_id = ?1 AND deleted = 1
             ORDER BY time_ms DESC, id DESC",
        )?;
        let rows = stmt.query_map([book_id], Self::map)?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }

    /// 恢复软删明细（deleted 置 0；WP-10a 回收站）。
    /// 调用方（UI 回收站）负责随后对关联账户做余额重算。
    pub fn restore(&self, id: i64) -> Result<(), StorageError> {
        let n = self
            .conn
            .execute("UPDATE details SET deleted = 0 WHERE id = ?1", [id])?;
        if n == 0 {
            return Err(not_found(id, "details"));
        }
        Ok(())
    }

    /// 彻底删除（物理 DELETE；WP-10a 仅回收站内允许）。
    /// `detail_tags` / `detail_members` 由外键 ON DELETE CASCADE 一并清理。
    pub fn purge(&self, id: i64) -> Result<(), StorageError> {
        let n = self
            .conn
            .execute("DELETE FROM details WHERE id = ?1", [id])?;
        if n == 0 {
            return Err(not_found(id, "details"));
        }
        Ok(())
    }

    /// 按主键取。
    pub fn get(&self, id: i64) -> Result<Detail, StorageError> {
        self.conn
            .query_row("SELECT * FROM details WHERE id = ?1", [id], Self::map)
            .map_err(|e| map_no_row(e, id, "details"))
    }

    /// 按自然时间区间取未删明细（`[start_ms, end_ms)`，按时间倒序）。
    ///
    /// 账单月窗口由 [`crate::timeutil`] 划定后传入。
    pub fn list_by_range(
        &self,
        book_id: i64,
        start_ms: i64,
        end_ms: i64,
    ) -> Result<Vec<Detail>, StorageError> {
        let mut stmt = self.conn.prepare(
            "SELECT * FROM details
             WHERE book_id = ?1 AND deleted = 0 AND time_ms >= ?2 AND time_ms < ?3
             ORDER BY time_ms DESC, id DESC",
        )?;
        let rows = stmt.query_map([book_id, start_ms, end_ms], Self::map)?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }

    /// 某账本下全部待报销支出明细（`bx_state = 1`、未删；按时间倒序；WP-10c 报销页）。
    ///
    /// 口径：仅支出（detail_type=0）——报销针对消费账单，收入/转账/借贷行无报销语义。
    /// 状态机切换（0无/1待报销/2已报销）由 UI 层 [`DetailRepo::update`] 完成，余额不受影响。
    pub fn list_wait_reimburse(&self, book_id: i64) -> Result<Vec<Detail>, StorageError> {
        let mut stmt = self.conn.prepare(
            "SELECT * FROM details
             WHERE book_id = ?1 AND deleted = 0 AND detail_type = 0 AND bx_state = 1
             ORDER BY time_ms DESC, id DESC",
        )?;
        let rows = stmt.query_map([book_id], Self::map)?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }

    /// 待报销明细分页 + 全量合计（RP-33）。
    ///
    /// 返回（当前页, 全量命中数, 全量金额合计）；排序时间倒序 + id 倒序，
    /// 同毫秒也不会因翻页重复/漏行。
    pub fn list_wait_reimburse_page(
        &self,
        book_id: i64,
        limit: i64,
        offset: i64,
    ) -> Result<(Vec<Detail>, i64, i64), StorageError> {
        let (total_count, total_cents): (i64, i64) = self.conn.query_row(
            "SELECT COUNT(*), COALESCE(SUM(amount_cents), 0) FROM details
             WHERE book_id = ?1 AND deleted = 0 AND detail_type = 0 AND bx_state = 1",
            [book_id],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )?;
        let limit = if limit <= 0 { 20 } else { limit.min(500) };
        let mut stmt = self.conn.prepare(
            "SELECT * FROM details
             WHERE book_id = ?1 AND deleted = 0 AND detail_type = 0 AND bx_state = 1
             ORDER BY time_ms DESC, id DESC
             LIMIT ?2 OFFSET ?3",
        )?;
        let rows = stmt.query_map([book_id, limit, offset.max(0)], Self::map)?;
        let rows = rows.collect::<Result<Vec<_>, _>>()?;
        Ok((rows, total_count, total_cents))
    }

    /// 某账本下按来源取未删明细（`from_src`，按时间倒序，最多 `limit` 条；WP-23a 自动记账明细）。
    ///
    /// 口径：`deleted = 0`；`limit <= 0` 视为不限制（调用方传正数）。
    pub fn list_by_source(
        &self,
        book_id: i64,
        from_src: i64,
        limit: i64,
    ) -> Result<Vec<Detail>, StorageError> {
        let mut stmt = self.conn.prepare(
            "SELECT * FROM details
             WHERE book_id = ?1 AND deleted = 0 AND from_src = ?2
             ORDER BY time_ms DESC, id DESC
             LIMIT ?3",
        )?;
        let cap = if limit <= 0 { -1 } else { limit };
        let rows = stmt.query_map([book_id, from_src, cap], Self::map)?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }

    /// 某账本下按来源 + 时间区间统计未删笔数（`[start_ms, end_ms)`；WP-23a 今日/本月笔数）。
    pub fn count_by_source_range(
        &self,
        book_id: i64,
        from_src: i64,
        start_ms: i64,
        end_ms: i64,
    ) -> Result<i64, StorageError> {
        let n = self.conn.query_row(
            "SELECT COUNT(*) FROM details
             WHERE book_id = ?1 AND deleted = 0 AND from_src = ?2
               AND time_ms >= ?3 AND time_ms < ?4",
            [book_id, from_src, start_ms, end_ms],
            |r| r.get(0),
        )?;
        Ok(n)
    }

    /// 月度收支聚合（未删 + 过滤 not_include；转账不计收支，仅给出转出合计）。
    pub fn month_summary(
        &self,
        book_id: i64,
        start_ms: i64,
        end_ms: i64,
    ) -> Result<MonthSummary, StorageError> {
        self.conn
            .query_row(
                "SELECT
                    COALESCE(SUM(CASE WHEN detail_type = 1 THEN amount_cents END), 0),
                    COALESCE(SUM(CASE WHEN detail_type = 0 THEN amount_cents END), 0),
                    COALESCE(SUM(CASE WHEN detail_type = 2 THEN amount_cents END), 0)
                 FROM details
                 WHERE book_id = ?1 AND deleted = 0 AND not_include = 0
                   AND time_ms >= ?2 AND time_ms < ?3",
                [book_id, start_ms, end_ms],
                |row| {
                    Ok(MonthSummary {
                        income_cents: row.get(0)?,
                        expense_cents: row.get(1)?,
                        transfer_cents: row.get(2)?,
                    })
                },
            )
            .map_err(Into::into)
    }
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]
    use super::*;
    use crate::testutil::seeded_conn;

    /// 插入一条测试明细（支出 100 分、账户 1）。
    fn insert_one(conn: &Connection, time_ms: i64) -> i64 {
        let repo = DetailRepo::new(conn);
        repo.insert(&Detail {
            book_id: crate::seed::DEFAULT_BOOK_ID,
            detail_type: detail_type::EXPENSE,
            from_src: 0,
            time_ms,
            amount_cents: 100,
            currency_id: 0,
            currency_rate_x1000: 1000,
            account_id: Some(crate::seed::DEFAULT_ACCOUNT_ID),
            last_update_ms: time_ms,
            ..Default::default()
        })
        .unwrap()
    }

    #[test]
    fn list_by_source_filters_and_orders() {
        let conn = seeded_conn();
        let repo = DetailRepo::new(&conn);
        // 三条：手动(1_000) / 自动(2_000) / 自动已删(3_000)
        let manual = repo
            .insert(&Detail {
                book_id: crate::seed::DEFAULT_BOOK_ID,
                detail_type: detail_type::EXPENSE,
                from_src: 0,
                time_ms: 1_000,
                amount_cents: 100,
                currency_rate_x1000: 1000,
                last_update_ms: 1_000,
                ..Default::default()
            })
            .unwrap();
        let auto1 = repo
            .insert(&Detail {
                book_id: crate::seed::DEFAULT_BOOK_ID,
                detail_type: detail_type::EXPENSE,
                from_src: 2,
                time_ms: 2_000,
                amount_cents: 200,
                currency_rate_x1000: 1000,
                last_update_ms: 2_000,
                ..Default::default()
            })
            .unwrap();
        let auto2 = repo
            .insert(&Detail {
                book_id: crate::seed::DEFAULT_BOOK_ID,
                detail_type: detail_type::EXPENSE,
                from_src: 2,
                time_ms: 3_000,
                amount_cents: 300,
                currency_rate_x1000: 1000,
                last_update_ms: 3_000,
                ..Default::default()
            })
            .unwrap();
        repo.soft_delete(auto2).unwrap();

        // 仅自动来源、未删、时间倒序
        let list = repo.list_by_source(1, 2, 10).unwrap();
        assert_eq!(list.len(), 1);
        assert_eq!(list[0].id, auto1);
        // limit 生效
        assert_eq!(repo.list_by_source(1, 0, 10).unwrap().len(), 1);
        assert_eq!(repo.list_by_source(1, 0, 10).unwrap()[0].id, manual);
        // 计数：区间 + 来源 + 未删
        assert_eq!(repo.count_by_source_range(1, 2, 0, 10_000).unwrap(), 1);
        assert_eq!(repo.count_by_source_range(1, 0, 0, 10_000).unwrap(), 1);
        assert_eq!(repo.count_by_source_range(1, 2, 0, 500).unwrap(), 0);
    }

    #[test]
    fn deleted_roundtrip_and_restore() {
        let conn = seeded_conn();
        let id = insert_one(&conn, 1_000);
        let repo = DetailRepo::new(&conn);
        repo.soft_delete(id).unwrap();
        // 软删后：正常区间查不到、回收站查得到
        assert!(repo.list_by_range(1, 0, 2_000).unwrap().is_empty());
        let deleted = repo.list_deleted(1).unwrap();
        assert_eq!(deleted.len(), 1);
        assert_eq!(deleted[0].id, id);
        assert!(deleted[0].deleted);
        // 恢复后回到正常列表
        repo.restore(id).unwrap();
        assert_eq!(repo.list_by_range(1, 0, 2_000).unwrap().len(), 1);
        assert!(repo.list_deleted(1).unwrap().is_empty());
    }

    #[test]
    fn purge_physically_removes() {
        let conn = seeded_conn();
        let id = insert_one(&conn, 1_000);
        DetailRepo::new(&conn).purge(id).unwrap();
        assert!(matches!(
            DetailRepo::new(&conn).get(id),
            Err(StorageError::NotFound(_, "details"))
        ));
        // 不存在的 id → NotFound
        assert!(matches!(
            DetailRepo::new(&conn).purge(id),
            Err(StorageError::NotFound(_, "details"))
        ));
    }

    /// 插入一条指定报销状态/类型/时间的测试明细。
    fn insert_with_bx(conn: &Connection, detail_type: i32, bx_state: i32, time_ms: i64) {
        DetailRepo::new(conn)
            .insert(&Detail {
                book_id: crate::seed::DEFAULT_BOOK_ID,
                detail_type,
                from_src: 0,
                time_ms,
                amount_cents: 100,
                currency_id: 0,
                currency_rate_x1000: 1000,
                account_id: Some(crate::seed::DEFAULT_ACCOUNT_ID),
                bx_state,
                last_update_ms: time_ms,
                ..Default::default()
            })
            .unwrap();
    }

    #[test]
    fn list_wait_reimburse_filters_expense_state1() {
        let conn = seeded_conn();
        insert_with_bx(&conn, detail_type::EXPENSE, 1, 1_000); // 待报销支出 → 命中
        insert_with_bx(&conn, detail_type::EXPENSE, 2, 2_000); // 已报销 → 不命中
        insert_with_bx(&conn, detail_type::EXPENSE, 0, 3_000); // 无报销 → 不命中
        insert_with_bx(&conn, detail_type::INCOME, 1, 4_000); // 待报销收入 → 不命中（仅支出）
        insert_with_bx(&conn, detail_type::EXPENSE, 1, 5_000); // 待报销支出 → 命中
        let rows = DetailRepo::new(&conn).list_wait_reimburse(1).unwrap();
        assert_eq!(rows.len(), 2);
        // 按时间倒序
        assert_eq!(rows[0].time_ms, 5_000);
        assert_eq!(rows[1].time_ms, 1_000);
    }
}
