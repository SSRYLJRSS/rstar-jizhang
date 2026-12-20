//! `api.rs` 共享写门/事务中间件（CT-23）。
//!
//! 所有账本写入口共用同一条门链，避免各自拼接锁、写门与事务时漏步或改口径：
//!
//! 1. [`with_writable_book`] / [`with_writable_book_resolved`] 从公开入口进入：
//!    `with_conn` 负责恢复门读锁、`PENDING_MIGRATION` 闸门与全局连接互斥锁；
//! 2. 解析/拿到 `book_id` 后调用 [`with_writable_book_on`]：先 `fx::ensure_book_writable`
//!    再在单事务内执行闭包；
//! 3. 已在事务中的调用（嵌套写或调用方自持事务）由 [`with_autocommit_tx_on`] 复用外层事务，
//!    绝不开启嵌套事务；外层失败时一并回滚。
//!
//! 需要自定义写门规则的入口（回收站 `RECYCLE_TAB_BOOK` 豁免、跨账本迁移的源/目标
//! 双写门与错误码映射）使用 [`with_autocommit_tx_on`] + 显式门校验，保持原有错误顺序与
//! 提交后边车处理语义。

use rusqlite::Connection;

use rstar_storage::StorageError;

use crate::api::BridgeError;
use crate::fx;

/// 在连接级开启或复用事务：连接处于自动提交时开单事务，成功后提交；失败时事务
/// 守卫析构回滚。连接已有未提交事务时直接复用，不嵌套 `BEGIN`。
///
/// 先借用 `&Connection` 再进入闭包是为了让事务守卫在闭包返回 `Err` 时自然回滚，
/// 不手动 `ROLLBACK`。
pub(crate) fn with_autocommit_tx_on<T>(
    conn: &Connection,
    f: impl FnOnce(&Connection) -> Result<T, StorageError>,
) -> Result<T, StorageError> {
    if !conn.is_autocommit() {
        return f(conn);
    }
    let tx = conn.unchecked_transaction()?;
    let out = f(&tx)?;
    tx.commit()?;
    Ok(out)
}

/// 单账本写门事务（连接级）：`ensure_book_writable` 在开事务前校验，写门拒绝时
/// 不留下空事务；通过后在单事务内执行 `f`，已在事务中则复用外层事务。
pub(crate) fn with_writable_book_on<T>(
    conn: &Connection,
    book_id: i64,
    f: impl FnOnce(&Connection) -> Result<T, StorageError>,
) -> Result<T, StorageError> {
    fx::ensure_book_writable(conn, book_id)?;
    with_autocommit_tx_on(conn, f)
}

/// 单账本写门事务（连接级，保留写门返回的 `Book` 供调用方读取币种/月起算日等）。
pub(crate) fn with_writable_book_value_on<T>(
    conn: &Connection,
    book_id: i64,
    f: impl FnOnce(&rstar_storage::repo::Book, &Connection) -> Result<T, StorageError>,
) -> Result<T, StorageError> {
    let book = fx::ensure_book_writable(conn, book_id)?;
    with_autocommit_tx_on(conn, |tx| f(&book, tx))
}

/// 统一写门入口：串恢复门读锁 + `PENDING_MIGRATION` + 全局连接锁 + 写门 + 单事务。
pub(crate) fn with_writable_book<T>(
    book_id: i64,
    f: impl FnOnce(&Connection) -> Result<T, StorageError>,
) -> Result<T, BridgeError> {
    crate::api::with_conn(|conn| with_writable_book_on(conn, book_id, f))
}

/// 入口只持有记录 id 时使用：先在连接上解析所属账本，再走统一写门与单事务。
///
/// 解析本身仍处于恢复门读锁、待迁移闸门与连接互斥锁之内，解析失败不会开启事务。
pub(crate) fn with_writable_book_resolved<T>(
    resolve: impl FnOnce(&Connection) -> Result<i64, StorageError>,
    f: impl FnOnce(&Connection) -> Result<T, StorageError>,
) -> Result<T, BridgeError> {
    crate::api::with_conn(|conn| {
        let book_id = resolve(conn)?;
        with_writable_book_on(conn, book_id, f)
    })
}

/// 自定义写门规则的单事务入口（回收站等按 tab 决定是否豁免写门的入口）。
///
/// 门校验在开启事务前完成，保持与原有「先判目标再开事务」顺序一致。
pub(crate) fn with_checked_tx_on<T>(
    conn: &Connection,
    gate: impl FnOnce(&Connection) -> Result<(), StorageError>,
    f: impl FnOnce(&Connection) -> Result<T, StorageError>,
) -> Result<T, StorageError> {
    gate(conn)?;
    with_autocommit_tx_on(conn, f)
}
