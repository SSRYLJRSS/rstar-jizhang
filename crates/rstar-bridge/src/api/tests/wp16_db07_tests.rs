//! WP-16 DB-07：明细 DTO 批量预加载与图表 SQL 聚合的旧/新等价回归。
//!
//! 全部使用合成内存数据；旧实现作为测试内参照，验证新实现逐字段一致。

#![allow(clippy::unwrap_used, clippy::expect_used)]

use super::*;
use rstar_storage::repo::{
    Account, Category, CategoryGroup, Detail, DetailRepo, Member, MemberRepo,
};
use rstar_storage::timeutil::{days_from_civil, DAY_MS};
use std::collections::HashMap;

/// 旧版 `chart_summary_on` 参照实现（逐笔加载 + Rust 聚合）。
fn legacy_chart_summary_on(
    conn: &Connection,
    book_id: i64,
    start_ms: i64,
    end_ms: i64,
    utc_offset_ms: i64,
) -> ChartDto {
    let details = DetailRepo::new(conn)
        .list_by_range(book_id, start_ms, end_ms)
        .unwrap();
    let (expense_cents, income_cents, transfer_cents) =
        crate::api_impl::report::aggregate_summary(&details);
    let c_repo = CategoryRepo::new(conn);
    let mut names: HashMap<i64, String> = HashMap::new();
    let categories = crate::api_impl::report::aggregate_expense_by_group(&details)
        .into_iter()
        .map(|(group_id, amount_cents)| {
            let name = group_id
                .and_then(|id| match names.get(&id) {
                    Some(n) => Some(n.clone()),
                    None => c_repo.get_group(id).ok().map(|g| {
                        names.insert(id, g.name.clone());
                        g.name
                    }),
                })
                .unwrap_or_default();
            ChartCategoryDto {
                name,
                amount_cents,
                group_id: group_id.unwrap_or(0),
                category_id: 0,
            }
        })
        .collect();
    let n_days = (end_ms - start_ms).div_euclid(DAY_MS).max(0);
    let by_month = n_days > 62;
    let trend = if by_month {
        crate::api_impl::report::aggregate_expense_by_month(&details, start_ms, utc_offset_ms)
    } else {
        crate::api_impl::report::aggregate_expense_by_day(&details, start_ms, n_days, utc_offset_ms)
    };
    ChartDto {
        expense_cents,
        income_cents,
        transfer_cents,
        categories,
        trend,
        trend_unit: i64::from(by_month),
    }
}

#[test]
fn detail_dtos_matches_point_lookup_reference() {
    let conn = seeded();
    let acc = cash_account(&conn);
    let (gid, cid) = dining_pair(&conn);
    let (bg, bc_in) = borrow_pair(&conn, rstar_storage::seed::BORROW_IN);
    let (_, bc_out) = borrow_pair(&conn, rstar_storage::seed::LEND_OUT);

    let del_acc = AccountRepo::new(&conn)
        .insert(&Account {
            book_id: DEFAULT_BOOK_ID,
            kind: 1,
            name: "已删账户".into(),
            currency_id: RMB_ID,
            ..Default::default()
        })
        .unwrap();
    AccountRepo::new(&conn).soft_delete(del_acc).unwrap();

    let del_group = CategoryRepo::new(&conn)
        .insert_group(&CategoryGroup {
            book_id: DEFAULT_BOOK_ID,
            detail_type: detail_type::EXPENSE,
            name: "已删组".into(),
            ..Default::default()
        })
        .unwrap();
    let del_cat = CategoryRepo::new(&conn)
        .insert_category(&Category {
            book_id: DEFAULT_BOOK_ID,
            detail_type: detail_type::EXPENSE,
            group_id: del_group,
            name: "已删分类".into(),
            ..Default::default()
        })
        .unwrap();
    CategoryRepo::new(&conn)
        .soft_delete_category(del_cat)
        .unwrap();
    CategoryRepo::new(&conn)
        .soft_delete_group(del_group)
        .unwrap();

    let member_id = MemberRepo::new(&conn)
        .insert(&Member {
            book_id: DEFAULT_BOOK_ID,
            name: "对方成员".into(),
            ..Default::default()
        })
        .unwrap();

    let repo = DetailRepo::new(&conn);
    let mk = |detail_type: i32,
              amount_cents: i64,
              group_id: Option<i64>,
              category_id: Option<i64>,
              account_id: Option<i64>,
              loan_role: Option<&str>|
     -> i64 {
        repo.insert(&Detail {
            book_id: DEFAULT_BOOK_ID,
            detail_type,
            from_src: 0,
            time_ms: 1_700_000_000_000,
            amount_cents,
            currency_id: RMB_ID,
            currency_amount_cents: Some(amount_cents),
            currency_rate_x1000: 1000,
            group_id,
            category_id,
            account_id,
            loan_role: loan_role.map(str::to_string),
            remark: Some("合成备注".into()),
            img_json: Some("{\"s\":[\"a.jpg\"]}".into()),
            last_update_ms: 1_700_000_000_000,
            ..Default::default()
        })
        .unwrap()
    };

    let d_expense = mk(
        detail_type::EXPENSE,
        1_234,
        Some(del_group),
        Some(del_cat),
        Some(del_acc),
        None,
    );
    let d_uncategorized = mk(detail_type::EXPENSE, 700, None, None, Some(acc), None);
    let d_group_only = mk(detail_type::EXPENSE, 800, Some(gid), None, Some(acc), None);
    let d_borrow_in_fallback = mk(
        detail_type::BORROW,
        500,
        Some(bg),
        Some(bc_in),
        Some(acc),
        None,
    );
    let d_borrow_out_fallback = mk(
        detail_type::BORROW,
        600,
        Some(bg),
        Some(bc_out),
        Some(acc),
        None,
    );
    let d_borrow_role = mk(
        detail_type::BORROW,
        700,
        Some(bg),
        Some(bc_out),
        Some(acc),
        Some("borrow_in"),
    );
    let d_borrow_group_only = mk(detail_type::BORROW, 800, Some(bg), None, Some(acc), None);
    let d_transfer = repo.insert(&Detail {
        book_id: DEFAULT_BOOK_ID,
        detail_type: detail_type::TRANSFER,
        from_src: 0,
        time_ms: 1_700_000_100_000,
        amount_cents: 2_000,
        currency_id: RMB_ID,
        currency_rate_x1000: 1000,
        group_id: Some(gid),
        category_id: Some(cid),
        account_id: Some(acc),
        target_account_id: Some(second_account(&conn)),
        last_update_ms: 1_700_000_100_000,
        ..Default::default()
    });
    let d_transfer = d_transfer.unwrap();
    let d_system = mk(detail_type::SYSTEM, -300, None, None, Some(acc), None);

    MemberRepo::new(&conn)
        .set_detail_counterparty(d_borrow_in_fallback, Some(member_id))
        .unwrap();
    MemberRepo::new(&conn).soft_delete(member_id).unwrap();

    let ids = [
        d_expense,
        d_uncategorized,
        d_group_only,
        d_borrow_in_fallback,
        d_borrow_out_fallback,
        d_borrow_role,
        d_borrow_group_only,
        d_transfer,
        d_system,
    ];
    let details: Vec<Detail> = ids
        .iter()
        .map(|id| DetailRepo::new(&conn).get(*id).unwrap())
        .collect();
    let rows = crate::api_impl::detail::detail_dtos(&conn, &details).unwrap();
    let c_repo = CategoryRepo::new(&conn);
    let a_repo = AccountRepo::new(&conn);
    let codes = crate::api_impl::detail::currency_codes(&conn);
    let legacy: Vec<DetailDto> = details
        .iter()
        .map(|d| crate::api_impl::detail::detail_dto_of(d, &c_repo, &a_repo, &codes, &conn))
        .collect();
    assert_eq!(rows, legacy);
    // 明确覆盖已删账户/已删分类/已删组/已删对方成员与币种提示串。
    assert_eq!(rows[0].account_name, "已删账户");
    assert_eq!(rows[0].category_name, "已删分类");
    assert_eq!(rows[1].category_name, "");
    assert_eq!(rows[2].category_name, "餐饮");
    assert_eq!(rows[3].counterparty_member_id, member_id);
    assert_eq!(rows[3].counterparty_member_name, "对方成员");
    assert!(rows[3].counterparty_member_deleted);
    assert_eq!(rows[3].sign, "+");
    assert_eq!(rows[4].sign, "-");
    assert_eq!(rows[5].sign, "+");
    assert_eq!(rows[6].sign, "");
    assert!(rows[0].currency_note.starts_with('(') && rows[0].currency_note.ends_with(')'));
}

fn insert_chart_detail(
    conn: &Connection,
    time_ms: i64,
    detail_type: i32,
    amount_cents: i64,
    group_id: Option<i64>,
    category_id: Option<i64>,
    account_id: i64,
) -> i64 {
    DetailRepo::new(conn)
        .insert(&Detail {
            book_id: DEFAULT_BOOK_ID,
            detail_type,
            from_src: 0,
            time_ms,
            amount_cents,
            currency_id: RMB_ID,
            currency_rate_x1000: 1000,
            group_id,
            category_id,
            account_id: Some(account_id),
            last_update_ms: time_ms,
            ..Default::default()
        })
        .unwrap()
}

#[test]
fn chart_summary_sql_matches_legacy_reference_across_windows() {
    let conn = seeded();
    let acc = cash_account(&conn);
    let acc2 = second_account(&conn);
    let (gid, cid) = dining_pair(&conn);
    let (in_gid, in_cid) = income_pair(&conn);
    let (bg, bc) = borrow_pair(&conn, rstar_storage::seed::BORROW_IN);
    let hedge_gid = CategoryRepo::new(&conn)
        .insert_group(&CategoryGroup {
            book_id: DEFAULT_BOOK_ID,
            detail_type: detail_type::EXPENSE,
            name: "零和组".into(),
            ..Default::default()
        })
        .unwrap();

    let big_start = days_from_civil(2025, 12, 15) * DAY_MS;
    let big_end = days_from_civil(2027, 2, 10) * DAY_MS;
    let t_dec15 = big_start + 3_600_000;
    let t_dec31_23h = days_from_civil(2025, 12, 31) * DAY_MS + 23 * 3_600_000;
    let t_jan15 = days_from_civil(2026, 1, 15) * DAY_MS + 12 * 3_600_000;
    let t_feb28 = days_from_civil(2026, 2, 28) * DAY_MS;
    let t_feb2027 = days_from_civil(2027, 2, 1) * DAY_MS;

    let first = insert_chart_detail(
        &conn,
        t_dec15,
        detail_type::EXPENSE,
        100_000,
        Some(gid),
        Some(cid),
        acc,
    );
    conn.execute(
        "UPDATE details SET refund_amount_cents = 10000 WHERE id = ?1",
        [first],
    )
    .unwrap();
    insert_chart_detail(
        &conn,
        t_dec31_23h,
        detail_type::EXPENSE,
        50_000,
        Some(gid),
        Some(cid),
        acc,
    );
    let zero_net = insert_chart_detail(
        &conn,
        t_jan15,
        detail_type::EXPENSE,
        50_000,
        Some(gid),
        Some(cid),
        acc,
    );
    conn.execute(
        "UPDATE details SET refund_amount_cents = 50000 WHERE id = ?1",
        [zero_net],
    )
    .unwrap();
    // 退款差额行（from_src=5、支出型）与系统退款子单：旧口径差额行计入、系统行不计入。
    let diff_row = insert_chart_detail(
        &conn,
        t_jan15 + 1,
        detail_type::EXPENSE,
        200,
        Some(gid),
        Some(cid),
        acc,
    );
    conn.execute(
        "UPDATE details SET from_src = 5, refund_parent_id = ?1 WHERE id = ?2",
        rusqlite::params![first, diff_row],
    )
    .unwrap();
    let refund_child = insert_chart_detail(
        &conn,
        t_jan15 + 2,
        detail_type::SYSTEM,
        300,
        None,
        None,
        acc,
    );
    conn.execute(
        "UPDATE details SET from_src = 5, refund_parent_id = ?1 WHERE id = ?2",
        rusqlite::params![first, refund_child],
    )
    .unwrap();
    insert_chart_detail(
        &conn,
        t_jan15 + 3,
        detail_type::EXPENSE,
        700,
        None,
        None,
        acc,
    );
    let reimb = insert_chart_detail(
        &conn,
        t_feb28,
        detail_type::EXPENSE,
        400,
        Some(gid),
        Some(cid),
        acc,
    );
    conn.execute(
        "UPDATE details SET is_reimburse = 1, budget_exclude = 1 WHERE id = ?1",
        [reimb],
    )
    .unwrap();
    let hedge_pos = insert_chart_detail(
        &conn,
        t_feb2027,
        detail_type::EXPENSE,
        500,
        Some(hedge_gid),
        None,
        acc,
    );
    let hedge_neg = insert_chart_detail(
        &conn,
        t_feb2027 + 1,
        detail_type::EXPENSE,
        600,
        Some(hedge_gid),
        None,
        acc,
    );
    conn.execute(
        "UPDATE details SET refund_amount_cents = 1100 WHERE id = ?1",
        [hedge_neg],
    )
    .unwrap();
    let _ = hedge_pos;
    let excluded = insert_chart_detail(
        &conn,
        t_jan15 + 4,
        detail_type::EXPENSE,
        9_999,
        Some(gid),
        Some(cid),
        acc,
    );
    conn.execute(
        "UPDATE details SET not_include = 1 WHERE id = ?1",
        [excluded],
    )
    .unwrap();
    let bx_row = insert_chart_detail(
        &conn,
        t_jan15 + 5,
        detail_type::EXPENSE,
        888,
        Some(gid),
        Some(cid),
        acc,
    );
    conn.execute("UPDATE details SET bx_state = 1 WHERE id = ?1", [bx_row])
        .unwrap();
    let pre_pending = insert_chart_detail(
        &conn,
        t_jan15 + 6,
        detail_type::EXPENSE,
        777,
        Some(gid),
        Some(cid),
        acc,
    );
    conn.execute(
        "UPDATE details SET is_pre = 1, paid = 0 WHERE id = ?1",
        [pre_pending],
    )
    .unwrap();
    let pre_paid = insert_chart_detail(
        &conn,
        t_jan15 + 7,
        detail_type::EXPENSE,
        600,
        Some(gid),
        Some(cid),
        acc,
    );
    conn.execute(
        "UPDATE details SET is_pre = 1, paid = 1 WHERE id = ?1",
        [pre_paid],
    )
    .unwrap();
    let deleted_row = insert_chart_detail(
        &conn,
        t_jan15 + 8,
        detail_type::EXPENSE,
        555,
        Some(gid),
        Some(cid),
        acc,
    );
    conn.execute(
        "UPDATE details SET deleted = 1 WHERE id = ?1",
        [deleted_row],
    )
    .unwrap();
    let income = insert_chart_detail(
        &conn,
        t_dec15 + 2,
        detail_type::INCOME,
        30_000,
        Some(in_gid),
        Some(in_cid),
        acc,
    );
    conn.execute(
        "UPDATE details SET refund_amount_cents = 5000 WHERE id = ?1",
        [income],
    )
    .unwrap();
    let transfer = DetailRepo::new(&conn)
        .insert(&Detail {
            book_id: DEFAULT_BOOK_ID,
            detail_type: detail_type::TRANSFER,
            from_src: 0,
            time_ms: t_dec15 + 3,
            amount_cents: 12_345,
            currency_id: RMB_ID,
            currency_rate_x1000: 1000,
            account_id: Some(acc),
            target_account_id: Some(acc2),
            last_update_ms: t_dec15 + 3,
            ..Default::default()
        })
        .unwrap();
    let _ = transfer;
    insert_chart_detail(
        &conn,
        t_dec15 + 4,
        detail_type::BORROW,
        9_999,
        Some(bg),
        Some(bc),
        acc,
    );
    insert_chart_detail(
        &conn,
        t_dec15 + 5,
        detail_type::EXPENSE,
        9_000_000_000_000,
        Some(gid),
        Some(cid),
        acc,
    );
    insert_chart_detail(
        &conn,
        t_dec15 + 6,
        detail_type::INCOME,
        8_000_000_000_000,
        Some(in_gid),
        Some(in_cid),
        acc,
    );
    // 越界前后一笔：均不得进入任何聚合。
    insert_chart_detail(
        &conn,
        big_start - 1,
        detail_type::EXPENSE,
        1_111,
        Some(gid),
        Some(cid),
        acc,
    );
    insert_chart_detail(
        &conn,
        big_end,
        detail_type::EXPENSE,
        1_111,
        Some(gid),
        Some(cid),
        acc,
    );
    // 跨月/跨年日桶用（短窗口 36 天）。
    let small_start = days_from_civil(2025, 12, 20) * DAY_MS;
    let small_end = days_from_civil(2026, 1, 25) * DAY_MS;
    insert_chart_detail(
        &conn,
        days_from_civil(2025, 12, 31) * DAY_MS + 20 * 3_600_000,
        detail_type::EXPENSE,
        3_100,
        Some(gid),
        Some(cid),
        acc,
    );
    insert_chart_detail(
        &conn,
        days_from_civil(2026, 1, 1) * DAY_MS + 2 * 3_600_000,
        detail_type::EXPENSE,
        3_200,
        Some(gid),
        Some(cid),
        acc,
    );
    insert_chart_detail(
        &conn,
        small_end - 1,
        detail_type::EXPENSE,
        3_300,
        Some(gid),
        Some(cid),
        acc,
    );
    // 负时间戳（1970 前）窗口。
    let neg_start = days_from_civil(1969, 10, 1) * DAY_MS;
    let neg_end = days_from_civil(1970, 4, 1) * DAY_MS;
    insert_chart_detail(
        &conn,
        days_from_civil(1969, 12, 31) * DAY_MS + 23 * 3_600_000,
        detail_type::EXPENSE,
        4_100,
        Some(gid),
        Some(cid),
        acc,
    );
    insert_chart_detail(
        &conn,
        days_from_civil(1970, 1, 1) * DAY_MS + 2 * 3_600_000,
        detail_type::EXPENSE,
        4_200,
        Some(gid),
        Some(cid),
        acc,
    );
    let neg_short_start = days_from_civil(1969, 12, 10) * DAY_MS;
    let neg_short_end = days_from_civil(1970, 1, 10) * DAY_MS;
    let empty_start = days_from_civil(2030, 1, 1) * DAY_MS;
    let empty_end = days_from_civil(2030, 2, 1) * DAY_MS;

    let cases = [
        (big_start, big_end, 0),
        (big_start, big_end, 8 * 3_600_000),
        (big_start, big_end, -5 * 3_600_000),
        (small_start, small_end, 0),
        (small_start, small_end, 8 * 3_600_000),
        (small_start, small_end, -5 * 3_600_000),
        (neg_start, neg_end, 0),
        (neg_start, neg_end, 8 * 3_600_000),
        (neg_short_start, neg_short_end, 0),
        (neg_short_start, neg_short_end, -5 * 3_600_000),
        (empty_start, empty_end, 0),
    ];
    for (start, end, offset) in cases {
        let got = chart_summary_on(&conn, DEFAULT_BOOK_ID, start, end, offset).unwrap();
        let want = legacy_chart_summary_on(&conn, DEFAULT_BOOK_ID, start, end, offset);
        assert_eq!(
            got, want,
            "chart_summary mismatch start={start} end={end} offset={offset}"
        );
    }
}
