//! 待报销挂账余额口径（ADR-0109）：storage 层重算/重放/存量对账。
//! 全部为合成数据。

#![allow(clippy::unwrap_used)]

use rstar_core::{detail_type, source};
use rstar_storage::repo::account::replay_balances;
use rstar_storage::repo::{AccountRepo, Detail, DetailRepo};
use rstar_storage::{open_memory, seed, timeutil};
use rusqlite::Connection;

const T: i64 = 12 * 3_600_000;

fn seeded() -> Connection {
    let conn = open_memory().unwrap();
    seed::seed_default_data(&conn).unwrap();
    conn
}

fn set_opening(conn: &Connection, account: i64, cents: i64) {
    conn.execute(
        "UPDATE accounts SET opening_balance_cents = ?1, balance_cents = ?1 WHERE id = ?2",
        rusqlite::params![cents, account],
    )
    .unwrap();
}

fn insert(conn: &Connection, detail_type: i32, amount: i64, bx_state: i32) -> i64 {
    DetailRepo::new(conn)
        .insert(&Detail {
            book_id: seed::DEFAULT_BOOK_ID,
            detail_type,
            time_ms: timeutil::days_from_civil(2026, 11, 1) * timeutil::DAY_MS + T,
            amount_cents: amount,
            account_id: Some(1),
            bx_state,
            last_update_ms: 1,
            ..Default::default()
        })
        .unwrap()
}

/// 待报销支出不扣余额；已报销仍扣；重放与重算硬对账一致。
#[test]
fn recalc_and_replay_exclude_only_pending_expense() {
    let conn = seeded();
    set_opening(&conn, 1, 1_000);
    let pending = insert(&conn, detail_type::EXPENSE, 200, 1);
    let repo = AccountRepo::new(&conn);
    assert_eq!(repo.recalc_balance(1).unwrap(), 1_000, "待报销挂账不扣");
    replay_balances(&conn, None).unwrap();

    // 确认报销：同一条明细转 bx_state=2 后扣余额。
    conn.execute("UPDATE details SET bx_state = 2 WHERE id = ?1", [pending])
        .unwrap();
    assert_eq!(repo.recalc_balance(1).unwrap(), 800, "已报销扣余额");
    replay_balances(&conn, None).unwrap();

    // 退回待报销：恢复不扣。
    conn.execute("UPDATE details SET bx_state = 1 WHERE id = ?1", [pending])
        .unwrap();
    assert_eq!(repo.recalc_balance(1).unwrap(), 1_000, "退回待报销不扣");
    replay_balances(&conn, None).unwrap();
}

/// 历史脏收入（detail_type=1, bx_state=1）仍入余额，重放也照常计入。
#[test]
fn dirty_income_with_bx_state_is_not_excluded() {
    let conn = seeded();
    set_opening(&conn, 1, 1_000);
    insert(&conn, detail_type::INCOME, 700, 1);
    let repo = AccountRepo::new(&conn);
    assert_eq!(repo.recalc_balance(1).unwrap(), 1_700, "脏收入不从余额消失");
    replay_balances(&conn, None).unwrap();
}

/// 待报销父单带有效退款子单（v1.91 存量/导入的旧组合）时仍按已扣净额：
/// 1000 - 200 + 50 = 850，与旧口径一致；重放同口径，子单软删后回到挂账不扣。
#[test]
fn pending_expense_with_active_refund_child_stays_deducted() {
    let conn = seeded();
    set_opening(&conn, 1, 1_000);
    let pending = insert(&conn, detail_type::EXPENSE, 200, 1);
    let child = DetailRepo::new(&conn)
        .insert(&Detail {
            book_id: seed::DEFAULT_BOOK_ID,
            detail_type: detail_type::SYSTEM,
            from_src: source::REFUND,
            time_ms: timeutil::days_from_civil(2026, 11, 1) * timeutil::DAY_MS + T + 10,
            amount_cents: 50,
            account_id: Some(1),
            refund_parent_id: Some(pending),
            last_update_ms: 1,
            ..Default::default()
        })
        .unwrap();
    let repo = AccountRepo::new(&conn);
    assert_eq!(
        repo.recalc_balance(1).unwrap(),
        850,
        "待报销含有效退款按旧净额"
    );
    replay_balances(&conn, None).unwrap();

    // v1.91 存量对账：余额 850 保持且幂等，期初不变。
    conn.execute("UPDATE accounts SET balance_cents = 850 WHERE id = 1", [])
        .unwrap();
    assert_eq!(
        AccountRepo::reconcile_pending_reimburse_balances(&conn).unwrap(),
        1
    );
    let acc = AccountRepo::new(&conn).get(1).unwrap();
    assert_eq!(acc.balance_cents, 850);
    assert_eq!(acc.opening_balance_cents, 1_000);
    assert_eq!(
        AccountRepo::reconcile_pending_reimburse_balances(&conn).unwrap(),
        1
    );
    assert_eq!(AccountRepo::new(&conn).get(1).unwrap().balance_cents, 850);

    // 退款子单软删后不再有有效退款：父单回到挂账不扣 1000。
    conn.execute("UPDATE details SET deleted = 1 WHERE id = ?1", [child])
        .unwrap();
    assert_eq!(repo.recalc_balance(1).unwrap(), 1_000);
    replay_balances(&conn, None).unwrap();

    // 恢复退款子单：回到已扣净额 850。
    conn.execute("UPDATE details SET deleted = 0 WHERE id = ?1", [child])
        .unwrap();
    assert_eq!(repo.recalc_balance(1).unwrap(), 850);
    replay_balances(&conn, None).unwrap();
}

/// 存量 v1.91 旧余额（待报销已扣）经幂等对账回到未扣口径，不改期初。
#[test]
fn reconcile_restores_pending_balance_without_touching_opening() {
    let conn = seeded();
    // 模拟 v1.91：opening=1000，旧口径把 200 待报销扣进 balance=800。
    set_opening(&conn, 1, 1_000);
    let pending = insert(&conn, detail_type::EXPENSE, 200, 1);
    conn.execute("UPDATE accounts SET balance_cents = 800 WHERE id = 1", [])
        .unwrap();

    assert_eq!(
        AccountRepo::reconcile_pending_reimburse_balances(&conn).unwrap(),
        1
    );
    let acc = AccountRepo::new(&conn).get(1).unwrap();
    assert_eq!(acc.balance_cents, 1_000, "首开回弹到未扣口径");
    assert_eq!(acc.opening_balance_cents, 1_000, "期初绝不被改写");
    replay_balances(&conn, None).unwrap();

    // 二次对账幂等。
    assert_eq!(
        AccountRepo::reconcile_pending_reimburse_balances(&conn).unwrap(),
        1
    );
    assert_eq!(AccountRepo::new(&conn).get(1).unwrap().balance_cents, 1_000);

    // 确认报销 1→2 后正好扣回。
    conn.execute("UPDATE details SET bx_state = 2 WHERE id = ?1", [pending])
        .unwrap();
    assert_eq!(AccountRepo::new(&conn).recalc_balance(1).unwrap(), 800);
    replay_balances(&conn, None).unwrap();
}

/// 无待报销明细时 0 写入：即使余额缓存过期也不动。
#[test]
fn reconcile_is_noop_without_pending_reimburse() {
    let conn = seeded();
    set_opening(&conn, 1, 1_000);
    insert(&conn, detail_type::EXPENSE, 200, 0);
    insert(&conn, detail_type::EXPENSE, 300, 2);
    conn.execute("UPDATE accounts SET balance_cents = 123 WHERE id = 1", [])
        .unwrap();
    assert_eq!(
        AccountRepo::reconcile_pending_reimburse_balances(&conn).unwrap(),
        0
    );
    assert_eq!(AccountRepo::new(&conn).get(1).unwrap().balance_cents, 123);
}

/// 软删的待报销明细不算待报销；待报销账户即使软删也参与对账。
#[test]
fn reconcile_skips_deleted_pending_and_includes_deleted_account() {
    let conn = seeded();
    set_opening(&conn, 1, 1_000);
    let pending = insert(&conn, detail_type::EXPENSE, 200, 1);
    conn.execute("UPDATE details SET deleted = 1 WHERE id = ?1", [pending])
        .unwrap();
    conn.execute("UPDATE accounts SET balance_cents = 555 WHERE id = 1", [])
        .unwrap();
    assert_eq!(
        AccountRepo::reconcile_pending_reimburse_balances(&conn).unwrap(),
        0
    );
    assert_eq!(AccountRepo::new(&conn).get(1).unwrap().balance_cents, 555);

    // 恢复明细并软删账户：对账仍重算该账户（含软删账户）。
    conn.execute("UPDATE details SET deleted = 0 WHERE id = ?1", [pending])
        .unwrap();
    conn.execute("UPDATE accounts SET deleted = 1 WHERE id = 1", [])
        .unwrap();
    assert_eq!(
        AccountRepo::reconcile_pending_reimburse_balances(&conn).unwrap(),
        1
    );
    assert_eq!(AccountRepo::new(&conn).get(1).unwrap().balance_cents, 1_000);
}

/// 多账户对账是单事务：任一账户重算失败时全部回滚。
#[test]
fn reconcile_is_atomic_across_accounts() {
    let conn = seeded();
    conn.execute(
        "INSERT INTO accounts(id, book_id, name, opening_balance_cents, balance_cents)
         VALUES (2, 1, '合成账户B', 2000, 1800)",
        [],
    )
    .unwrap();
    set_opening(&conn, 1, 1_000);
    insert(&conn, detail_type::EXPENSE, 200, 1);
    let _ = DetailRepo::new(&conn)
        .insert(&Detail {
            book_id: seed::DEFAULT_BOOK_ID,
            detail_type: detail_type::EXPENSE,
            time_ms: timeutil::days_from_civil(2026, 11, 1) * timeutil::DAY_MS + T,
            amount_cents: 300,
            account_id: Some(2),
            bx_state: 1,
            last_update_ms: 1,
            ..Default::default()
        })
        .unwrap();
    conn.execute("UPDATE accounts SET balance_cents = 800 WHERE id = 1", [])
        .unwrap();
    conn.execute(
        "CREATE TRIGGER fail_acc2 BEFORE UPDATE OF balance_cents ON accounts
         WHEN NEW.id = 2 BEGIN SELECT RAISE(ABORT, 'boom'); END",
        [],
    )
    .unwrap();

    assert!(AccountRepo::reconcile_pending_reimburse_balances(&conn).is_err());
    assert_eq!(
        AccountRepo::new(&conn).get(1).unwrap().balance_cents,
        800,
        "账户 1 的写入必须随事务回滚"
    );
}
