//! `api_impl::credit_fee` — 由 `api.rs` 薄转发调用；公开 DTO/签名见 [`crate::api`]。

use super::core::with_writable_book_resolved;
use crate::api::*;
use rstar_storage::repo::AccountRepo;
use rstar_storage::repo::CreditFee;
use rstar_storage::repo::CreditFeeRepo;
use rstar_storage::timeutil::civil_from_days;
use rstar_storage::timeutil::DAY_MS;
use rstar_storage::StorageError;
use rusqlite::Connection;

/// 账户当前年费规则（无 = `None`）。
pub(crate) fn get_credit_fee(account_id: i64) -> Result<Option<CreditFeeDto>, BridgeError> {
    with_conn(|conn| {
        Ok(CreditFeeRepo::new(conn)
            .find_by_account(account_id)?
            .map(|f| CreditFeeDto {
                id: f.id,
                account_id: f.account_id,
                fee_type: i64::from(f.fee_type),
                value_count: i64::from(f.value_count),
                value_cents: f.value_cents,
                start_ms: f.start_ms.unwrap_or(0),
            }))
    })
}

/// 保存年费规则（同账户旧规则自动软删），返回新 id。
pub(crate) fn save_credit_fee(
    account_id: i64,
    fee_type: i64,
    value_count: i64,
    value_cents: i64,
    start_ms: i64,
) -> Result<i64, BridgeError> {
    with_writable_book_resolved(
        |conn| Ok(AccountRepo::new(conn).get(account_id)?.book_id),
        |tx| {
            let account = AccountRepo::new(tx).get(account_id)?;
            if account.kind != 2 {
                return Err(StorageError::Invalid("只有信用卡账户可以设置年费".into()));
            }
            if !(0..=3).contains(&fee_type) {
                return Err(StorageError::Invalid("非法年费类型".into()));
            }
            if value_count < 0 || value_cents < 0 {
                return Err(StorageError::Invalid("年费次数/金额不能为负".into()));
            }
            match fee_type {
                0 if value_cents <= 0 => {
                    return Err(StorageError::Invalid("固定年费金额必须大于 0".into()))
                }
                1 | 3 if value_count <= 0 => {
                    return Err(StorageError::Invalid("免年费次数/月数必须大于 0".into()))
                }
                2 if value_cents <= 0 => {
                    return Err(StorageError::Invalid("累计金额必须大于 0".into()))
                }
                _ => {}
            }
            CreditFeeRepo::new(tx).save(&CreditFee {
                account_id,
                fee_type: i32::try_from(fee_type)
                    .map_err(|_| StorageError::Invalid("非法年费类型".into()))?,
                value_count: i32::try_from(value_count)
                    .map_err(|_| StorageError::Invalid("非法免年费次数".into()))?,
                value_cents,
                start_ms: (start_ms > 0).then_some(start_ms),
                ..Default::default()
            })
        },
    )
}

/// 计算某账户在窗口内的年费达标进度。
pub(crate) fn credit_fee_progress(
    account_id: i64,
    start_ms: i64,
    end_ms: i64,
    utc_offset_ms: i64,
) -> Result<CreditFeeProgressDto, BridgeError> {
    with_conn(|conn| credit_fee_progress_on(conn, account_id, start_ms, end_ms, utc_offset_ms))
}

/// 连接级 [`credit_fee_progress`]。
pub(crate) fn credit_fee_progress_on(
    conn: &Connection,
    account_id: i64,
    start_ms: i64,
    end_ms: i64,
    utc_offset_ms: i64,
) -> Result<CreditFeeProgressDto, StorageError> {
    let Some(fee) = CreditFeeRepo::new(conn).find_by_account(account_id)? else {
        return Ok(CreditFeeProgressDto {
            fee_type: -1,
            current: 0,
            target: 0,
            met: false,
        });
    };
    let start = if start_ms > 0 { start_ms } else { 0 };
    let end = if end_ms > start {
        end_ms
    } else {
        start + 366 * DAY_MS
    };
    // A03: 固定有效消费谓词（fee_type 1/2/3 统一口径）
    let mut stmt = conn.prepare(
        "SELECT time_ms, amount_cents FROM details
         WHERE deleted = 0 AND detail_type = 0 AND account_id = ?1
           AND from_src <> 5 AND NOT (is_pre = 1 AND COALESCE(paid, 1) = 0)
           AND not_include = 0 AND bx_state = 0
           AND time_ms >= ?2 AND time_ms < ?3",
    )?;
    let rows = stmt.query_map(rusqlite::params![account_id, start, end], |r| {
        Ok((r.get::<_, i64>(0)?, r.get::<_, i64>(1)?))
    })?;
    let mut count = 0i64;
    let mut amount = 0i64;
    let mut months = std::collections::HashSet::new();
    for row in rows {
        let (time_ms, cents) = row?;
        count += 1;
        amount += cents.abs();
        let local = time_ms + utc_offset_ms;
        let (y, m, _) = civil_from_days(local.div_euclid(DAY_MS));
        months.insert(i64::from(y) * 12 + i64::from(m));
    }
    let (current, target) = match fee.fee_type {
        1 => (count, i64::from(fee.value_count)),
        2 => (amount, fee.value_cents),
        3 => (months.len() as i64, i64::from(fee.value_count)),
        _ => (0, fee.value_cents),
    };
    Ok(CreditFeeProgressDto {
        fee_type: i64::from(fee.fee_type),
        current,
        target,
        met: target > 0 && current >= target,
    })
}

/// 删除账户年费规则（软删当前未删规则）。
pub(crate) fn delete_credit_fee(account_id: i64) -> Result<(), BridgeError> {
    with_writable_book_resolved(
        |conn| Ok(AccountRepo::new(conn).get(account_id)?.book_id),
        |tx| {
            let repo = CreditFeeRepo::new(tx);
            if let Some(f) = repo.find_by_account(account_id)? {
                repo.soft_delete(f.id)?;
            }
            Ok(())
        },
    )
}
