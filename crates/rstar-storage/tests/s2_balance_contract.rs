//! S2 契约：余额口径（ADR-0039 D1/D3/D4/D5）。
//!
//! 独立于 bridge 的日分组/月报/预算测试；这里只验证账户腿。
//! 全部为合成数据，金额/账户/分类名均为占位。

#![allow(clippy::unwrap_used)]

use rstar_core::detail_type;
use rstar_storage::repo::account::replay_balances;
use rstar_storage::repo::{AccountRepo, Detail, DetailRepo};
use rstar_storage::{open_memory, seed, timeutil};
use rusqlite::Connection;

const T: i64 = 12 * 3_600_000;

fn seeded() -> Connection {
    let conn = open_memory().unwrap();
    seed::seed_default_data(&conn).unwrap();
    conn.execute(
        "INSERT INTO accounts(id, book_id, name) VALUES (2, 1, '合成账户B')",
        [],
    )
    .unwrap();
    conn
}

fn set_opening(conn: &Connection, account: i64, cents: i64) {
    conn.execute(
        "UPDATE accounts SET opening_balance_cents = ?1 WHERE id = ?2",
        [cents, account],
    )
    .unwrap();
}

fn insert(conn: &Connection, d: Detail) -> i64 {
    DetailRepo::new(conn).insert(&d).unwrap()
}

fn base(kind: i32, amount: i64, account: i64) -> Detail {
    Detail {
        book_id: seed::DEFAULT_BOOK_ID,
        detail_type: kind,
        time_ms: timeutil::days_from_civil(2026, 11, 1) * timeutil::DAY_MS + T,
        amount_cents: amount,
        account_id: Some(account),
        last_update_ms: 1,
        ..Default::default()
    }
}

/// S2 例：期初 10000，支出 1200 改为 not_include → 余额仍 8800；
/// 未结算 pre 不计，结算后只计一次。
#[test]
fn balance_keeps_not_include_and_waits_for_pre_settlement() {
    let conn = seeded();
    set_opening(&conn, 1, 10_000);
    let mut d = base(detail_type::EXPENSE, 1_200, 1);
    d.not_include = true;
    insert(&conn, d);

    let repo = AccountRepo::new(&conn);
    assert_eq!(repo.recalc_balance(1).unwrap(), 8_800, "not_include 仍入账");

    let mut pre = base(detail_type::EXPENSE, 1_200, 1);
    pre.is_pre = true;
    pre.paid = Some(false);
    let pre_id = insert(&conn, pre);
    assert_eq!(repo.recalc_balance(1).unwrap(), 8_800, "未结算 pre 不计");

    // 重复重算不叠加
    assert_eq!(repo.recalc_balance(1).unwrap(), 8_800);

    conn.execute("UPDATE details SET paid = 1 WHERE id = ?1", [pre_id])
        .unwrap();
    assert_eq!(repo.recalc_balance(1).unwrap(), 7_600, "结算后计一次");
    assert_eq!(repo.recalc_balance(1).unwrap(), 7_600, "重复确认不变");
}

/// S2 例：双边 A 1500 / B 2000 各自按账户币种；改分类名两端不变；
/// 借贷角色优先于分类名。
#[test]
fn two_sided_rows_use_target_amount_and_role() {
    let conn = seeded();
    let cat: i64 = conn
        .query_row(
            "SELECT id FROM categories WHERE detail_type = 3 AND name = '借出'",
            [],
            |r| r.get(0),
        )
        .unwrap();
    let mut lend = base(detail_type::BORROW, 1_500, 1);
    lend.target_account_id = Some(2);
    lend.target_amount_cents = Some(2_000);
    lend.category_id = Some(cat);
    lend.loan_role = Some("lend_out".into());
    insert(&conn, lend);

    let repo = AccountRepo::new(&conn);
    assert_eq!(repo.recalc_balance(1).unwrap(), -1_500);
    assert_eq!(repo.recalc_balance(2).unwrap(), 2_000);

    // 改分类显示名：角色仍在，两端不变
    conn.execute("UPDATE categories SET name = '改名后' WHERE id = ?1", [cat])
        .unwrap();
    assert_eq!(repo.recalc_balance(1).unwrap(), -1_500);
    assert_eq!(repo.recalc_balance(2).unwrap(), 2_000);

    // 反向角色：借入 1000 / 对方 1200 → A +1000、B −1200
    let mut borrow = base(detail_type::BORROW, 1_000, 1);
    borrow.target_account_id = Some(2);
    borrow.target_amount_cents = Some(1_200);
    borrow.loan_role = Some("borrow_in".into());
    insert(&conn, borrow);
    assert_eq!(repo.recalc_balance(1).unwrap(), -500);
    assert_eq!(repo.recalc_balance(2).unwrap(), 800);

    // 单边历史：只有 account，角色仍可定号
    let mut single = base(detail_type::BORROW, 300, 1);
    single.loan_role = Some("collect".into());
    insert(&conn, single);
    assert_eq!(repo.recalc_balance(1).unwrap(), -200);
    assert_eq!(repo.recalc_balance(2).unwrap(), 800);
}

/// 转账第二端用 target_amount；同账户转账净额为 0（显式规则，不走 ELSE）。
#[test]
fn transfer_legs_and_same_account_rule() {
    let conn = seeded();
    let mut tr = base(detail_type::TRANSFER, 1_500, 1);
    tr.target_account_id = Some(2);
    tr.target_amount_cents = Some(2_000);
    insert(&conn, tr);

    let repo = AccountRepo::new(&conn);
    assert_eq!(repo.recalc_balance(1).unwrap(), -1_500);
    assert_eq!(repo.recalc_balance(2).unwrap(), 2_000);

    let mut same = base(detail_type::TRANSFER, 500, 2);
    same.target_account_id = Some(2);
    insert(&conn, same);
    assert_eq!(repo.recalc_balance(2).unwrap(), 2_000, "同账户转账净 0");
}

/// 退款：父单全额进账户，系统子单带符号入对方账户；不能双计父单退款字段。
#[test]
fn refund_parent_and_child_hit_balance_once() {
    let conn = seeded();
    let mut parent = base(detail_type::EXPENSE, 1_000, 1);
    parent.refund_amount_cents = Some(300);
    insert(&conn, parent);

    let mut child = base(detail_type::SYSTEM, 300, 2);
    child.from_src = 5;
    insert(&conn, child);

    let repo = AccountRepo::new(&conn);
    assert_eq!(repo.recalc_balance(1).unwrap(), -1_000);
    assert_eq!(repo.recalc_balance(2).unwrap(), 300);

    let sum = DetailRepo::new(&conn)
        .month_summary(
            seed::DEFAULT_BOOK_ID,
            timeutil::days_from_civil(2026, 10, 1) * timeutil::DAY_MS,
            timeutil::days_from_civil(2026, 12, 1) * timeutil::DAY_MS,
        )
        .unwrap();
    assert_eq!(sum.expense_cents, 700, "普通支出按退款净额");
    assert_eq!(sum.income_cents, 0, "退款子单不重复作收入");
}

/// 未结算 pre：统计与预算都不计；结算后各计一次。
#[test]
fn pre_pending_is_excluded_from_stats_and_budget() {
    let conn = seeded();
    let mut pre = base(detail_type::EXPENSE, 1_200, 1);
    pre.is_pre = true;
    pre.paid = Some(false);
    let id = insert(&conn, pre);

    let month = || {
        DetailRepo::new(&conn)
            .month_summary(
                seed::DEFAULT_BOOK_ID,
                timeutil::days_from_civil(2026, 10, 1) * timeutil::DAY_MS,
                timeutil::days_from_civil(2026, 12, 1) * timeutil::DAY_MS,
            )
            .unwrap()
    };
    assert_eq!(month().expense_cents, 0);
    assert_eq!(
        DetailRepo::new(&conn).get(id).unwrap().budget_spent_delta(),
        0
    );

    conn.execute("UPDATE details SET paid = 1 WHERE id = ?1", [id])
        .unwrap();
    assert_eq!(month().expense_cents, 1_200);
    assert_eq!(
        DetailRepo::new(&conn).get(id).unwrap().budget_spent_delta(),
        1_200
    );
}

/// 三套口径不能互相替代：not_include/bx/is_reimburse/软删/pre 的固定合成例。
/// 余额 −2100、普通支出 1500、预算 1200（04-schema-contract S2）。
#[test]
fn three_scopes_are_distinct_on_the_contract_example() {
    let conn = seeded();
    set_opening(&conn, 1, 0);
    let t = timeutil::days_from_civil(2026, 11, 8) * timeutil::DAY_MS + T;

    let mut ordinary = base(detail_type::EXPENSE, 1_000, 1);
    ordinary.time_ms = t;
    insert(&conn, ordinary);

    let mut not_inc = base(detail_type::EXPENSE, 200, 1);
    not_inc.time_ms = t;
    not_inc.not_include = true;
    insert(&conn, not_inc);

    let mut pre = base(detail_type::EXPENSE, 300, 1);
    pre.time_ms = t;
    pre.is_pre = true;
    pre.paid = Some(false);
    insert(&conn, pre);

    let mut bx = base(detail_type::EXPENSE, 400, 1);
    bx.time_ms = t;
    bx.bx_state = 1;
    insert(&conn, bx);

    let mut reimburse = base(detail_type::EXPENSE, 500, 1);
    reimburse.time_ms = t;
    reimburse.is_reimburse = true;
    insert(&conn, reimburse);

    let mut deleted = base(detail_type::EXPENSE, 600, 1);
    deleted.time_ms = t;
    let deleted_id = insert(&conn, deleted);
    DetailRepo::new(&conn).soft_delete(deleted_id).unwrap();

    assert_eq!(
        AccountRepo::new(&conn).recalc_balance(1).unwrap(),
        -1_700,
        "余额：排软删/pending pre/待报销挂账，其余入账"
    );

    let details = DetailRepo::new(&conn)
        .list_by_range(
            seed::DEFAULT_BOOK_ID,
            timeutil::days_from_civil(2026, 11, 1) * timeutil::DAY_MS,
            timeutil::days_from_civil(2026, 12, 1) * timeutil::DAY_MS,
        )
        .unwrap();
    let stat_expense: i64 = details.iter().map(|d| d.regular_stat_delta().1).sum();
    let budget: i64 = details.iter().map(Detail::budget_spent_delta).sum();
    assert_eq!(
        stat_expense, 1_500,
        "普通支出：含 reimburse，排 bx/not_include/pre"
    );
    assert_eq!(budget, 1_200, "预算：计 not_include，排 bx/reimburse/pre");

    // 已报销（bx_state=2）仍扣付款账户余额（ADR-0109），但不进普通统计/预算。
    let mut bx_done = base(detail_type::EXPENSE, 250, 1);
    bx_done.time_ms = t;
    bx_done.bx_state = 2;
    insert(&conn, bx_done);
    assert_eq!(
        AccountRepo::new(&conn).recalc_balance(1).unwrap(),
        -1_950,
        "已报销支出扣余额"
    );
    replay_balances(&conn, None).unwrap();
    let details = DetailRepo::new(&conn)
        .list_by_range(
            seed::DEFAULT_BOOK_ID,
            timeutil::days_from_civil(2026, 11, 1) * timeutil::DAY_MS,
            timeutil::days_from_civil(2026, 12, 1) * timeutil::DAY_MS,
        )
        .unwrap();
    let stat_expense_after: i64 = details.iter().map(|d| d.regular_stat_delta().1).sum();
    let budget_after: i64 = details.iter().map(Detail::budget_spent_delta).sum();
    assert_eq!(stat_expense_after, 1_500, "已报销仍排普通统计");
    assert_eq!(budget_after, 1_200, "已报销仍排预算");
}
