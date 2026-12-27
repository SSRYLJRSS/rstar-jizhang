//! `api_impl::link` — 由 `api.rs` 薄转发调用；公开 DTO/签名见 [`crate::api`]。

use super::core::{with_checked_tx_on, with_writable_book, with_writable_book_resolved};
use crate::api::*;
use crate::fx;
use rstar_storage::repo::AccountRepo;
use rstar_storage::repo::DetailLinkRepo;
use rstar_storage::repo::DetailRepo;
use rstar_storage::StorageError;
use rusqlite::Connection;

/// 某账本下未删关联（含笔数与收支合计）。
pub(crate) fn list_detail_links(book_id: i64) -> Result<Vec<DetailLinkDto>, BridgeError> {
    with_conn(|conn| list_detail_links_on(conn, book_id))
}

/// 连接级 [`list_detail_links`]。
pub(crate) fn list_detail_links_on(
    conn: &Connection,
    book_id: i64,
) -> Result<Vec<DetailLinkDto>, StorageError> {
    let repo = DetailLinkRepo::new(conn);
    let mut out = Vec::new();
    for link in repo.list_by_book(book_id)? {
        let (count, income, expense) = repo.summary(link.id)?;
        out.push(DetailLinkDto {
            id: link.id,
            book_id: link.book_id,
            name: link.name,
            detail_count: count,
            income_cents: income,
            expense_cents: expense,
        });
    }
    Ok(out)
}

/// 新建关联，返回 id。
pub(crate) fn create_detail_link(book_id: i64, name: String) -> Result<i64, BridgeError> {
    with_writable_book(book_id, |tx| DetailLinkRepo::new(tx).insert(book_id, &name))
}

/// 关联所属账本（不存在 → `NotFound`）。
pub(crate) fn detail_link_book_id(conn: &Connection, id: i64) -> Result<i64, StorageError> {
    conn.query_row(
        "SELECT book_id FROM detail_links WHERE id = ?1",
        [id],
        |r| r.get(0),
    )
    .map_err(|e| match e {
        rusqlite::Error::QueryReturnedNoRows => StorageError::NotFound(id, "detail_links"),
        other => other.into(),
    })
}

/// 关联改名。
pub(crate) fn rename_detail_link(id: i64, name: String) -> Result<(), BridgeError> {
    with_writable_book_resolved(
        |conn| detail_link_book_id(conn, id),
        |tx| DetailLinkRepo::new(tx).rename(id, &name),
    )
}

/// 软删关联（成员解绑，明细保留）。
pub(crate) fn delete_detail_link(id: i64) -> Result<(), BridgeError> {
    with_writable_book_resolved(
        |conn| detail_link_book_id(conn, id),
        |tx| DetailLinkRepo::new(tx).soft_delete(id),
    )
}

/// 把明细加入关联（单事务）。
pub(crate) fn add_details_to_link(link_id: i64, detail_ids: Vec<i64>) -> Result<(), BridgeError> {
    with_writable_book_resolved(
        |conn| detail_link_book_id(conn, link_id),
        |tx| DetailLinkRepo::new(tx).add_details(link_id, &detail_ids),
    )
}

/// 从关联移除明细。
pub(crate) fn remove_details_from_link(detail_ids: Vec<i64>) -> Result<(), BridgeError> {
    with_conn(|conn| {
        with_checked_tx_on(
            conn,
            |conn| {
                let mut checked_books = std::collections::HashSet::new();
                for &id in &detail_ids {
                    let book_id = DetailRepo::new(conn).get(id)?.book_id;
                    if checked_books.insert(book_id) {
                        fx::ensure_book_writable(conn, book_id)?;
                    }
                }
                Ok(())
            },
            |tx| DetailLinkRepo::new(tx).remove_details(&detail_ids),
        )
    })
}

/// 关联内明细（渲染 DTO；按时间倒序）。
pub(crate) fn list_link_details(link_id: i64) -> Result<Vec<DetailDto>, BridgeError> {
    with_conn(|conn| {
        let details = DetailLinkRepo::new(conn).list_details(link_id)?;
        detail_dtos(conn, &details)
    })
}

/// 设置账户「已核对」标记（只改标记，不碰余额）。
pub(crate) fn set_account_checked(account_id: i64, checked: bool) -> Result<(), BridgeError> {
    with_writable_book_resolved(
        |conn| Ok(AccountRepo::new(conn).get(account_id)?.book_id),
        |tx| AccountRepo::new(tx).set_checked(account_id, checked),
    )
}

/// 批量设置明细「已核对」标记（单事务；只改标记，不影响金额与余额）。
pub(crate) fn set_details_checked(detail_ids: Vec<i64>, checked: bool) -> Result<(), BridgeError> {
    with_conn(|conn| set_details_checked_on(conn, &detail_ids, checked))
}

/// 连接级 [`set_details_checked`]。
pub(crate) fn set_details_checked_on(
    conn: &Connection,
    ids: &[i64],
    checked: bool,
) -> Result<(), StorageError> {
    if ids.is_empty() {
        return Err(StorageError::Invalid("未选择明细".into()));
    }
    with_checked_tx_on(
        conn,
        |conn| {
            let first = DetailRepo::new(conn).get(ids[0])?;
            if first.deleted {
                return Err(StorageError::NotFound(ids[0], "details"));
            }
            fx::ensure_book_writable(conn, first.book_id).map(|_| ())
        },
        |tx| {
            let mut target_book: Option<i64> = None;
            for id in ids {
                let d = DetailRepo::new(tx).get(*id)?;
                if d.deleted {
                    return Err(StorageError::NotFound(*id, "details"));
                }
                match target_book {
                    None => target_book = Some(d.book_id),
                    Some(b) if b != d.book_id => {
                        return Err(StorageError::Invalid("不能跨账本批量设置核对状态".into()));
                    }
                    Some(_) => {}
                }
                tx.execute(
                    "UPDATE details SET checked = ?1 WHERE id = ?2 AND deleted = 0",
                    rusqlite::params![checked, id],
                )?;
            }
            Ok(())
        },
    )
}
