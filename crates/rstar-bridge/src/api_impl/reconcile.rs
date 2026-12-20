//! `api_impl::reconcile` — 由 `api.rs` 薄转发调用；公开 DTO/签名见 [`crate::api`]。

use super::core::with_writable_book_on;
use crate::api::*;
use rstar_core::detail_type;
use rstar_storage::repo::AccountRepo;
use rstar_storage::repo::Detail;
use rstar_storage::repo::DetailRepo;
use rstar_storage::seed::RMB_ID;
use rstar_storage::StorageError;
use rusqlite::Connection;

/// 账户对账：把余额校准到实际值，差额落一条系统明细（`from_src=7`）。
///
/// 返回差额（实际 − 账面；正 = 少记，负 = 多记）。差额为 0 时不落明细，
/// 仍会把账户标记为已核对。余额重算与标记在同一事务内。
/// 连接级 `reconcile_account`（已移除零调用 FRB 导出，保留内部实现）。
#[cfg_attr(not(test), allow(dead_code))]
pub(crate) fn reconcile_account_on(
    conn: &Connection,
    account_id: i64,
    actual_balance_cents: i64,
    now_ms: i64,
) -> Result<i64, StorageError> {
    let account = AccountRepo::new(conn).get(account_id)?;
    if account.deleted {
        return Err(StorageError::Invalid("账户已删除".into()));
    }
    with_writable_book_on(conn, account.book_id, |tx| {
        let current = AccountRepo::new(tx).recalc_balance(account_id)?;
        let diff = actual_balance_cents - current;
        if diff != 0 {
            let id = DetailRepo::new(tx).insert(&Detail {
                book_id: account.book_id,
                detail_type: detail_type::SYSTEM,
                from_src: 7, // 原 App「对账差额/漏记款」来源
                time_ms: now_ms,
                amount_cents: diff,
                currency_id: RMB_ID,
                currency_rate_x1000: 1000,
                account_id: Some(account_id),
                remark: Some("对账差额".into()),
                not_include: true,
                last_update_ms: now_ms,
                ..Default::default()
            })?;
            DetailRepo::new(tx).set_currency_snapshot(id, 100_000_000, "", "identity", false)?;
            AccountRepo::new(tx).recalc_balance(account_id)?;
        }
        AccountRepo::new(tx).set_checked(account_id, true)?;
        Ok(diff)
    })
}

/// 对账 v2：调整最近一条对账差额（`from_src=7`）而不是不断追加新行。
///
/// 返回本次差额（实际 − 调整前账面）。无历史差额行时退化为新增一条。
pub(crate) fn reconcile_account_v2(
    account_id: i64,
    actual_balance_cents: i64,
    now_ms: i64,
) -> Result<i64, BridgeError> {
    with_conn(|conn| reconcile_account_v2_on(conn, account_id, actual_balance_cents, now_ms))
}

/// 连接级 [`reconcile_account_v2`]。
pub(crate) fn reconcile_account_v2_on(
    conn: &Connection,
    account_id: i64,
    actual_balance_cents: i64,
    now_ms: i64,
) -> Result<i64, StorageError> {
    let account = AccountRepo::new(conn).get(account_id)?;
    if account.deleted {
        return Err(StorageError::Invalid("账户已删除".into()));
    }
    with_writable_book_on(conn, account.book_id, |tx| {
        let current = AccountRepo::new(tx).recalc_balance(account_id)?;
        let diff = actual_balance_cents - current;
        let existing: Option<i64> = tx
            .query_row(
                "SELECT id FROM details
                 WHERE account_id = ?1 AND from_src = 7 AND deleted = 0
                 ORDER BY time_ms DESC, id DESC LIMIT 1",
                [account_id],
                |row| row.get(0),
            )
            .ok();
        match existing {
            Some(id) if diff != 0 => {
                let repo = DetailRepo::new(tx);
                let mut d = repo.get(id)?;
                d.amount_cents += diff;
                d.last_update_ms = now_ms;
                if d.amount_cents == 0 {
                    repo.soft_delete(id)?;
                } else {
                    repo.update(&d)?;
                }
            }
            None if diff != 0 => {
                let id = DetailRepo::new(tx).insert(&Detail {
                    book_id: account.book_id,
                    detail_type: detail_type::SYSTEM,
                    from_src: 7,
                    time_ms: now_ms,
                    amount_cents: diff,
                    currency_id: RMB_ID,
                    currency_rate_x1000: 1000,
                    account_id: Some(account_id),
                    remark: Some("对账差额".into()),
                    not_include: true,
                    last_update_ms: now_ms,
                    ..Default::default()
                })?;
                DetailRepo::new(tx).set_currency_snapshot(
                    id,
                    100_000_000,
                    "",
                    "identity",
                    false,
                )?;
            }
            _ => {}
        }
        AccountRepo::new(tx).recalc_balance(account_id)?;
        AccountRepo::new(tx).set_checked(account_id, true)?;
        Ok(diff)
    })
}

/// 撤销最近一次对账（软删最近的差额行并重算余额）。
pub(crate) fn undo_reconcile(account_id: i64) -> Result<i64, BridgeError> {
    with_conn(|conn| undo_reconcile_on(conn, account_id))
}

/// 连接级 [`undo_reconcile`]。
pub(crate) fn undo_reconcile_on(conn: &Connection, account_id: i64) -> Result<i64, StorageError> {
    let book_id = AccountRepo::new(conn).get(account_id)?.book_id;
    with_writable_book_on(conn, book_id, |tx| {
        let existing: Option<(i64, i64)> = tx
            .query_row(
                "SELECT id, amount_cents FROM details
                 WHERE account_id = ?1 AND from_src = 7 AND deleted = 0
                 ORDER BY time_ms DESC, id DESC LIMIT 1",
                [account_id],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .ok();
        let Some((id, amount)) = existing else {
            return Err(StorageError::Invalid("没有可撤销的对账差额".into()));
        };
        DetailRepo::new(tx).soft_delete(id)?;
        AccountRepo::new(tx).recalc_balance(account_id)?;
        AccountRepo::new(tx).set_checked(account_id, false)?;
        Ok(amount)
    })
}
