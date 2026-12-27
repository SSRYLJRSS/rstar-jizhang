//! WP-16：统一写门中间件回归测试（CT-23）。
//!
//! 全部使用合成内存/临时目录数据，不触碰真实账单或外部文件。

#![allow(clippy::unwrap_used, clippy::expect_used)]

use super::*;

use crate::api_impl::core::{
    with_checked_tx_on, with_writable_book, with_writable_book_on, with_writable_book_resolved,
    with_writable_book_value_on,
};

#[test]
fn with_writable_book_rejects_recovery_gate_without_blocking() {
    let root = unique_temp_dir("wp16-recovery-gate");
    let _guard = bridge_guard_with_dir(root);
    let gate = crate::recovery_gate::enter("wp16_test").unwrap();
    let mut ran = false;
    let err = with_writable_book(DEFAULT_BOOK_ID, |_conn| {
        ran = true;
        Ok(())
    })
    .unwrap_err();
    assert!(err.message.contains("恢复进行中"), "{}", err.message);
    assert!(!ran, "恢复门拒绝时不得进入写事务");
    drop(gate);
    // 恢复门释放后恢复可写。
    with_writable_book(DEFAULT_BOOK_ID, |_conn| Ok(())).unwrap();
}

#[test]
fn with_writable_book_rejects_pending_migration_gate() {
    let root = unique_temp_dir("wp16-pending-gate");
    let _guard = bridge_guard_with_dir(root);
    let pending = std::path::PathBuf::from("pending.db");
    *PENDING_MIGRATION.lock().unwrap() = Some(pending.clone());
    let mut ran = false;
    let err = with_writable_book(DEFAULT_BOOK_ID, |_conn| {
        ran = true;
        Ok(())
    })
    .unwrap_err();
    assert!(
        err.message.contains("MIGRATION_ERR:pending:"),
        "{}",
        err.message
    );
    assert!(!ran, "待迁移闸门拒绝时不得进入写事务");
    *PENDING_MIGRATION.lock().unwrap() = None;
}

#[test]
fn with_writable_book_gates_books_and_writes_in_one_tx() {
    let root = unique_temp_dir("wp16-gate-books");
    let _guard = bridge_guard_with_dir(root);
    let (legacy_book, _, _legacy_gid, _) = {
        let guard = CONN.lock().unwrap();
        let conn = guard.as_ref().unwrap();
        make_legacy_audit_book(conn, "旧外币只读本")
    };
    let del_book: i64 = {
        let guard = CONN.lock().unwrap();
        let conn = guard.as_ref().unwrap();
        conn.execute(
            "INSERT INTO books(name, currency_id, currency_audit, month_start, deleted)
             VALUES ('已删本', 0, 0, 1, 1)",
            [],
        )
        .unwrap();
        conn.last_insert_rowid()
    };

    // 软删 / 旧外币待审计 / 不存在三种门禁错误码原样冒泡。
    let err = with_writable_book(del_book, |_| Ok(())).unwrap_err();
    assert!(
        err.message.contains("FX_ERR:book_deleted:"),
        "{}",
        err.message
    );
    let err = with_writable_book(legacy_book, |_| Ok(())).unwrap_err();
    assert!(
        err.message.contains("FX_ERR:legacy_audit_pending:"),
        "{}",
        err.message
    );
    let err = with_writable_book(9_999_999, |_| Ok(())).unwrap_err();
    assert!(
        err.message.contains("FX_ERR:book_not_found:"),
        "{}",
        err.message
    );

    // 解析账本后再走写门：闭包内写入提交，失败时回滚。
    let created = with_writable_book_resolved(
        |_| Ok(DEFAULT_BOOK_ID),
        |tx| {
            CategoryRepo::new(tx).insert_group(&CategoryGroup {
                book_id: DEFAULT_BOOK_ID,
                detail_type: 0,
                name: "wp16-已提交".into(),
                ..Default::default()
            })
        },
    )
    .unwrap();
    let group_exists = |name: &str| -> bool {
        let guard = CONN.lock().unwrap();
        let conn = guard.as_ref().unwrap();
        conn.query_row(
            "SELECT COUNT(*) FROM type_groups WHERE book_id = ?1 AND name = ?2 AND deleted = 0",
            rusqlite::params![DEFAULT_BOOK_ID, name],
            |r| r.get::<_, i64>(0),
        )
        .unwrap()
            > 0
    };
    assert!(created > 0);
    assert!(group_exists("wp16-已提交"));
    let mut called = false;
    let err = with_writable_book(DEFAULT_BOOK_ID, |tx| -> Result<(), StorageError> {
        called = true;
        CategoryRepo::new(tx).insert_group(&CategoryGroup {
            book_id: DEFAULT_BOOK_ID,
            detail_type: 0,
            name: "wp16-已回滚".into(),
            ..Default::default()
        })?;
        Err(StorageError::Invalid("wp16-injected-failure".into()))
    })
    .unwrap_err();
    assert!(called);
    assert!(
        err.message.contains("wp16-injected-failure"),
        "{}",
        err.message
    );
    assert!(!group_exists("wp16-已回滚"), "闭包失败必须回滚整笔写入");
    // 只读门禁不因前置写门失败而留下事务状态。
    let guard = CONN.lock().unwrap();
    assert!(guard.as_ref().unwrap().is_autocommit());
}

#[test]
fn with_writable_book_on_reuses_outer_tx_without_nesting() {
    let conn = seeded();
    let book_id = DEFAULT_BOOK_ID;
    // 外层失败时，内层复用同一事务的写入一并回滚，且不能报嵌套事务错误。
    let err = with_writable_book_on(&conn, book_id, |tx| -> Result<(), StorageError> {
        CategoryRepo::new(tx).insert_group(&CategoryGroup {
            book_id,
            detail_type: 0,
            name: "wp16-外层".into(),
            ..Default::default()
        })?;
        with_writable_book_on(tx, book_id, |tx| {
            CategoryRepo::new(tx).insert_group(&CategoryGroup {
                book_id,
                detail_type: 0,
                name: "wp16-内层".into(),
                ..Default::default()
            })?;
            Ok(())
        })?;
        Err(StorageError::Invalid("wp16-outer-fail".into()))
    })
    .unwrap_err();
    assert!(err.to_string().contains("wp16-outer-fail"));
    assert!(conn.is_autocommit());
    let count = |name: &str| -> i64 {
        conn.query_row(
            "SELECT COUNT(*) FROM type_groups WHERE book_id = ?1 AND name = ?2 AND deleted = 0",
            rusqlite::params![book_id, name],
            |r| r.get(0),
        )
        .unwrap()
    };
    assert_eq!(count("wp16-外层"), 0);
    assert_eq!(count("wp16-内层"), 0);

    // 外层提交时，复用外层事务的内层写入一并落库。
    with_writable_book_on(&conn, book_id, |tx| {
        with_writable_book_value_on(tx, book_id, |book, tx| {
            assert_eq!(book.id, book_id);
            CategoryRepo::new(tx).insert_group(&CategoryGroup {
                book_id,
                detail_type: 0,
                name: "wp16-嵌套提交".into(),
                ..Default::default()
            })?;
            Ok(())
        })
    })
    .unwrap();
    assert!(conn.is_autocommit());
    assert_eq!(count("wp16-嵌套提交"), 1);
}

#[test]
fn with_checked_tx_wraps_custom_gate_and_autocommit_tx() {
    let conn = seeded();
    let gate_called = std::cell::Cell::new(false);
    let out = with_checked_tx_on(
        &conn,
        |conn| {
            gate_called.set(true);
            fx::ensure_book_writable(conn, DEFAULT_BOOK_ID).map(|_| ())
        },
        |_tx| {
            assert!(!conn.is_autocommit());
            Ok(42)
        },
    )
    .unwrap();
    assert!(gate_called.get());
    assert_eq!(out, 42);
    assert!(conn.is_autocommit());
    let err = with_checked_tx_on(
        &conn,
        |_| Err(StorageError::Invalid("wp16-gate-denied".into())),
        |_| Ok(()),
    )
    .unwrap_err();
    assert!(err.to_string().contains("wp16-gate-denied"));
    assert!(conn.is_autocommit());
}

#[test]
fn write_entry_keeps_pre_gate_validation_error_order() {
    let root = unique_temp_dir("wp16-pre-gate-order");
    let _guard = bridge_guard_with_dir(root);
    let (legacy_book, _, _, _) = {
        let guard = CONN.lock().unwrap();
        let conn = guard.as_ref().unwrap();
        make_legacy_audit_book(conn, "旧外币只读本")
    };
    // 名称校验在写门之前：空名先报名称错误，合法名才触发只读门。
    let err = insert_group(legacy_book, 0, "  ".into()).unwrap_err();
    assert!(err.message.contains(CATEGORY_NAME_EMPTY), "{}", err.message);
    let err = insert_group(legacy_book, 0, "合法名".into()).unwrap_err();
    assert!(
        err.message.contains("FX_ERR:legacy_audit_pending:"),
        "{}",
        err.message
    );
}
