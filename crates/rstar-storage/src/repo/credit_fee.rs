//! 信用卡年费（v6 `credit_fees`）：每个账户至多一条未删记录。
//!
//! 只保存规则，不自动生成账单。`fee_type`：0 = 固定年费（`value_cents`），
//! 1 = 刷 `value_count` 次免年费，2 = 累计 `value_cents` 金额免，
//! 3 = 交易 `value_count` 个月免。

use rusqlite::Connection;

use crate::repo::{map_no_row, not_found};
use crate::StorageError;

/// 信用卡年费规则。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct CreditFee {
    /// 主键；插入时忽略
    pub id: i64,
    /// 信用卡账户
    pub account_id: i64,
    /// 规则类型（0固定金额/1刷卡次数免）
    pub fee_type: i32,
    /// 次数（type=1）
    pub value_count: i32,
    /// 年费金额（分；type=0）
    pub value_cents: i64,
    /// 起算时间（毫秒；可空 = 开户/创建时间）
    pub start_ms: Option<i64>,
    /// 软删标记
    pub deleted: bool,
}

/// 年费仓储。
pub struct CreditFeeRepo<'a> {
    conn: &'a Connection,
}

impl<'a> CreditFeeRepo<'a> {
    /// 基于连接构造。
    pub fn new(conn: &'a Connection) -> Self {
        Self { conn }
    }

    fn map(row: &rusqlite::Row) -> rusqlite::Result<CreditFee> {
        Ok(CreditFee {
            id: row.get("id")?,
            account_id: row.get("account_id")?,
            fee_type: row.get("type")?,
            value_count: row.get("value_count")?,
            value_cents: row.get("value_cents")?,
            start_ms: row.get("start_ms")?,
            deleted: row.get("deleted")?,
        })
    }

    fn validate(f: &CreditFee) -> Result<(), StorageError> {
        if f.account_id <= 0 {
            return Err(StorageError::Invalid("年费缺少账户".into()));
        }
        if !(0..=3).contains(&f.fee_type) {
            return Err(StorageError::Invalid("年费类型只能是 0..3".into()));
        }
        if f.value_count < 0 || f.value_cents < 0 {
            return Err(StorageError::Invalid("年费次数/金额不能为负".into()));
        }
        // 0 固定金额 / 2 累计金额用 value_cents；1 刷次数 / 3 交易月数用 value_count。
        if matches!(f.fee_type, 0 | 2) && f.value_cents == 0 {
            return Err(StorageError::Invalid("年费金额必须大于 0".into()));
        }
        if matches!(f.fee_type, 1 | 3) && f.value_count == 0 {
            return Err(StorageError::Invalid("免年费次数/月数必须大于 0".into()));
        }
        Ok(())
    }

    /// 取账户当前未删年费（无 = `None`）。
    pub fn find_by_account(&self, account_id: i64) -> Result<Option<CreditFee>, StorageError> {
        let mut stmt = self
            .conn
            .prepare("SELECT * FROM credit_fees WHERE account_id = ?1 AND deleted = 0 LIMIT 1")?;
        let mut rows = stmt.query_map([account_id], Self::map)?;
        rows.next().transpose().map_err(Into::into)
    }

    /// 按主键取（含软删）。
    pub fn get(&self, id: i64) -> Result<CreditFee, StorageError> {
        self.conn
            .query_row("SELECT * FROM credit_fees WHERE id = ?1", [id], Self::map)
            .map_err(|e| map_no_row(e, id, "credit_fees"))
    }

    /// 保存账户年费（单事务：软删旧记录后插入新记录），返回新 id。
    pub fn save(&self, fee: &CreditFee) -> Result<i64, StorageError> {
        Self::validate(fee)?;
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
            "UPDATE credit_fees SET deleted = 1 WHERE account_id = ?1 AND deleted = 0",
            [fee.account_id],
        )?;
        conn.execute(
            "INSERT INTO credit_fees(account_id, type, value_count, value_cents, start_ms, deleted)
             VALUES (?1, ?2, ?3, ?4, ?5, 0)",
            rusqlite::params![
                fee.account_id,
                fee.fee_type,
                fee.value_count,
                fee.value_cents,
                fee.start_ms
            ],
        )?;
        let id = conn.last_insert_rowid();
        if let Some(tx) = tx {
            tx.commit()?;
        }
        Ok(id)
    }

    /// 删除账户年费（软删）。
    pub fn soft_delete(&self, id: i64) -> Result<(), StorageError> {
        let n = self.conn.execute(
            "UPDATE credit_fees SET deleted = 1 WHERE id = ?1 AND deleted = 0",
            [id],
        )?;
        if n == 0 {
            return Err(not_found(id, "credit_fees"));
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
    fn save_replaces_previous_rule() {
        let conn = seeded_conn();
        let repo = CreditFeeRepo::new(&conn);
        let account = crate::seed::DEFAULT_ACCOUNT_ID;
        let first = repo
            .save(&CreditFee {
                account_id: account,
                fee_type: 0,
                value_cents: 20_000,
                ..Default::default()
            })
            .unwrap();
        let second = repo
            .save(&CreditFee {
                account_id: account,
                fee_type: 1,
                value_count: 6,
                ..Default::default()
            })
            .unwrap();
        assert_ne!(first, second);
        let current = repo.find_by_account(account).unwrap().unwrap();
        assert_eq!(current.id, second);
        assert_eq!(current.fee_type, 1);
        // 旧记录保留但已软删
        assert!(repo.get(first).unwrap().deleted);
        repo.soft_delete(second).unwrap();
        assert!(repo.find_by_account(account).unwrap().is_none());
    }

    #[test]
    fn rejects_invalid_rules() {
        let conn = seeded_conn();
        let repo = CreditFeeRepo::new(&conn);
        assert!(repo
            .save(&CreditFee {
                account_id: 0,
                ..Default::default()
            })
            .is_err());
        assert!(repo
            .save(&CreditFee {
                account_id: 1,
                fee_type: 2,
                ..Default::default()
            })
            .is_err());
        assert!(repo
            .save(&CreditFee {
                account_id: 1,
                fee_type: 0,
                value_cents: 0,
                ..Default::default()
            })
            .is_err());
        assert!(repo
            .save(&CreditFee {
                account_id: 1,
                fee_type: 1,
                value_count: 0,
                ..Default::default()
            })
            .is_err());
    }
}
