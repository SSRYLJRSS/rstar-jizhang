//! 账户仓储（原 AccountEntity）+ 余额实时重算 SQL（调研报告 §4）。

use std::collections::{BTreeMap, HashSet};

use rstar_core::{detail_type, source};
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
    /// 共享额度组（v7；同组额度只计一次）
    pub shared_limit_group: Option<String>,
    /// 账单日归属（v7；0 当天归本期 / 1 归下期）
    pub billing_day_mode: i32,
    /// 已核对（v6；仅标记，不改金额）
    pub checked: bool,
    /// 软删标记
    pub deleted: bool,
}

/// 余额重算 SQL：期初基线 + 明细实时聚合（ADR-0039 D1/D3/D4）。
///
/// - 转账/借贷的**两条账户腿分别**入账；第二端优先用 `target_amount_cents`，
///   缺失才回退 `amount_cents`；
/// - 借贷优先按 `loan_role` 定号，不再读分类显示名；`loan_role IS NULL` 的
///   历史行走旧的分类名回退，保证旧库首开余额不突变（I1 回填/预检前）；
/// - 未结算 pre（`is_pre=1 AND paid=0`）排除；软删排除；
///   待报销支出（`detail_type=0 AND bx_state=1`）挂账不扣付款账户余额，
///   但带有效退款子单的待报销支出（仅可能来自 v1.91 存量或导入）仍按已扣处理，
///   否则父单不扣而退款子单独立入账 +退款额，余额会凭空多出；
///   确认报销或改回普通支出时才按本公式扣减；已报销（`bx_state=2`）仍扣减；
///   `not_include`/`is_reimburse` **不影响账户余额**（源 `AccountEntity::f`
///   只过滤 isDelete/isPre，S2 例：not_include 后余额仍 8800）。
fn recalc_sql(refund_parent_col: &str) -> String {
    format!(
        "UPDATE accounts SET balance_cents = accounts.opening_balance_cents + (
            SELECT COALESCE(SUM(CASE d.detail_type
                -- 普通收支/系统行只有主账户一条腿：即便历史/脏数据带了
                -- target_account_id，也不能让第二端再扣一次。
                WHEN 0 THEN CASE WHEN d.account_id = accounts.id
                                 THEN -d.amount_cents ELSE 0 END  -- 支出
                WHEN 1 THEN CASE WHEN d.account_id = accounts.id
                                 THEN d.amount_cents ELSE 0 END   -- 收入
                WHEN 2 THEN (CASE                                  -- 转账：两条腿独立
                                  WHEN d.account_id = accounts.id
                                       AND d.target_account_id = accounts.id THEN 0
                                  WHEN d.account_id = accounts.id THEN -d.amount_cents
                                  WHEN d.target_account_id = accounts.id
                                       THEN COALESCE(d.target_amount_cents, d.amount_cents)
                                  ELSE 0 END)
                WHEN 3 THEN (CASE                                  -- 借贷：角色优先
                                  WHEN d.account_id = accounts.id
                                       AND d.target_account_id = accounts.id THEN 0
                                  WHEN d.account_id = accounts.id THEN
                                      CASE d.loan_role
                                          WHEN 'borrow_in' THEN d.amount_cents
                                          WHEN 'collect'   THEN d.amount_cents
                                          WHEN 'lend_out'  THEN -d.amount_cents
                                          WHEN 'repay'     THEN -d.amount_cents
                                          ELSE (CASE c.name
                                              WHEN '{borrow_in}' THEN d.amount_cents
                                              WHEN '{collect}'  THEN d.amount_cents
                                              WHEN '{lend_out}' THEN -d.amount_cents
                                              WHEN '{repay}'    THEN -d.amount_cents
                                              ELSE 0 END)
                                      END
                                  WHEN d.target_account_id = accounts.id THEN
                                      CASE d.loan_role
                                          WHEN 'borrow_in' THEN -COALESCE(d.target_amount_cents, d.amount_cents)
                                          WHEN 'collect'   THEN -COALESCE(d.target_amount_cents, d.amount_cents)
                                          WHEN 'lend_out'  THEN COALESCE(d.target_amount_cents, d.amount_cents)
                                          WHEN 'repay'     THEN COALESCE(d.target_amount_cents, d.amount_cents)
                                          ELSE (CASE c.name
                                              WHEN '{borrow_in}' THEN d.amount_cents
                                              WHEN '{collect}'  THEN d.amount_cents
                                              WHEN '{lend_out}' THEN -d.amount_cents
                                              WHEN '{repay}'    THEN -d.amount_cents
                                              ELSE 0 END)
                                      END
                                  ELSE 0 END)
                WHEN 4 THEN CASE WHEN d.account_id = accounts.id
                                 THEN d.amount_cents ELSE 0 END   -- 系统（余额变更等）
                ELSE 0 END), 0)
            FROM details d
            LEFT JOIN categories c ON c.id = d.category_id
            WHERE d.deleted = 0
              AND d.book_id = accounts.book_id
              AND NOT (d.is_pre = 1 AND COALESCE(d.paid, 1) = 0)
              -- 待报销支出挂账：只排支出，历史脏收入（detail_type=1）即使带
              -- bx_state=1 也照常入账，避免余额凭空多出。
              -- 有效退款子单存在时（v1.91 存量/导入的旧组合）父单仍按已扣，
              -- 与退款子单的 +退款额 相加得到旧口径净额，确认报销也不会双扣。
              AND NOT (d.detail_type = 0 AND d.bx_state = 1
                       AND NOT EXISTS (
                           SELECT 1 FROM details r
                           WHERE r.deleted = 0
                             AND r.detail_type = 4
                             AND r.from_src = 5
                             AND r.{refund_parent_col} = d.id
                       ))
              AND (d.account_id = accounts.id OR d.target_account_id = accounts.id)
        ) WHERE accounts.id = ?1 RETURNING balance_cents",
        borrow_in = seed::BORROW_IN,
        collect = seed::COLLECT,
        lend_out = seed::LEND_OUT,
        repay = seed::REPAY,
        refund_parent_col = refund_parent_col,
    )
}

/// 退款行关联父单的列名：v13 起是 `refund_parent_id`；v11→v12 迁移中途仍是
/// `cycle_id`（v12→v13 迁移才把 `cycle_id` 搬到 `refund_parent_id`）。
///
/// `recalc_balance` 在 v12 迁移末尾也会被调用，直接写死 `refund_parent_id`
/// 会让迁移报缺列；按 schema 选列保证两个版本口径一致。
fn refund_parent_column(conn: &Connection) -> Result<&'static str, StorageError> {
    let mut stmt = conn.prepare("PRAGMA table_info('details')")?;
    let rows = stmt.query_map([], |r| r.get::<_, String>(1))?;
    for row in rows {
        if row?.eq_ignore_ascii_case("refund_parent_id") {
            return Ok("refund_parent_id");
        }
    }
    Ok("cycle_id")
}

/// 逐账户独立重放余额，并与库内 `balance_cents` 硬对账。
///
/// `book_id` 为 `None` 时检查全库账户（CSV/支付宝导入收尾用），为 `Some` 时只检查
/// 指定账本（小星导入在单账本事务内用）。重放规则与 [`AccountRepo::recalc_balance`]
/// 的 SQL 口径一致：直接遍历明细、按 S2 规则累加（待报销支出挂账不扣，但带有效
/// 退款子单的待报销支出仍按已扣），任何账户差异即失败。
///
/// 返回重放过的账户数。导入路径显式放行本函数（ADR-0067）。
pub fn replay_balances(conn: &Connection, book_id: Option<i64>) -> Result<usize, StorageError> {
    let mut accounts: BTreeMap<i64, (i64, i64)> = BTreeMap::new();
    {
        let mut stmt = conn.prepare(
            "SELECT id, opening_balance_cents, balance_cents FROM accounts
             WHERE ?1 IS NULL OR book_id = ?1 ORDER BY id",
        )?;
        let rows = stmt.query_map([book_id], |r| {
            Ok((
                r.get::<_, i64>(0)?,
                r.get::<_, i64>(1)?,
                r.get::<_, i64>(2)?,
            ))
        })?;
        for row in rows {
            let (id, opening, balance) = row?;
            accounts.insert(id, (opening, balance));
        }
    }
    let mut want: BTreeMap<i64, i64> = accounts
        .iter()
        .map(|(id, (opening, _))| (*id, *opening))
        .collect();
    // 与 recalc_sql() 同口径：带有效退款子单的待报销父单仍按已扣处理。
    let refund_col = refund_parent_column(conn)?;
    let mut refund_parents: HashSet<i64> = HashSet::new();
    {
        let mut stmt = conn.prepare(&format!(
            "SELECT DISTINCT r.{refund_col} FROM details r
             WHERE r.deleted = 0 AND r.detail_type = ?1 AND r.from_src = ?2
               AND r.{refund_col} IS NOT NULL"
        ))?;
        let rows = stmt.query_map(
            rusqlite::params![detail_type::SYSTEM, source::REFUND],
            |r| r.get::<_, i64>(0),
        )?;
        for row in rows {
            refund_parents.insert(row?);
        }
    }
    {
        let mut stmt = conn.prepare(
            "SELECT d.detail_type, d.amount_cents, d.target_amount_cents,
                    d.account_id, d.target_account_id, d.loan_role,
                    d.is_pre, d.paid, d.deleted, c.name, d.bx_state, d.id
             FROM details d LEFT JOIN categories c ON c.id = d.category_id
             WHERE ?1 IS NULL OR d.book_id = ?1
             ORDER BY d.id",
        )?;
        let mut rows = stmt.query([book_id])?;
        while let Some(row) = rows.next()? {
            let deleted: bool = row.get(8)?;
            let is_pre: bool = row.get(6)?;
            let paid: Option<bool> = row.get(7)?;
            if deleted || (is_pre && paid == Some(false)) {
                continue;
            }
            let detail_type: i32 = row.get(0)?;
            let amount: i64 = row.get(1)?;
            let target_amount: Option<i64> = row.get(2)?;
            let account: Option<i64> = row.get(3)?;
            let target: Option<i64> = row.get(4)?;
            let loan_role: Option<String> = row.get(5)?;
            let category_name: Option<String> = row.get(9)?;
            let bx_state: i32 = row.get(10)?;
            let id: i64 = row.get(11)?;
            if detail_type == detail_type::EXPENSE && bx_state == 1 && !refund_parents.contains(&id)
            {
                // 与 recalc_sql() 同口径：无有效退款的待报销支出挂账不扣余额。
                continue;
            }
            let leg2 = target_amount.unwrap_or(amount);
            let sign_for = |role: &str, is_target: bool| -> i64 {
                let s = match role {
                    "borrow_in" | "collect" => 1,
                    "lend_out" | "repay" => -1,
                    _ => return 0,
                };
                if is_target {
                    -s
                } else {
                    s
                }
            };
            let role = loan_role
                .as_deref()
                .unwrap_or_else(|| category_name.as_deref().unwrap_or(""));
            match detail_type {
                0 => {
                    if let Some(a) = account {
                        sub(&mut want, a, amount)?;
                    }
                }
                1 => {
                    if let Some(a) = account {
                        add(&mut want, a, amount)?;
                    }
                }
                2 => {
                    if account.is_some() && account == target {
                        // 同账户转账净 0
                    } else {
                        if let Some(a) = account {
                            sub(&mut want, a, amount)?;
                        }
                        if let Some(t) = target {
                            add(&mut want, t, leg2)?;
                        }
                    }
                }
                3 => {
                    if account.is_some() && account == target {
                        // 同账户借贷净 0
                    } else {
                        if let Some(a) = account {
                            let signed = if loan_role.is_some() {
                                sign_for(role, false)
                            } else {
                                legacy_role_sign(role)
                            };
                            if signed > 0 {
                                add(&mut want, a, amount)?;
                            } else if signed < 0 {
                                sub(&mut want, a, amount)?;
                            }
                        }
                        if let Some(t) = target {
                            // 角色已知用双边金额；未知角色按旧分类名以基准金额计。
                            let base = if loan_role.is_some() { leg2 } else { amount };
                            let target_sign = if loan_role.is_some() {
                                sign_for(role, true)
                            } else {
                                legacy_role_sign(role)
                            };
                            if target_sign > 0 {
                                add(&mut want, t, base)?;
                            } else if target_sign < 0 {
                                sub(&mut want, t, base)?;
                            }
                        }
                    }
                }
                4 => {
                    if let Some(a) = account {
                        // 系统行保留符号（含 from=7 余额调整）
                        add(&mut want, a, amount)?;
                    }
                }
                _ => {}
            }
        }
    }
    for (id, (_, balance)) in &accounts {
        let got = want.get(id).copied().unwrap_or(0);
        if got != *balance {
            return Err(StorageError::Invalid(format!(
                "硬对账失败：账户 {id} 余额重放不一致（期望 {got} / 库 {balance}）"
            )));
        }
    }
    Ok(accounts.len())
}

fn legacy_role_sign(name: &str) -> i64 {
    if name == seed::BORROW_IN || name == seed::COLLECT {
        1
    } else if name == seed::LEND_OUT || name == seed::REPAY {
        -1
    } else {
        0
    }
}

fn add(map: &mut BTreeMap<i64, i64>, id: i64, v: i64) -> Result<(), StorageError> {
    let e = map
        .get_mut(&id)
        .ok_or_else(|| StorageError::Invalid(format!("余额重放引用未知账户 {id}")))?;
    *e = e
        .checked_add(v)
        .ok_or_else(|| StorageError::Invalid("余额重放溢出".into()))?;
    Ok(())
}

fn sub(map: &mut BTreeMap<i64, i64>, id: i64, v: i64) -> Result<(), StorageError> {
    let e = map
        .get_mut(&id)
        .ok_or_else(|| StorageError::Invalid(format!("余额重放引用未知账户 {id}")))?;
    *e = e
        .checked_sub(v)
        .ok_or_else(|| StorageError::Invalid("余额重放溢出".into()))?;
    Ok(())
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
            shared_limit_group: row.get("shared_limit_group")?,
            billing_day_mode: row.get("billing_day_mode")?,
            checked: row.get("checked")?,
            deleted: row.get("deleted")?,
        })
    }

    /// 插入，返回新 id。
    pub fn insert(&self, a: &Account) -> Result<i64, StorageError> {
        self.conn.execute(
            "INSERT INTO accounts(book_id, books_json, type, name, icon, icon_res, currency_id,
                 balance_cents, opening_balance_cents, limit_cents, max_limit_cents, billing_date,
                 repay_date, repay_day_type, include_in_net, hide_type, delete_state, card_num,
                 other_info, remark, sort, expire_date, recent_used_at,
                 shared_limit_group, billing_day_mode, checked, deleted)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17,
                     ?18, ?19, ?20, ?21, ?22, ?23, ?24, ?25, ?26, ?27)",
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
                a.shared_limit_group,
                a.billing_day_mode,
                a.checked,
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
             recent_used_at = ?23, shared_limit_group = ?24, billing_day_mode = ?25,
             checked = ?26, deleted = ?27 WHERE id = ?28",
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
                a.shared_limit_group,
                a.billing_day_mode,
                a.checked,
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
    /// `target_account_id` 与周期的 `account_id` 置 NULL（保留账单记录），
    /// 账户名下的年费（credit_fees）硬删，最后物理 DELETE 账户行。
    pub fn purge(&self, id: i64) -> Result<(), StorageError> {
        // 解绑、删子表与物理删除必须同事务：末步失败时不能留下
        // 「明细已解绑、账户还在」或「年费已删、账户还在」。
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
            "UPDATE details SET account_id = NULL WHERE account_id = ?1",
            [id],
        )?;
        conn.execute(
            "UPDATE details SET target_account_id = NULL WHERE target_account_id = ?1",
            [id],
        )?;
        // cycles.account_id 是可空硬外键（NO ACTION），不置空会让下面的 DELETE 失败。
        conn.execute(
            "UPDATE cycles SET account_id = NULL WHERE account_id = ?1",
            [id],
        )?;
        // credit_fees.account_id 是不可空硬外键，只能硬删；年费随账户消失是产品语义。
        conn.execute("DELETE FROM credit_fees WHERE account_id = ?1", [id])?;
        let n = conn.execute("DELETE FROM accounts WHERE id = ?1", [id])?;
        if n == 0 {
            return Err(not_found(id, "accounts"));
        }
        if let Some(t) = tx {
            t.commit()?;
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

    /// 按给定 id 顺序重写一批账户的 `sort`（ADR-0071，只动顺序字段）。
    ///
    /// 整批先校验后写入：id 不得重复，必须存在、未软删、同属一个账本；任一不满足
    /// 即整批拒绝，不写任何一行。组内原有 `sort` 值升序取出后按新顺序重新分配，
    /// 组外账户不动；原有值并列时从最小值起按 1 递增重编号，保证
    /// `ORDER BY sort, id` 能表达新顺序（并列会让 `id` 兜底掩盖拖动结果）。
    ///
    /// 不读取、不重算余额：`sort` 不属于任何账务口径。
    pub fn reorder(&self, account_ids: &[i64]) -> Result<(), StorageError> {
        if account_ids.is_empty() {
            return Ok(());
        }
        let mut seen = HashSet::with_capacity(account_ids.len());
        let mut rows = Vec::with_capacity(account_ids.len());
        let mut book_id: Option<i64> = None;
        for &id in account_ids {
            if !seen.insert(id) {
                return Err(StorageError::Invalid(format!("排序账户 id 重复: {id}")));
            }
            let account = self.get(id)?;
            if account.deleted {
                return Err(StorageError::Invalid(format!("已删除账户不能排序: {id}")));
            }
            match book_id {
                Some(book) if book != account.book_id => {
                    return Err(StorageError::Invalid("排序账户不属于同一账本".into()));
                }
                None => book_id = Some(account.book_id),
                _ => {}
            }
            rows.push(account);
        }
        let mut slots: Vec<i64> = rows.iter().map(|a| a.sort).collect();
        slots.sort_unstable();
        if slots.windows(2).any(|w| w[0] == w[1]) {
            let base = slots[0];
            for (i, slot) in slots.iter_mut().enumerate() {
                *slot = base.saturating_add(i as i64);
            }
        }
        // 全部校验通过后才开始写入；中途失败整批回滚。
        let tx = if self.conn.is_autocommit() {
            Some(self.conn.unchecked_transaction()?)
        } else {
            None
        };
        let conn: &Connection = match &tx {
            Some(t) => t,
            None => self.conn,
        };
        for (&id, &sort) in account_ids.iter().zip(slots.iter()) {
            conn.execute(
                "UPDATE accounts SET sort = ?1 WHERE id = ?2",
                rusqlite::params![sort, id],
            )?;
        }
        if let Some(t) = tx {
            t.commit()?;
        }
        Ok(())
    }

    /// 标记/取消账户已核对（v6；只改标记，不碰余额）。
    pub fn set_checked(&self, id: i64, checked: bool) -> Result<(), StorageError> {
        let n = self.conn.execute(
            "UPDATE accounts SET checked = ?1 WHERE id = ?2",
            rusqlite::params![checked, id],
        )?;
        if n == 0 {
            return Err(not_found(id, "accounts"));
        }
        Ok(())
    }

    /// 从期初基线 + 当前口径明细净额重算账户余额并写回 `balance_cents`，返回新余额。
    ///
    /// 规则（ADR-0039 D2/D3 + S2，余额条款经 ADR-0109 修订）：
    /// - 余额 = `opening_balance_cents` + 明细净额；
    /// - 只排软删与显式未结算预记（`is_pre=1 AND paid=0`；`paid=NULL` 按已付计入）；
    /// - 待报销支出（`detail_type=0 AND bx_state=1`）挂账不扣余额；已报销
    ///   （`bx_state=2`）与普通支出一样扣减；带有效退款子单的待报销支出（仅可能
    ///   来自 v1.91 存量或导入）也按已扣，净额与旧口径一致；
    /// - `not_include`/`is_reimburse` 不影响余额，仍入账；
    /// - 支出 `-`、收入 `+`、系统 `+`、转账双向、借贷按 `loan_role`（缺失时回退分类名）。
    pub fn recalc_balance(&self, account_id: i64) -> Result<i64, StorageError> {
        let sql = recalc_sql(refund_parent_column(self.conn)?);
        let balance: i64 = self
            .conn
            .query_row(&sql, [account_id], |r| r.get(0))
            .map_err(|e| map_no_row(e, account_id, "accounts"))?;
        Ok(balance)
    }

    /// 幂等对账：把仍按旧口径「待报销已扣余额」缓存过的账户按现行挂账口径重算。
    ///
    /// 只处理当前确有待报销支出（`deleted=0 AND detail_type=0 AND bx_state=1`）的
    /// 账户（含软删账户），无待报销时零写入；单事务重算 `balance_cents` 且绝不改
    /// `opening_balance_cents`。返回重算的账户数。
    ///
    /// v1.91 及更早把待报销支出计入了余额缓存，升级/恢复后首开调用一次即可让
    /// 余额回到「未扣」口径；确认报销时 `set_bx_state_on` 再按 `recalc_sql` 扣回。
    /// 带有效退款子单的存量待报销支出走同一公式按已扣净额重算，结果与 v1.91
    /// 旧余额一致且不再增加，确认报销时也不会双扣。
    /// 反复调用与 [`AccountRepo::recalc_balance`] 幂等，结果恒定。
    pub fn reconcile_pending_reimburse_balances(conn: &Connection) -> Result<usize, StorageError> {
        let mut ids: Vec<i64> = Vec::new();
        {
            let mut stmt = conn.prepare(
                "SELECT a.id FROM accounts a
                 WHERE EXISTS (
                     SELECT 1 FROM details d
                     WHERE d.deleted = 0
                       AND d.book_id = a.book_id
                       AND d.detail_type = 0
                       AND d.bx_state = 1
                       AND d.account_id = a.id
                 )
                 ORDER BY a.id",
            )?;
            let rows = stmt.query_map([], |r| r.get::<_, i64>(0))?;
            for row in rows {
                ids.push(row?);
            }
        }
        if ids.is_empty() {
            return Ok(0);
        }
        let tx = if conn.is_autocommit() {
            Some(conn.unchecked_transaction()?)
        } else {
            None
        };
        let inner: &Connection = match &tx {
            Some(t) => t,
            None => conn,
        };
        let repo = AccountRepo::new(inner);
        for &id in &ids {
            repo.recalc_balance(id)?;
        }
        if let Some(t) = tx {
            t.commit()?;
        }
        Ok(ids.len())
    }
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]
    use super::*;
    use crate::repo::category::CategoryRepo;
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

    /// R1b 审 B4a：账户彻底删除在最后一步失败时应整体回滚。
    ///
    /// 回归：`AccountRepo::purge` 现已用外围事务包住解绑、删子表与物理删除；
    /// 注入 DELETE 失败后，明细仍绑定账户、账户仍在、外键检查为空，
    /// 证明中途失败可全量回滚。
    #[test]
    fn r1b_b4a_account_purge_is_atomic_on_failure() {
        let conn = seeded_conn();
        let repo = AccountRepo::new(&conn);
        let aid = repo
            .insert(&Account {
                book_id: crate::seed::DEFAULT_BOOK_ID,
                name: "待删账户".into(),
                ..Default::default()
            })
            .unwrap();
        let did = DetailRepo::new(&conn)
            .insert(&Detail {
                book_id: crate::seed::DEFAULT_BOOK_ID,
                detail_type: detail_type::EXPENSE,
                time_ms: 1_000,
                amount_cents: 100,
                account_id: Some(aid),
                last_update_ms: 1_000,
                ..Default::default()
            })
            .unwrap();
        conn.execute_batch(
            "CREATE TRIGGER r1b_b4a_block_account_delete
             BEFORE DELETE ON accounts
             BEGIN SELECT RAISE(ABORT, 'r1b_b4a injected'); END;",
        )
        .unwrap();
        assert!(repo.purge(aid).is_err(), "注入失败应向上返回错误");
        let fk_violations: i64 = conn
            .prepare("PRAGMA foreign_key_check")
            .unwrap()
            .query_map([], |_| Ok(()))
            .unwrap()
            .count() as i64;
        let detail = DetailRepo::new(&conn).get(did).unwrap();
        let mut leaked = Vec::new();
        if repo.get(aid).is_err() {
            leaked.push("账户被删除".to_string());
        }
        if detail.account_id != Some(aid) {
            leaked.push(format!("明细已被解绑：account_id={:?}", detail.account_id));
        }
        if fk_violations != 0 {
            leaked.push(format!("外键检查非空：{fk_violations}"));
        }
        conn.execute_batch("DROP TRIGGER r1b_b4a_block_account_delete")
            .unwrap();
        assert!(leaked.is_empty(), "B4a 账户 purge 反例：{leaked:#?}");
    }

    /// B3 回归：账户彻底删除必须处理 v6/v7 的两条硬外键引用。
    ///
    /// `cycles.account_id` 是可空硬外键（NO ACTION），须置 NULL；
    /// `credit_fees.account_id` 是不可空硬外键，须硬删。漏处理时
    /// `DELETE FROM accounts` 会因外键失败，purge 整事务回滚。
    #[test]
    fn purge_account_clears_cycles_and_credit_fees() {
        let conn = seeded_conn();
        // seeded_conn 未开外键，这里显式打开以复现生产约束。
        conn.execute_batch("PRAGMA foreign_keys = ON;").unwrap();
        let repo = AccountRepo::new(&conn);
        let aid = repo
            .insert(&Account {
                book_id: crate::seed::DEFAULT_BOOK_ID,
                name: "待删账户".into(),
                ..Default::default()
            })
            .unwrap();
        conn.execute(
            "INSERT INTO cycles(book_id, account_id) VALUES (?1, ?2)",
            [crate::seed::DEFAULT_BOOK_ID, aid],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO credit_fees(account_id, type, value_count, value_cents, start_ms, deleted)
             VALUES (?1, 0, 1, 100, 1, 0)",
            [aid],
        )
        .unwrap();

        repo.purge(aid).unwrap();

        assert!(matches!(
            repo.get(aid),
            Err(StorageError::NotFound(_, "accounts"))
        ));
        let cycles_left: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM cycles WHERE account_id = ?1",
                [aid],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(cycles_left, 0, "周期应解绑为 NULL 而非残留引用");
        let fees_left: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM credit_fees WHERE account_id = ?1",
                [aid],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(fees_left, 0, "年费应随账户硬删");
        let mut fk = conn.prepare("PRAGMA foreign_key_check").unwrap();
        assert_eq!(
            fk.query_map([], |_| Ok(())).unwrap().count(),
            0,
            "账户 purge 后不得残留悬挂外键"
        );
    }

    /// R1b 审 B4b 反例：借贷方向按分类名判定，改名/清空分类会让余额跳变。
    ///
    /// 现状（锁定反例）：`recalc_sql` 用 `c.name` 匹配“借入/借出/还款/收款”；
    /// 分类改名或 `category_id` 置空后，同一笔借贷的贡献从 ±amount 变为 0。
    /// 方向契约属 S0–S2，本用例先固定行为。
    #[test]
    fn r1b_b4b_loan_direction_follows_category_name() {
        let conn = seeded_conn();
        let repo = AccountRepo::new(&conn);
        let acc = crate::seed::DEFAULT_ACCOUNT_ID;
        let cat = CategoryRepo::new(&conn)
            .find_category_by_name(crate::seed::DEFAULT_BOOK_ID, crate::seed::BORROW_IN)
            .unwrap()
            .unwrap();
        DetailRepo::new(&conn)
            .insert(&Detail {
                book_id: crate::seed::DEFAULT_BOOK_ID,
                detail_type: detail_type::BORROW,
                time_ms: 1_000,
                amount_cents: 50_000,
                account_id: Some(acc),
                group_id: Some(cat.group_id),
                category_id: Some(cat.id),
                last_update_ms: 1_000,
                ..Default::default()
            })
            .unwrap();
        let before = repo.recalc_balance(acc).unwrap();
        // 只改显示名，不改任何金额与关联。
        let mut renamed = cat.clone();
        renamed.name = "借入（改名）".into();
        CategoryRepo::new(&conn).update_category(&renamed).unwrap();
        let after_rename = repo.recalc_balance(acc).unwrap();
        conn.execute("UPDATE details SET category_id = NULL", [])
            .unwrap();
        let after_clear = repo.recalc_balance(acc).unwrap();
        let mut leaked = Vec::new();
        if after_rename != before {
            leaked.push(format!(
                "分类改名后余额跳变：before={before} after={after_rename}"
            ));
        }
        if after_clear != before {
            leaked.push(format!(
                "清空分类后余额跳变：before={before} after={after_clear}"
            ));
        }
        assert!(leaked.is_empty(), "B4b 借贷方向反例：{leaked:#?}");
    }

    /// R1b 审 B4b 反例：双账户借贷两端同号，账户合计凭空增加。
    #[test]
    fn r1b_b4b_two_sided_loan_is_not_double_counted() {
        let conn = seeded_conn();
        let repo = AccountRepo::new(&conn);
        let a = crate::seed::DEFAULT_ACCOUNT_ID;
        let b = repo
            .insert(&Account {
                book_id: crate::seed::DEFAULT_BOOK_ID,
                name: "对方账户".into(),
                ..Default::default()
            })
            .unwrap();
        let cat = CategoryRepo::new(&conn)
            .find_category_by_name(crate::seed::DEFAULT_BOOK_ID, crate::seed::BORROW_IN)
            .unwrap()
            .unwrap();
        let before_a = repo.get(a).unwrap().balance_cents;
        let before_b = repo.get(b).unwrap().balance_cents;
        DetailRepo::new(&conn)
            .insert(&Detail {
                book_id: crate::seed::DEFAULT_BOOK_ID,
                detail_type: detail_type::BORROW,
                time_ms: 1_000,
                amount_cents: 10_000,
                account_id: Some(a),
                target_account_id: Some(b),
                group_id: Some(cat.group_id),
                category_id: Some(cat.id),
                last_update_ms: 1_000,
                ..Default::default()
            })
            .unwrap();
        let after_a = repo.recalc_balance(a).unwrap();
        let after_b = repo.recalc_balance(b).unwrap();
        let delta = (after_a - before_a) + (after_b - before_b);
        assert_eq!(
            delta, 0,
            "双账户借贷两端合计变化={delta}（a {before_a}→{after_a}，b {before_b}→{after_b}）"
        );
    }

    /// 测试用账户：指定分组、排序、余额。
    fn account_of(repo: &AccountRepo<'_>, name: &str, kind: i32, sort: i64) -> i64 {
        repo.insert(&Account {
            book_id: crate::seed::DEFAULT_BOOK_ID,
            name: name.into(),
            kind,
            balance_cents: 10_000,
            opening_balance_cents: 10_000,
            sort,
            ..Default::default()
        })
        .unwrap()
    }

    /// ADR-0071：重排后组内按新 sort 返回；只动 sort，余额 / 期初 / 条数 / 组外账户不变。
    #[test]
    fn reorder_rewrites_only_sort_within_batch() {
        let conn = seeded_conn();
        let repo = AccountRepo::new(&conn);
        // 同一分组（kind=4 投资）三个账户，另有别组账户夹在中间。
        let a = account_of(&repo, "A", 4, 10);
        let b = account_of(&repo, "B", 4, 20);
        let c = account_of(&repo, "C", 4, 30);
        let other = account_of(&repo, "Other", 2, 15);

        let before: Vec<(i64, i64, i64, i64)> = repo
            .list_by_book(crate::seed::DEFAULT_BOOK_ID)
            .unwrap()
            .iter()
            .map(|x| (x.id, x.sort, x.balance_cents, x.opening_balance_cents))
            .collect();
        let net_before: i64 = repo
            .list_by_book(crate::seed::DEFAULT_BOOK_ID)
            .unwrap()
            .iter()
            .filter(|x| x.include_in_net)
            .map(|x| x.balance_cents)
            .sum();

        repo.reorder(&[c, a, b]).unwrap();

        let after = repo.list_by_book(crate::seed::DEFAULT_BOOK_ID).unwrap();
        let group_order: Vec<i64> = after.iter().filter(|x| x.kind == 4).map(|x| x.id).collect();
        assert_eq!(group_order, vec![c, a, b], "组内应按新顺序返回");
        let group_slots: Vec<i64> = after
            .iter()
            .filter(|x| x.kind == 4)
            .map(|x| x.sort)
            .collect();
        assert_eq!(group_slots, vec![10, 20, 30], "它们原有的 sort 值集合不变");

        // 组外账户的 sort 与余额不动。
        let other_after = repo.get(other).unwrap();
        assert_eq!(other_after.sort, 15);
        // 条数、每行金额与期初、净资产合计不变。
        assert_eq!(after.len(), before.len());
        for (id, _sort, balance, opening) in before {
            let now = repo.get(id).unwrap();
            assert_eq!(now.balance_cents, balance, "账户 {id} 余额被改动");
            assert_eq!(now.opening_balance_cents, opening, "账户 {id} 期初被改动");
        }
        let net_after: i64 = after
            .iter()
            .filter(|x| x.include_in_net)
            .map(|x| x.balance_cents)
            .sum();
        assert_eq!(net_after, net_before, "净资产合计不变");
    }

    /// ADR-0071：历史数据 sort 并列时按 1 递增重编号，保证 `ORDER BY sort, id` 表达新顺序。
    #[test]
    fn reorder_resolves_tied_sort_values() {
        let conn = seeded_conn();
        let repo = AccountRepo::new(&conn);
        let d = account_of(&repo, "D", 5, 7);
        let e = account_of(&repo, "E", 5, 7);

        repo.reorder(&[e, d]).unwrap();

        let rows: Vec<(i64, i64)> = repo
            .list_by_book(crate::seed::DEFAULT_BOOK_ID)
            .unwrap()
            .iter()
            .filter(|x| x.kind == 5)
            .map(|x| (x.id, x.sort))
            .collect();
        assert_eq!(rows, vec![(e, 7), (d, 8)]);
    }

    /// ADR-0071：非法批次（重复 / 不存在 / 已删 / 跨账本）整批拒绝，原顺序不变。
    #[test]
    fn reorder_rejects_invalid_batch_without_writing() {
        let conn = seeded_conn();
        let repo = AccountRepo::new(&conn);
        let a = account_of(&repo, "A", 4, 10);
        let b = account_of(&repo, "B", 4, 20);
        let other_book = crate::seed::DEFAULT_BOOK_ID + 1;
        conn.execute(
            "INSERT INTO books(id, name, currency_id) VALUES (?1, 'Second', 0)",
            [other_book],
        )
        .unwrap();
        let foreign = repo
            .insert(&Account {
                book_id: other_book,
                name: "Foreign".into(),
                kind: 4,
                sort: 30,
                ..Default::default()
            })
            .unwrap();

        assert!(repo.reorder(&[a, a]).is_err(), "重复 id 应拒绝");
        assert!(repo.reorder(&[a, 999_999]).is_err(), "不存在的 id 应拒绝");
        repo.soft_delete(b).unwrap();
        assert!(repo.reorder(&[a, b]).is_err(), "已删除账户应拒绝");
        repo.restore(b).unwrap();
        assert!(repo.reorder(&[a, foreign]).is_err(), "跨账本批次应拒绝");

        // 以上任一次拒绝都不得改动任何一行。
        assert_eq!(repo.get(a).unwrap().sort, 10);
        assert_eq!(repo.get(b).unwrap().sort, 20);
        assert_eq!(repo.get(foreign).unwrap().sort, 30);
        let order: Vec<i64> = repo
            .list_by_book(crate::seed::DEFAULT_BOOK_ID)
            .unwrap()
            .iter()
            .filter(|x| x.kind == 4)
            .map(|x| x.id)
            .collect();
        assert_eq!(order, vec![a, b], "原顺序应保持不变");
    }

    #[test]
    fn replay_balances_skips_zero_sign_borrow_rows() {
        let conn = seeded_conn();
        let book = crate::seed::DEFAULT_BOOK_ID;
        let acc = crate::seed::DEFAULT_ACCOUNT_ID;
        conn.execute(
            "INSERT INTO details(book_id, detail_type, from_src, time_ms, amount_cents, account_id,
                category_id, loan_role, deleted)
             VALUES (?1, 3, 0, 1000, 5000, ?2, NULL, NULL, 0)",
            rusqlite::params![book, acc],
        )
        .unwrap();
        // recalc_balance 与 replay_balances 均必须将无角色无分类的借贷视为 0（不加也不减）
        let bal = AccountRepo::new(&conn).recalc_balance(acc).unwrap();
        assert_eq!(bal, 0);
        let replayed = replay_balances(&conn, Some(book)).unwrap();
        assert!(replayed >= 1);
    }
}
