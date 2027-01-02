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
//! 双写门与错误码映射、多账本批量）使用 [`with_checked_tx_on`] /
//! [`with_checked_tx_value_on`] / [`with_checked_gate_on`]，把门校验与单事务仍纳入
//! 同一门链，并保持原有错误顺序与提交后边车处理语义；导入等由存储引擎自持事务的
//! 入口使用 [`with_writable_book_resolved_gate`]。

use rusqlite::Connection;

use rstar_storage::repo::ConfigRepo;
use rstar_storage::StorageError;

use crate::api::BridgeError;
use crate::fx;

/// 快速同步使用的写库递增序号键（Excluded 前缀 `backup_db_`，不入备份设置）。
pub(crate) const BACKUP_DB_DIRTY_SEQ_KEY: &str = "backup_db_dirty_seq";

/// 在连接/事务内把写库序号 +1；损坏值按 0 重置，避免阻塞正常账本写入。
fn bump_backup_db_dirty_seq_on(conn: &Connection) -> Result<(), StorageError> {
    let repo = ConfigRepo::new(conn);
    let current = repo
        .get(BACKUP_DB_DIRTY_SEQ_KEY)?
        .and_then(|raw| raw.trim().parse::<i64>().ok())
        .unwrap_or(0);
    repo.set_i64(BACKUP_DB_DIRTY_SEQ_KEY, current.saturating_add(1))
}

/// 自持事务入口在提交后补记序号：写入已成功，序号落盘失败只记录诊断，不反报
/// 用户账本写入失败。
fn bump_backup_db_dirty_seq_best_effort(conn: &Connection) {
    if let Err(error) = bump_backup_db_dirty_seq_on(conn) {
        eprintln!("[rstar] backup_db_dirty_seq bump failed: {error}");
    }
}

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
    let before_changes = conn.total_changes();
    let out = f(&tx)?;
    // 仅实际发生行变更时递增快速同步序号；同事务提交，回滚/纯读不推进。
    if conn.total_changes() > before_changes {
        bump_backup_db_dirty_seq_on(&tx)?;
    }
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

/// 自定义写门规则的单事务入口，门阶段可产出展开结果供事务闭包复用。
///
/// 适用于批量回收站等需要在开事务前完成目标展开与逐项写门校验，再在单事务内
/// 消费同一份展开结果的入口，避免校验与执行之间重复展开或时序漂移。
pub(crate) fn with_checked_tx_value_on<G, T>(
    conn: &Connection,
    gate: impl FnOnce(&Connection) -> Result<G, StorageError>,
    f: impl FnOnce(G, &Connection) -> Result<T, StorageError>,
) -> Result<T, StorageError> {
    let resolved = gate(conn)?;
    with_autocommit_tx_on(conn, |tx| f(resolved, tx))
}

/// 自定义写门仅校验、事务由调用方或存储仓库自持的连接级入口。
pub(crate) fn with_checked_gate_on<T>(
    conn: &Connection,
    gate: impl FnOnce(&Connection) -> Result<(), StorageError>,
    f: impl FnOnce(&Connection) -> Result<T, StorageError>,
) -> Result<T, StorageError> {
    gate(conn)?;
    let before_changes = conn.total_changes();
    let out = f(conn)?;
    if conn.total_changes() > before_changes {
        bump_backup_db_dirty_seq_best_effort(conn);
    }
    Ok(out)
}

/// 写门 + 由存储引擎自持事务的连接级入口。
///
/// 导入/撤销批次引擎会无条件开启事务并在内部提交，外层再包事务会触发嵌套
/// `BEGIN` 错误；本入口仍走统一写门链，仅把事务所有权留给引擎自身。
pub(crate) fn with_writable_book_gate_on<T>(
    conn: &Connection,
    book_id: i64,
    f: impl FnOnce(&Connection) -> Result<T, StorageError>,
) -> Result<T, StorageError> {
    fx::ensure_book_writable(conn, book_id)?;
    let before_changes = conn.total_changes();
    let out = f(conn)?;
    if conn.total_changes() > before_changes {
        bump_backup_db_dirty_seq_best_effort(conn);
    }
    Ok(out)
}

/// 解析所属账本后走写门（存储引擎自持事务版本）。
pub(crate) fn with_writable_book_resolved_gate<T>(
    resolve: impl FnOnce(&Connection) -> Result<i64, StorageError>,
    f: impl FnOnce(&Connection) -> Result<T, StorageError>,
) -> Result<T, BridgeError> {
    crate::api::with_conn(|conn| {
        let book_id = resolve(conn)?;
        with_writable_book_gate_on(conn, book_id, f)
    })
}
