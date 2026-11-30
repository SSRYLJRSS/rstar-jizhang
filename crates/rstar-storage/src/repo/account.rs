//! 账户仓储（原 AccountEntity）+ 余额实时重算 SQL（调研报告 §4）。

use rusqlite::Connection;

use crate::repo::{map_no_row, not_found};
use crate::seed;
use crate::StorageError;

/// 账户。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Account {
    /// 主键；插入时忽略
    pub id: i64,
    /// 所属账本
    pub book_id: i64,
    /// 多账本归属 JSON（原 books List<Long>）
    pub books_json: Option<String>,
    /// 账户类型（0现金/1储蓄卡/2信用卡/3净资产/4投资/5储值卡/6虚拟/7借款负债；原列名 type）
    pub kind: i32,
    /// 账户名
    pub name: String,
    /// 图标
    pub icon: Option<String>,
    /// 图标资源名
    pub icon_res: Option<String>,
    /// 币种
    pub currency_id: i64,
    /// 余额（分；缓存值 = 期初 + 明细净额，可用 [`AccountRepo::recalc_balance`] 实时重算）
    pub balance_cents: i64,
    /// 期初余额基线（分；RP-01 新增，不参与明细重算覆盖）
    pub opening_balance_cents: i64,
    /// 信用卡额度（分）
    pub limit_cents: Option<i64>,
    /// 信用卡最大额度（分）
    pub max_limit_cents: Option<i64>,
    /// 信用卡账单日 1..31
    pub billing_date: Option<i32>,
    /// 信用卡还款日 1..31
    pub repay_date: Option<i32>,
    /// 还款日类型（0固定日/1延后）
    pub repay_day_type: Option<i32>,
    /// 是否计入净资产（原 isInclude）
    pub include_in_net: bool,
    /// 隐藏类型（0/1 = 余额为零隐藏）
    pub hide_type: i32,
    /// 删除状态（0正常/1已删/2删除不显示）
    pub delete_state: i32,
    /// 卡号
    pub card_num: Option<String>,
    /// 其他信息
    pub other_info: Option<String>,
    /// 备注
    pub remark: Option<String>,
    /// 排序
    pub sort: i64,
    /// 卡有效期（毫秒）
    pub expire_date: Option<i64>,
    /// 最近使用时间（毫秒）
    pub recent_used_at: Option<i64>,
    /// 软删标记
    pub deleted: bool,
}

/// 余额重算 SQL：期初基线 + 明细实时聚合（转账双向、借贷按二级分类名定方向、
/// isNotInclude 过滤）。
fn recalc_sql() -> String {
    format!(
        "UPDATE accounts SET balance_cents = accounts.opening_balance_cents + (
            SELECT COALESCE(SUM(CASE d.detail_type
                WHEN 0 THEN -d.amount_cents                       -- 支出
                WHEN 1 THEN d.amount_cents                        -- 收入
                WHEN 2 THEN (CASE WHEN d.account_id = accounts.id  -- 转账：双向
                                  THEN -d.amount_cents ELSE d.amount_cents END)
                WHEN 3 THEN (CASE c.name                          -- 借贷：按分类名
                                  WHEN '{borrow_in}' THEN d.amount_cents
                                  WHEN '{collect}'  THEN d.amount_cents
                                  WHEN '{lend_out}' THEN -d.amount_cents
                                  WHEN '{repay}'    THEN -d.amount_cents
                                  ELSE 0 END)
                WHEN 4 THEN d.amount_cents                        -- 系统（余额变更等）
                ELSE 0 END), 0)
            FROM details d
            LEFT JOIN categories c ON c.id = d.category_id
            WHERE d.deleted = 0 AND d.not_include = 0
              AND (d.account_id = accounts.id OR d.target_account_id = accounts.id)
        ) WHERE accounts.id = ?1 RETURNING balance_cents",
        borrow_in = seed::BORROW_IN,
        collect = seed::COLLECT,
        lend_out = seed::LEND_OUT,
        repay = seed::REPAY,
    )
}

/// 账户仓储。
pub struct AccountRepo<'a> {
    conn: &'a Connection,
}

impl<'a> AccountRepo<'a> {
    /// 基于连接构造。
    pub fn new(conn: &'a Connection) -> Self {
        Self { conn }
    }

    fn map(row: &rusqlite::Row) -> rusqlite::Result<Account> {
        Ok(Account {
            id: row.get("id")?,
            book_id: row.get("book_id")?,
            books_json: row.get("books_json")?,
            kind: row.get("type")?,
            name: row.get("name")?,
            icon: row.get("icon")?,
            icon_res: row.get("icon_res")?,
            currency_id: row.get("currency_id")?,
            balance_cents: row.get("balance_cents")?,
            opening_balance_cents: row.get("opening_balance_cents")?,
            limit_cents: row.get("limit_cents")?,
            max_limit_cents: row.get("max_limit_cents")?,
            billing_date: row.get("billing_date")?,
            repay_date: row.get("repay_date")?,
            repay_day_type: row.get("repay_day_type")?,
            include_in_net: row.get("include_in_net")?,
            hide_type: row.get("hide_type")?,
            delete_state: row.get("delete_state")?,
            card_num: row.get("card_num")?,
            other_info: row.get("other_info")?,
            remark: row.get("remark")?,
            sort: row.get("sort")?,
            expire_date: row.get("expire_date")?,
            recent_used_at: row.get("recent_used_at")?,
            deleted: row.get("deleted")?,
        })
    }

    /// 插入，返回新 id。
    pub fn insert(&self, a: &Account) -> Result<i64, StorageError> {
        self.conn.execute(
            "INSERT INTO accounts(book_id, books_json, type, name, icon, icon_res, currency_id,
                 balance_cents, opening_balance_cents, limit_cents, max_limit_cents, billing_date,
                 repay_date, repay_day_type, include_in_net, hide_type, delete_state, card_num,
                 other_info, remark, sort, expire_date, recent_used_at, deleted)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17,
                     ?18, ?19, ?20, ?21, ?22, ?23, ?24)",
            rusqlite::params![
                a.book_id,
                a.books_json,
                a.kind,
                a.name,
                a.icon,
                a.icon_res,
                a.currency_id,
                a.balance_cents,
                a.opening_balance_cents,
                a.limit_cents,
                a.max_limit_cents,
                a.billing_date,
                a.repay_date,
                a.repay_day_type,
                a.include_in_net,
                a.hide_type,
                a.delete_state,
                a.card_num,
                a.other_info,
                a.remark,
                a.sort,
                a.expire_date,
                a.recent_used_at,
                a.deleted
            ],
        )?;
        Ok(self.conn.last_insert_rowid())
    }

    /// 按主键全量更新。
    pub fn update(&self, a: &Account) -> Result<(), StorageError> {
        let n = self.conn.execute(
            "UPDATE accounts SET book_id = ?1, books_json = ?2, type = ?3, name = ?4, icon = ?5,
             icon_res = ?6, currency_id = ?7, balance_cents = ?8, opening_balance_cents = ?9,
             limit_cents = ?10, max_limit_cents = ?11, billing_date = ?12, repay_date = ?13,
             repay_day_type = ?14, include_in_net = ?15, hide_type = ?16, delete_state = ?17,
             card_num = ?18, other_info = ?19, remark = ?20, sort = ?21, expire_date = ?22,
             recent_used_at = ?23, deleted = ?24 WHERE id = ?25",
            rusqlite::params![
                a.book_id,
                a.books_json,
                a.kind,
                a.name,
                a.icon,
                a.icon_res,
                a.currency_id,
                a.balance_cents,
                a.opening_balance_cents,
                a.limit_cents,
                a.max_limit_cents,
                a.billing_date,
                a.repay_date,
                a.repay_day_type,
                a.include_in_net,
                a.hide_type,
                a.delete_state,
                a.card_num,
                a.other_info,
                a.remark,
                a.sort,
                a.expire_date,
                a.recent_used_at,
                a.deleted,
                a.id
            ],
        )?;
        if n == 0 {
            return Err(not_found(a.id, "accounts"));
        }
        Ok(())
    }

    /// 软删。
    pub fn soft_delete(&self, id: i64) -> Result<(), StorageError> {
        let n = self
            .conn
            .execute("UPDATE accounts SET deleted = 1 WHERE id = ?1", [id])?;
        if n == 0 {
            return Err(not_found(id, "accounts"));
        }
        Ok(())
    }

    /// 某账本下全部软删账户（回收站；按 sort、id）。
    pub fn list_deleted(&self, book_id: i64) -> Result<Vec<Account>, StorageError> {
        let mut stmt = self.conn.prepare(
            "SELECT * FROM accounts WHERE book_id = ?1 AND deleted = 1 ORDER BY sort, id",
        )?;
        let rows = stmt.query_map([book_id], Self::map)?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }

    /// 恢复软删账户（deleted 置 0；WP-10a 回收站）。
    pub fn restore(&self, id: i64) -> Result<(), StorageError> {
        let n = self
            .conn
            .execute("UPDATE accounts SET deleted = 0 WHERE id = ?1", [id])?;
        if n == 0 {
            return Err(not_found(id, "accounts"));
        }
        Ok(())
    }

    /// 彻底删除账户（WP-10a 仅回收站内允许）：引用明细的 `account_id` /
    /// `target_account_id` 置 NULL（保留账单记录）后物理 DELETE。
    pub fn purge(&self, id: i64) -> Result<(), StorageError> {
        self.conn.execute(
            "UPDATE details SET account_id = NULL WHERE account_id = ?1",
            [id],
        )?;
        self.conn.execute(
            "UPDATE details SET target_account_id = NULL WHERE target_account_id = ?1",
            [id],
        )?;
        let n = self
            .conn
            .execute("DELETE FROM accounts WHERE id = ?1", [id])?;
        if n == 0 {
            return Err(not_found(id, "accounts"));
        }
        Ok(())
    }

    /// 按主键取。
    pub fn get(&self, id: i64) -> Result<Account, StorageError> {
        self.conn
            .query_row("SELECT * FROM accounts WHERE id = ?1", [id], Self::map)
            .map_err(|e| map_no_row(e, id, "accounts"))
    }

    /// 某账本下未删账户（按 sort、id）。
    pub fn list_by_book(&self, book_id: i64) -> Result<Vec<Account>, StorageError> {
        let mut stmt = self.conn.prepare(
            "SELECT * FROM accounts WHERE book_id = ?1 AND deleted = 0 ORDER BY sort, id",
        )?;
        let rows = stmt.query_map([book_id], Self::map)?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }

    /// 从期初基线 + 全部未删、未标记「不计收支」的明细重算账户余额并写回
    /// `balance_cents`，返回新余额。
    ///
    /// 规则（对齐原 App 语义，见调研报告 §4）：
    /// - 余额 = `opening_balance_cents` + 明细净额；
    /// - 支出 `-`、收入 `+`、系统 `+`（余额变更可正可负）；
    /// - 转账双向：转出账户减、转入账户加；
    /// - 借贷按二级分类名：借入/收款 `+`，借出/还款 `-`；
    /// - `not_include`（不计收支）明细不参与。
    pub fn recalc_balance(&self, account_id: i64) -> Result<i64, StorageError> {
        let sql = recalc_sql();
        let balance: i64 = self
            .conn
            .query_row(&sql, [account_id], |r| r.get(0))
            .map_err(|e| map_no_row(e, account_id, "accounts"))?;
        Ok(balance)
    }
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]
    use super::*;
    use crate::repo::detail::{Detail, DetailRepo};
    use crate::testutil::seeded_conn;
    use rstar_core::detail_type;

    #[test]
    fn deleted_roundtrip_and_restore() {
        let conn = seeded_conn();
        let repo = AccountRepo::new(&conn);
        // 种子里默认账户 id=1（现金）
        repo.soft_delete(crate::seed::DEFAULT_ACCOUNT_ID).unwrap();
        assert!(repo.list_by_book(1).unwrap().is_empty());
        let deleted = repo.list_deleted(1).unwrap();
        assert_eq!(deleted.len(), 1);
        assert!(deleted[0].deleted);
        repo.restore(crate::seed::DEFAULT_ACCOUNT_ID).unwrap();
        assert_eq!(repo.list_by_book(1).unwrap().len(), 1);
        assert!(repo.list_deleted(1).unwrap().is_empty());
    }

    #[test]
    fn purge_unlinks_details_then_removes() {
        let conn = seeded_conn();
        let aid = crate::seed::DEFAULT_ACCOUNT_ID;
        // 引用明细：转账一条（account_id 与 target_account_id 都指向该账户）
        DetailRepo::new(&conn)
            .insert(&Detail {
                book_id: crate::seed::DEFAULT_BOOK_ID,
                detail_type: detail_type::TRANSFER,
                time_ms: 1_000,
                amount_cents: 500,
                currency_id: 0,
                currency_rate_x1000: 1000,
                account_id: Some(aid),
                target_account_id: Some(aid),
                last_update_ms: 1_000,
                ..Default::default()
            })
            .unwrap();
        AccountRepo::new(&conn).purge(aid).unwrap();
        // 账户已物理删除；引用明细保留但账户引用被置 NULL
        assert!(matches!(
            AccountRepo::new(&conn).get(aid),
            Err(StorageError::NotFound(_, "accounts"))
        ));
        let d = DetailRepo::new(&conn)
            .list_by_range(crate::seed::DEFAULT_BOOK_ID, 0, 2_000)
            .unwrap();
        assert_eq!(d.len(), 1);
        assert_eq!(d[0].account_id, None);
        assert_eq!(d[0].target_account_id, None);
    }

    #[test]
    fn opening_balance_survives_recalc_through_detail_lifecycle() {
        let conn = seeded_conn();
        let repo = AccountRepo::new(&conn);
        let details = DetailRepo::new(&conn);
        // RP-01：期初 1000.00，balance 同值
        let id = repo
            .insert(&Account {
                book_id: crate::seed::DEFAULT_BOOK_ID,
                name: "现金".into(),
                balance_cents: 100_000,
                opening_balance_cents: 100_000,
                ..Default::default()
            })
            .unwrap();
        assert_eq!(repo.get(id).unwrap().balance_cents, 100_000);

        let mut d = Detail {
            book_id: crate::seed::DEFAULT_BOOK_ID,
            detail_type: detail_type::EXPENSE,
            time_ms: 1_000,
            amount_cents: 1_000,
            account_id: Some(id),
            last_update_ms: 1_000,
            ..Default::default()
        };
        let did = details.insert(&d).unwrap();
        assert_eq!(
            repo.recalc_balance(id).unwrap(),
            99_000,
            "新增支出从期初继续"
        );
        assert_eq!(repo.recalc_balance(id).unwrap(), 99_000, "重算幂等");

        // 编辑金额 2000
        d.id = did;
        d.amount_cents = 2_000;
        details.update(&d).unwrap();
        assert_eq!(repo.recalc_balance(id).unwrap(), 98_000);

        // 软删 → 回到期初
        details.soft_delete(did).unwrap();
        assert_eq!(repo.recalc_balance(id).unwrap(), 100_000);
        // 恢复 → 重新扣减
        details.restore(did).unwrap();
        assert_eq!(repo.recalc_balance(id).unwrap(), 98_000);
    }
}
