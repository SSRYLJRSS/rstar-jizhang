//! WP-07 综合回归测试（A03/A06/A08/A09/A11/A12/A13/A17/B09/B10）。
//!
//! 全部使用合成内存/临时目录数据，不触碰真实账单或外部文件。

#![allow(clippy::unwrap_used, clippy::expect_used)]

use std::path::PathBuf;
use std::time::{SystemTime, UNIX_EPOCH};

use rusqlite::Connection;

use rstar_core::{detail_type, source};
use rstar_storage::repo::account::{Account, AccountRepo};
use rstar_storage::repo::book::{Book, BookRepo};
use rstar_storage::repo::budget::{Budget, BudgetGroup, BudgetRepo};
use rstar_storage::repo::category::{Category, CategoryGroup, CategoryRepo};
use rstar_storage::repo::credit_fee::{CreditFee, CreditFeeRepo};
use rstar_storage::repo::cycle::{Cycle, CycleRepo};
use rstar_storage::repo::detail::{Detail, DetailRepo};
use rstar_storage::repo::template::{
    fields_from_json, fields_to_json, Template, TemplateFields, TemplateRepo,
};
use rstar_storage::seed::{DEFAULT_BOOK_ID, RMB_ID};

use super::*;

fn temp_dir(label: &str) -> PathBuf {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let dir =
        std::env::temp_dir().join(format!("rstar_wp07_{label}_{}_{nanos}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

fn seeded_conn() -> Connection {
    seeded()
}

fn make_account(conn: &Connection, book_id: i64, name: &str, kind: i32) -> i64 {
    AccountRepo::new(conn)
        .insert(&Account {
            book_id,
            name: name.into(),
            kind,
            include_in_net: true,
            ..Default::default()
        })
        .unwrap()
}

fn make_cat_pair(conn: &Connection, book_id: i64, dt: i32, gname: &str, cname: &str) -> (i64, i64) {
    let repo = CategoryRepo::new(conn);
    let gid = repo
        .insert_group(&CategoryGroup {
            book_id,
            detail_type: dt,
            name: gname.into(),
            ..Default::default()
        })
        .unwrap();
    let cid = repo
        .insert_category(&Category {
            book_id,
            group_id: gid,
            detail_type: dt,
            name: cname.into(),
            ..Default::default()
        })
        .unwrap();
    (gid, cid)
}

#[test]
fn a17_rescue_scan_priority_exclusions_token_and_rollback() {
    let dir = temp_dir("rescue");
    let _guard = BridgeGlobalsGuard::new(dir.clone());
    let dir_str = dir.to_string_lossy().to_string();
    let db_path = dir.join("ledger.db");
    let rules_dir = dir.join("rules");
    let safety_dir = dir.join("rstar-restore-safety");
    let backup_dir = dir.join("backups");
    std::fs::create_dir_all(&rules_dir).unwrap();
    std::fs::create_dir_all(&safety_dir).unwrap();
    std::fs::create_dir_all(&backup_dir).unwrap();

    // 1) 损坏主库 + 隐藏回滚库 .ledger.db.rollback-* + restore-journal
    std::fs::write(&db_path, b"corrupt-not-sqlite").unwrap();
    let rb_name = ".ledger.db.rollback-1234-999-0";
    let rb_path = dir.join(rb_name);
    {
        let conn = rstar_storage::open_new(&rb_path).unwrap();
        seed_if_empty(&conn).unwrap();
        DetailRepo::new(&conn)
            .insert(&Detail {
                book_id: DEFAULT_BOOK_ID,
                detail_type: detail_type::EXPENSE,
                time_ms: 1_700_000_000_000,
                amount_cents: 12_345,
                account_id: Some(1),
                remark: Some("绝密备注不应泄露".into()),
                ..Default::default()
            })
            .unwrap();
        let _ = conn.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);");
    }
    std::fs::write(
        dir.join(".ledger.db.restore-journal"),
        format!("rstar-db-swap-v1\nphase=installed\nrollback={rb_name}\nwork=\n"),
    )
    .unwrap();

    // 2) 安全副本（用 VACUUM INTO 保证单文件完整）+ 负例：rules/.restore-rollback-* 与 db_dir/.restore-rollback-* 绝不入候选
    let safety_file = safety_dir.join("rstar-before-restore-1.db");
    {
        let rb_conn = rstar_storage::open(&rb_path).unwrap();
        rb_conn
            .execute("VACUUM INTO ?1", [safety_file.to_string_lossy().as_ref()])
            .unwrap();
    }
    let rules_rb_dir = rules_dir.join(".restore-rollback-abc");
    std::fs::create_dir_all(&rules_rb_dir).unwrap();
    std::fs::write(rules_rb_dir.join("dummy.db"), b"fake").unwrap();
    std::fs::write(dir.join(".restore-rollback-evil"), b"fake").unwrap();

    // inspect 脱敏且隐藏回滚优先
    let info = inspect_db_rescue(dir_str.clone()).unwrap();
    assert_eq!(info.reason, "corrupt_candidate");
    assert!(info.has_pending_journal);
    assert!(info.candidates.len() >= 2, "{:?}", info.candidates);
    assert_eq!(info.candidates[0].source, "restore_journal_rollback");
    for c in &info.candidates {
        assert!(!c.candidate_id.contains('/'));
        assert!(!c.candidate_id.contains('\\'));
        assert!(!c.candidate_id.contains(".."));
        assert!(!c.source.contains("rules"));
        assert!(!c.source.contains(&dir_str));
    }
    assert_eq!(
        info.candidates.len(),
        2,
        "负例 .restore-rollback-* 不得入候选"
    );

    let cand_id = info.candidates[0].candidate_id.clone();

    // 路径穿越/伪造 ID 拒绝
    assert!(verify_rescue_candidate(dir_str.clone(), "../ledger.db".into()).is_err());
    assert!(verify_rescue_candidate(dir_str.clone(), "a/b".into()).is_err());
    assert!(verify_rescue_candidate(dir_str.clone(), "rc_nonexistent".into()).is_err());

    // verify 脱敏摘要
    let verify = verify_rescue_candidate(dir_str.clone(), cand_id.clone()).unwrap();
    assert!(verify.quick_check_ok);
    assert_eq!(verify.schema_version, 13);
    assert_eq!(verify.target_schema_version, 13);
    assert_eq!(verify.books_count, 1);
    assert_eq!(verify.details_count, 1);
    let verify_dbg = format!("{verify:?}");
    assert!(!verify_dbg.contains(&dir_str));
    assert!(!verify_dbg.contains("绝密备注不应泄露"));
    assert!(!verify_dbg.contains("12345"));

    // 未确认/未提交时 discard 必须拒绝
    assert!(discard_db_rescue_artifacts(dir_str.clone(), String::new()).is_err());
    assert!(discard_db_rescue_artifacts(dir_str.clone(), "bogus".into()).is_err());
    assert!(
        discard_db_rescue_artifacts(dir_str.clone(), verify.confirm_token.clone()).is_err(),
        "未提交的 verify token 不得清理现场"
    );

    // 模拟 commit 中途失败：原损坏现场必须还原回 ledger.db
    let fail_res = crate::rescue::commit_db_rescue_inner(
        dir_str.clone(),
        cand_id.clone(),
        verify.confirm_token.clone(),
        true,
    );
    assert!(fail_res.is_err());
    assert_eq!(std::fs::read(&db_path).unwrap(), b"corrupt-not-sqlite");
    assert!(rb_path.exists());

    // 真正 commit 成功并恢复数据
    let app_info = commit_db_rescue(
        dir_str.clone(),
        cand_id.clone(),
        verify.confirm_token.clone(),
    )
    .unwrap();
    assert_eq!(app_info.book_id, DEFAULT_BOOK_ID);
    assert!(dir.join("quarantine").is_dir());
    let reopened = rstar_storage::open(&db_path).unwrap();
    assert_eq!(
        DetailRepo::new(&reopened)
            .list_by_range(DEFAULT_BOOK_ID, 0, i64::MAX)
            .unwrap()
            .len(),
        1
    );

    // 篡改候选使新 token 失效
    let info2 = inspect_db_rescue(dir_str.clone()).unwrap();
    let safety_cand = info2
        .candidates
        .iter()
        .find(|c| c.source == "restore_safety")
        .expect("restore_safety candidate should exist");
    let v2 = verify_rescue_candidate(dir_str.clone(), safety_cand.candidate_id.clone()).unwrap();
    let mut bytes = std::fs::read(&safety_file).unwrap();
    bytes.push(0x42);
    std::fs::write(&safety_file, &bytes).unwrap();
    let tamper_err = commit_db_rescue(
        dir_str.clone(),
        safety_cand.candidate_id.clone(),
        v2.confirm_token,
    )
    .unwrap_err();
    assert!(tamper_err.message.starts_with("RESCUE_ERR:"));

    // 成功恢复后显式 confirm_token 清理允许执行，且不误删主库与 rules/.restore-rollback-*
    discard_db_rescue_artifacts(dir_str.clone(), verify.confirm_token).unwrap();
    assert!(db_path.exists());
    assert!(rules_rb_dir.exists());

    // 释放测试全局连接
    close_global_conn_for_rescue();
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn a03_credit_fee_progress_effective_consumption_predicate() {
    let conn = seeded_conn();
    let card = make_account(&conn, DEFAULT_BOOK_ID, "招行信用卡", 2);
    let debit = make_account(&conn, DEFAULT_BOOK_ID, "储蓄卡", 0);
    CreditFeeRepo::new(&conn)
        .save(&CreditFee {
            account_id: card,
            fee_type: 1, // 笔数
            value_count: 2,
            value_cents: 100_000,
            ..Default::default()
        })
        .unwrap();

    let base_t = 1_700_000_000_000i64;
    let put = |dt: i32,
               src: i32,
               acc: i64,
               target: Option<i64>,
               amt: i64,
               ni: bool,
               bx: i32,
               is_pre: bool,
               paid: Option<bool>,
               offset_days: i64| {
        DetailRepo::new(&conn)
            .insert(&Detail {
                book_id: DEFAULT_BOOK_ID,
                detail_type: dt,
                from_src: src,
                account_id: Some(acc),
                target_account_id: target,
                amount_cents: amt,
                time_ms: base_t + offset_days * 86_400_000,
                not_include: ni,
                bx_state: bx,
                is_pre,
                paid,
                ..Default::default()
            })
            .unwrap();
    };
    // 有效消费：2 笔（同月与次月），合计 30_000
    put(
        detail_type::EXPENSE,
        0,
        card,
        None,
        10_000,
        false,
        0,
        false,
        Some(true),
        0,
    );
    put(
        detail_type::EXPENSE,
        0,
        card,
        None,
        20_000,
        false,
        0,
        false,
        Some(true),
        40,
    );
    // 以下全部应被排除：
    put(
        detail_type::INCOME,
        0,
        card,
        None,
        5_000,
        false,
        0,
        false,
        Some(true),
        1,
    );
    put(
        detail_type::TRANSFER,
        0,
        debit,
        Some(card),
        8_000,
        false,
        0,
        false,
        Some(true),
        2,
    );
    put(
        detail_type::EXPENSE,
        source::REFUND,
        card,
        None,
        3_000,
        false,
        0,
        false,
        Some(true),
        3,
    );
    put(
        detail_type::SYSTEM,
        0,
        card,
        None,
        2_000,
        false,
        0,
        false,
        Some(true),
        4,
    );
    put(
        detail_type::EXPENSE,
        0,
        card,
        None,
        4_000,
        false,
        0,
        true,
        Some(false),
        5,
    );
    put(
        detail_type::EXPENSE,
        0,
        card,
        None,
        6_000,
        true,
        0,
        false,
        Some(true),
        6,
    );
    put(
        detail_type::EXPENSE,
        0,
        card,
        None,
        7_000,
        false,
        1,
        false,
        Some(true),
        7,
    );
    put(
        detail_type::EXPENSE,
        0,
        card,
        None,
        9_000,
        false,
        2,
        false,
        Some(true),
        8,
    );

    let p1 = credit_fee_progress_on(&conn, card, base_t - 1, base_t + 90 * 86_400_000, 0).unwrap();
    assert_eq!(p1.current, 2);
    assert!(p1.met);

    // 切换 fee_type=2 (金额)
    conn.execute(
        "UPDATE credit_fees SET type = 2, value_cents = 25000 WHERE account_id = ?1",
        [card],
    )
    .unwrap();
    let p2 = credit_fee_progress_on(&conn, card, base_t - 1, base_t + 90 * 86_400_000, 0).unwrap();
    assert_eq!(p2.current, 30_000);
    assert!(p2.met);

    // 切换 fee_type=3 (活跃月份数)
    conn.execute(
        "UPDATE credit_fees SET type = 3, value_count = 3 WHERE account_id = ?1",
        [card],
    )
    .unwrap();
    let p3 = credit_fee_progress_on(&conn, card, base_t - 1, base_t + 90 * 86_400_000, 0).unwrap();
    assert_eq!(p3.current, 2);
    assert!(!p3.met);
}

#[test]
fn a06_copy_templates_maps_by_name_and_zeros_missing_or_ambiguous() {
    let conn = seeded_conn();
    let book2 = BookRepo::new(&conn)
        .insert(&Book {
            name: "旅行".into(),
            currency_id: 0,
            month_start: 1,
            ..Default::default()
        })
        .unwrap();
    let src_acc = make_account(&conn, DEFAULT_BOOK_ID, "现金甲", 0);
    let src_dup = make_account(&conn, DEFAULT_BOOK_ID, "重名卡", 0);
    let src_miss = make_account(&conn, DEFAULT_BOOK_ID, "目标无此卡", 0);
    let dst_acc = make_account(&conn, book2, "现金甲", 0);
    let _dst_dup1 = make_account(&conn, book2, "重名卡", 0);
    let _dst_dup2 = make_account(&conn, book2, "重名卡", 0);

    let (src_g, src_c) = make_cat_pair(&conn, DEFAULT_BOOK_ID, 0, "餐饮X", "午餐X");
    let (dst_g, dst_c) = make_cat_pair(&conn, book2, 0, "餐饮X", "午餐X");

    let t_repo = TemplateRepo::new(&conn);
    t_repo
        .insert(&Template {
            book_id: DEFAULT_BOOK_ID,
            name: "T1_mapped".into(),
            detail_json: fields_to_json(&TemplateFields {
                detail_type: 0,
                amount_cents: 1500,
                group_id: src_g,
                category_id: src_c,
                account_id: src_acc,
                target_account_id: src_dup,
                budget_exclude: true,
                ..Default::default()
            }),
            ..Default::default()
        })
        .unwrap();
    t_repo
        .insert(&Template {
            book_id: DEFAULT_BOOK_ID,
            name: "T2_missing".into(),
            detail_json: fields_to_json(&TemplateFields {
                detail_type: 2,
                amount_cents: 500,
                account_id: src_miss,
                target_account_id: src_acc,
                ..Default::default()
            }),
            ..Default::default()
        })
        .unwrap();

    let acc_count_before = AccountRepo::new(&conn).list_by_book(book2).unwrap().len();
    let copied = copy_templates_to_book_on(&conn, DEFAULT_BOOK_ID, book2).unwrap();
    assert_eq!(copied, 2);
    assert_eq!(
        AccountRepo::new(&conn).list_by_book(book2).unwrap().len(),
        acc_count_before,
        "不得自动新建账户"
    );

    let dst_tpls = t_repo.list_by_book(book2).unwrap();
    let f1 = fields_from_json(&dst_tpls[0].detail_json);
    assert_eq!(f1.account_id, dst_acc);
    assert_eq!(f1.target_account_id, 0, "重名账户必须置 0");
    assert_eq!(f1.group_id, dst_g);
    assert_eq!(f1.category_id, dst_c);
    assert!(f1.budget_exclude, "budget_exclude 随模板复制保留");

    let f2 = fields_from_json(&dst_tpls[1].detail_json);
    assert_eq!(f2.account_id, 0, "缺失账户必须置 0");
    assert_eq!(f2.target_account_id, dst_acc);
}

#[test]
fn a08_a09_b09_a13_detail_and_combo_guards_and_budget_exclude() {
    let conn = seeded_conn();
    let book2 = BookRepo::new(&conn)
        .insert(&Book {
            name: "副账本".into(),
            currency_id: 0,
            month_start: 1,
            ..Default::default()
        })
        .unwrap();
    let acc1 = make_account(&conn, DEFAULT_BOOK_ID, "A1", 0);
    let acc2 = make_account(&conn, DEFAULT_BOOK_ID, "A2", 0);
    let (gid, cid) = make_cat_pair(&conn, DEFAULT_BOOK_ID, 0, "吃", "饭");
    let now = 1_700_000_000_000i64;

    // 新建单笔显式 budget_exclude=true，DetailDto 暴露 book_id 与 budget_exclude
    let single_id = save_detail_full_on(
        &conn,
        DetailSaveInput {
            edit_id: 0,
            book_id: DEFAULT_BOOK_ID,
            detail_type: 0,
            amount_cents: 1000,
            group_id: gid,
            category_id: cid,
            account_id: acc1,
            occurred_at_ms: now,
            now_ms: now,
            currency_id: RMB_ID,
            local_date: "2026-12-01".into(),
            budget_exclude: Some(true),
            ..Default::default()
        },
    )
    .unwrap();
    let dto = search_details_page_on(
        &conn,
        DEFAULT_BOOK_ID,
        String::new(),
        SearchFilterDto::default(),
        20,
        0,
    )
    .unwrap()
    .rows
    .into_iter()
    .find(|r| r.id == single_id)
    .unwrap();
    assert_eq!(dto.book_id, DEFAULT_BOOK_ID);
    assert!(dto.budget_exclude);

    // A13: 编辑传 budget_exclude=None 不得清存量 true
    save_detail_full_on(
        &conn,
        DetailSaveInput {
            edit_id: single_id,
            book_id: DEFAULT_BOOK_ID,
            detail_type: 0,
            amount_cents: 1200,
            group_id: gid,
            category_id: cid,
            account_id: acc1,
            occurred_at_ms: now,
            now_ms: now + 1,
            currency_id: RMB_ID,
            local_date: "2026-12-01".into(),
            budget_exclude: None,
            ..Default::default()
        },
    )
    .unwrap();
    assert!(
        DetailRepo::new(&conn)
            .get(single_id)
            .unwrap()
            .budget_exclude
    );

    // A08: 跨账本编辑拒绝
    let cross_err = save_detail_full_on(
        &conn,
        DetailSaveInput {
            edit_id: single_id,
            book_id: book2,
            detail_type: 0,
            amount_cents: 1200,
            group_id: gid,
            category_id: cid,
            account_id: acc1,
            occurred_at_ms: now,
            now_ms: now + 2,
            currency_id: RMB_ID,
            local_date: "2026-12-01".into(),
            ..Default::default()
        },
    )
    .unwrap_err();
    assert!(cross_err.to_string().contains("跨账本"), "{cross_err}");

    // 新建组合带 budget_exclude=true
    let combo_ids = save_detail_combo_on(
        &conn,
        ComboSaveInput {
            edit_group_id: 0,
            book_id: DEFAULT_BOOK_ID,
            detail_type: 0,
            total_cents: 1000,
            group_id: gid,
            category_id: cid,
            occurred_at_ms: now,
            now_ms: now,
            currency_id: RMB_ID,
            local_date: "2026-12-01".into(),
            budget_exclude: Some(true),
            parts: vec![
                ComboPartInput {
                    account_id: acc1,
                    amount_cents: 400,
                    target_account_id: 0,
                },
                ComboPartInput {
                    account_id: acc2,
                    amount_cents: 600,
                    target_account_id: 0,
                },
            ],
            ..Default::default()
        },
    )
    .unwrap();
    // A09: 单笔编辑拒组合行
    assert!(save_detail_full_on(
        &conn,
        DetailSaveInput {
            edit_id: combo_ids[0],
            book_id: DEFAULT_BOOK_ID,
            detail_type: 0,
            amount_cents: 400,
            group_id: gid,
            category_id: cid,
            account_id: acc1,
            occurred_at_ms: now,
            now_ms: now + 5,
            currency_id: RMB_ID,
            local_date: "2026-12-01".into(),
            ..Default::default()
        },
    )
    .is_err());
    // A09: 组合编辑拒普通单笔
    assert!(save_detail_combo_on(
        &conn,
        ComboSaveInput {
            edit_group_id: single_id,
            book_id: DEFAULT_BOOK_ID,
            detail_type: 0,
            total_cents: 1000,
            group_id: gid,
            category_id: cid,
            occurred_at_ms: now,
            now_ms: now + 5,
            currency_id: RMB_ID,
            local_date: "2026-12-01".into(),
            parts: vec![
                ComboPartInput {
                    account_id: acc1,
                    amount_cents: 400,
                    target_account_id: 0
                },
                ComboPartInput {
                    account_id: acc2,
                    amount_cents: 600,
                    target_account_id: 0
                },
            ],
            ..Default::default()
        },
    )
    .is_err());
    // A13: 组合编辑 budget_exclude=None 保留 true
    let edited_combo = save_detail_combo_on(
        &conn,
        ComboSaveInput {
            edit_group_id: combo_ids[0],
            book_id: DEFAULT_BOOK_ID,
            detail_type: 0,
            total_cents: 1200,
            group_id: gid,
            category_id: cid,
            occurred_at_ms: now,
            now_ms: now + 6,
            currency_id: RMB_ID,
            local_date: "2026-12-01".into(),
            budget_exclude: None,
            parts: vec![
                ComboPartInput {
                    account_id: acc1,
                    amount_cents: 500,
                    target_account_id: 0,
                },
                ComboPartInput {
                    account_id: acc2,
                    amount_cents: 700,
                    target_account_id: 0,
                },
            ],
            ..Default::default()
        },
    )
    .unwrap();
    for id in edited_combo {
        assert!(DetailRepo::new(&conn).get(id).unwrap().budget_exclude);
    }

    // B09: 转账新保存恒置 preferential_cents = 0；历史存量行不动
    let tr_id = save_detail_full_on(
        &conn,
        DetailSaveInput {
            edit_id: 0,
            book_id: DEFAULT_BOOK_ID,
            detail_type: i64::from(detail_type::TRANSFER),
            amount_cents: 500,
            account_id: acc1,
            target_account_id: acc2,
            occurred_at_ms: now,
            now_ms: now,
            currency_id: RMB_ID,
            local_date: "2026-12-01".into(),
            preferential_cents: Some(123),
            ..Default::default()
        },
    )
    .unwrap();
    assert_eq!(
        DetailRepo::new(&conn)
            .get(tr_id)
            .unwrap()
            .preferential_cents,
        0
    );
    // 模拟历史存量行
    let hist_tr = DetailRepo::new(&conn)
        .insert(&Detail {
            book_id: DEFAULT_BOOK_ID,
            detail_type: detail_type::TRANSFER,
            amount_cents: 900,
            account_id: Some(acc1),
            target_account_id: Some(acc2),
            time_ms: now,
            preferential_cents: 88,
            ..Default::default()
        })
        .unwrap();
    assert_eq!(
        DetailRepo::new(&conn)
            .get(hist_tr)
            .unwrap()
            .preferential_cents,
        88
    );
    // 编辑历史转账后置 0
    save_detail_full_on(
        &conn,
        DetailSaveInput {
            edit_id: hist_tr,
            book_id: DEFAULT_BOOK_ID,
            detail_type: i64::from(detail_type::TRANSFER),
            amount_cents: 900,
            account_id: acc1,
            target_account_id: acc2,
            occurred_at_ms: now,
            now_ms: now + 10,
            currency_id: RMB_ID,
            local_date: "2026-12-01".into(),
            preferential_cents: None,
            ..Default::default()
        },
    )
    .unwrap();
    assert_eq!(
        DetailRepo::new(&conn)
            .get(hist_tr)
            .unwrap()
            .preferential_cents,
        0
    );
}

#[test]
fn a12_account_save_input_tristate_and_conflicts() {
    let conn = seeded_conn();
    let id = save_account_full_on(
        &conn,
        AccountSaveInput {
            book_id: DEFAULT_BOOK_ID,
            name: "测试卡".into(),
            kind: 2,
            card_num: Some("1234".into()),
            icon: Some("ic_bank".into()),
            expire_date_ms: Some(1_800_000_000_000),
            shared_limit_group: Some("G1".into()),
            clear_card_num: true, // 新建忽略 clear? Wait: 互斥校验先拒绝 clear && Some
            ..Default::default()
        },
    );
    assert!(id.is_err(), "clear && Some 必须拒绝");

    let id = save_account_full_on(
        &conn,
        AccountSaveInput {
            book_id: DEFAULT_BOOK_ID,
            name: "测试卡".into(),
            kind: 2,
            card_num: Some("1234".into()),
            icon: Some("ic_bank".into()),
            expire_date_ms: Some(1_800_000_000_000),
            shared_limit_group: Some("G1".into()),
            ..Default::default()
        },
    )
    .unwrap();

    // 保持原值（None + clear=false）
    save_account_full_on(
        &conn,
        AccountSaveInput {
            id,
            book_id: DEFAULT_BOOK_ID,
            name: "测试卡2".into(),
            kind: 2,
            ..Default::default()
        },
    )
    .unwrap();
    let a = AccountRepo::new(&conn).get(id).unwrap();
    assert_eq!(a.card_num.as_deref(), Some("1234"));
    assert_eq!(a.icon.as_deref(), Some("ic_bank"));
    assert_eq!(a.expire_date, Some(1_800_000_000_000));
    assert_eq!(a.shared_limit_group.as_deref(), Some("G1"));

    // 清空（None + clear=true）
    save_account_full_on(
        &conn,
        AccountSaveInput {
            id,
            book_id: DEFAULT_BOOK_ID,
            name: "测试卡2".into(),
            kind: 2,
            clear_card_num: true,
            clear_icon: true,
            clear_expire_date_ms: true,
            clear_shared_limit_group: true,
            ..Default::default()
        },
    )
    .unwrap();
    let a = AccountRepo::new(&conn).get(id).unwrap();
    assert_eq!(a.card_num, None);
    assert_eq!(a.icon, None);
    assert_eq!(a.expire_date, None);
    assert_eq!(a.shared_limit_group, None);
}

#[test]
fn a11_b10_recycle_restore_and_batch_all_or_nothing() {
    let conn = seeded_conn();
    let dir = temp_dir("recycle_batch");
    let acc1 = make_account(&conn, DEFAULT_BOOK_ID, "A1", 0);
    let acc2 = make_account(&conn, DEFAULT_BOOK_ID, "A2", 0);
    let (gid, cid) = make_cat_pair(&conn, DEFAULT_BOOK_ID, 0, "餐饮", "午饭");
    let now = 1_700_000_000_000i64;

    // 1) A11: 组合软删后恢复任一分片，整组原子恢复
    let combo = save_detail_combo_on(
        &conn,
        ComboSaveInput {
            edit_group_id: 0,
            book_id: DEFAULT_BOOK_ID,
            detail_type: 0,
            total_cents: 1000,
            group_id: gid,
            category_id: cid,
            occurred_at_ms: now,
            now_ms: now,
            currency_id: RMB_ID,
            local_date: "2026-12-01".into(),
            parts: vec![
                ComboPartInput {
                    account_id: acc1,
                    amount_cents: 300,
                    target_account_id: 0,
                },
                ComboPartInput {
                    account_id: acc2,
                    amount_cents: 700,
                    target_account_id: 0,
                },
            ],
            ..Default::default()
        },
    )
    .unwrap();
    DetailRepo::new(&conn).soft_delete_many(&combo).unwrap();
    let rep = restore_recycle_batch_on(
        &conn,
        &BatchRecycleInput {
            book_id: DEFAULT_BOOK_ID,
            scope: 0,
            targets: vec![RecycleTargetRef {
                tab: RECYCLE_TAB_DETAIL,
                id: combo[0],
            }],
            internal_tabs: vec![],
        },
    )
    .unwrap();
    assert_eq!(rep.affected, 1);
    assert_eq!(rep.extra_combo_members, 1);
    for id in &combo {
        assert!(!DetailRepo::new(&conn).get(*id).unwrap().deleted);
    }

    // 2) A11: 退款子单 + 差额行联动恢复 & 禁单独恢复差额行
    let parent = DetailRepo::new(&conn)
        .insert(&Detail {
            book_id: DEFAULT_BOOK_ID,
            detail_type: detail_type::EXPENSE,
            amount_cents: 1000,
            account_id: Some(acc1),
            time_ms: now,
            deleted: true,
            ..Default::default()
        })
        .unwrap();
    let refund_child = DetailRepo::new(&conn)
        .insert(&Detail {
            book_id: DEFAULT_BOOK_ID,
            detail_type: detail_type::SYSTEM,
            from_src: source::REFUND,
            refund_parent_id: Some(parent),
            amount_cents: 400,
            account_id: Some(acc1),
            time_ms: now + 1,
            deleted: true,
            ..Default::default()
        })
        .unwrap();
    let refund_diff = DetailRepo::new(&conn)
        .insert(&Detail {
            book_id: DEFAULT_BOOK_ID,
            detail_type: detail_type::EXPENSE,
            from_src: source::REFUND,
            refund_parent_id: Some(parent),
            amount_cents: 50,
            account_id: Some(acc1),
            time_ms: now + 2,
            deleted: true,
            ..Default::default()
        })
        .unwrap();
    assert!(restore_recycle_on(&conn, RECYCLE_TAB_DETAIL, refund_diff).is_err());
    assert!(
        restore_recycle_on(&conn, RECYCLE_TAB_DETAIL, refund_child).is_err(),
        "父单未恢复应拒绝"
    );
    restore_recycle_on(&conn, RECYCLE_TAB_DETAIL, parent).unwrap();
    restore_recycle_on(&conn, RECYCLE_TAB_DETAIL, refund_child).unwrap();
    assert!(!DetailRepo::new(&conn).get(refund_diff).unwrap().deleted);
    assert_eq!(
        DetailRepo::new(&conn)
            .get(parent)
            .unwrap()
            .refund_amount_cents,
        Some(400)
    );

    // 3) B10: BatchUpdateInput.times_ms 等长校验与保留原时分
    assert!(update_details_batch_on(
        &conn,
        &BatchUpdateInput {
            ids: vec![combo[0], combo[1]],
            group_id: 0,
            category_id: 0,
            account_id: 0,
            time_ms: 0,
            times_ms: Some(vec![now + 100]),
        }
    )
    .is_err());
    update_details_batch_on(
        &conn,
        &BatchUpdateInput {
            ids: vec![combo[0], combo[1]],
            group_id: 0,
            category_id: 0,
            account_id: 0,
            time_ms: 0,
            times_ms: Some(vec![now + 86_400_000, now + 172_800_000]),
        },
    )
    .unwrap();
    assert_eq!(
        DetailRepo::new(&conn).get(combo[0]).unwrap().time_ms,
        now + 86_400_000
    );
    assert_eq!(
        DetailRepo::new(&conn).get(combo[1]).unwrap().time_ms,
        now + 172_800_000
    );

    // 4) B10: scope=1 非法 internal_tabs 整批拒绝
    for bad in [vec![], vec![0, 0], vec![0, 1], vec![9], vec![2, 4]] {
        assert!(
            purge_recycle_batch_on(
                &conn,
                &BatchRecycleInput {
                    book_id: DEFAULT_BOOK_ID,
                    scope: 1,
                    targets: vec![],
                    internal_tabs: bad.clone(),
                },
                &dir,
            )
            .is_err(),
            "bad internal_tabs {bad:?} must fail"
        );
    }

    // 5) B10: scope=2 含全部 8 个 tab 依赖序清空（含 RECYCLE_TAB_BOOK 豁免 book.deleted）
    let del_book = BookRepo::new(&conn)
        .insert(&Book {
            name: "已删本".into(),
            deleted: true,
            ..Default::default()
        })
        .unwrap();
    let del_acc = AccountRepo::new(&conn)
        .insert(&Account {
            book_id: DEFAULT_BOOK_ID,
            name: "删卡".into(),
            deleted: true,
            ..Default::default()
        })
        .unwrap();
    let del_g = CategoryRepo::new(&conn)
        .insert_group(&CategoryGroup {
            book_id: DEFAULT_BOOK_ID,
            detail_type: 0,
            name: "删组".into(),
            deleted: true,
            ..Default::default()
        })
        .unwrap();
    let del_c = CategoryRepo::new(&conn)
        .insert_category(&Category {
            book_id: DEFAULT_BOOK_ID,
            group_id: del_g,
            detail_type: 0,
            name: "删类".into(),
            deleted: true,
            ..Default::default()
        })
        .unwrap();
    let del_bg = BudgetRepo::new(&conn)
        .insert_group(&BudgetGroup {
            book_id: DEFAULT_BOOK_ID,
            name: "删预组".into(),
            deleted: true,
            ..Default::default()
        })
        .unwrap();
    let del_b = BudgetRepo::new(&conn)
        .insert_budget(&Budget {
            book_id: DEFAULT_BOOK_ID,
            month: "2026-12".into(),
            limit_cents: 100,
            deleted: true,
            ..Default::default()
        })
        .unwrap();
    let del_cyc = CycleRepo::new(&conn)
        .insert(&Cycle {
            book_id: DEFAULT_BOOK_ID,
            data_json: Some("{}".into()),
            deleted: true,
            ..Default::default()
        })
        .unwrap();
    let del_d = DetailRepo::new(&conn)
        .insert(&Detail {
            book_id: DEFAULT_BOOK_ID,
            detail_type: 0,
            amount_cents: 10,
            account_id: Some(del_acc),
            time_ms: now,
            deleted: true,
            ..Default::default()
        })
        .unwrap();

    // 跨账本 / 未删目标整批拒且零变更
    assert!(purge_recycle_batch_on(
        &conn,
        &BatchRecycleInput {
            book_id: DEFAULT_BOOK_ID,
            scope: 0,
            targets: vec![
                RecycleTargetRef {
                    tab: RECYCLE_TAB_DETAIL,
                    id: del_d
                },
                RecycleTargetRef {
                    tab: RECYCLE_TAB_DETAIL,
                    id: combo[0]
                }, // 未删！
            ],
            internal_tabs: vec![],
        },
        &dir,
    )
    .is_err());
    assert!(
        DetailRepo::new(&conn).get(del_d).is_ok(),
        "整批失败必须零变更"
    );

    let purge_rep = purge_recycle_batch_on(
        &conn,
        &BatchRecycleInput {
            book_id: DEFAULT_BOOK_ID,
            scope: 2,
            targets: vec![],
            internal_tabs: vec![],
        },
        &dir,
    )
    .unwrap();
    assert_eq!(purge_rep.affected, 8);
    assert!(DetailRepo::new(&conn).get(del_d).is_err());
    assert!(AccountRepo::new(&conn).get(del_acc).is_err());
    assert!(CategoryRepo::new(&conn).get_category(del_c).is_err());
    assert!(CategoryRepo::new(&conn).get_group(del_g).is_err());
    assert!(BudgetRepo::new(&conn).get_budget(del_b).is_err());
    assert!(BudgetRepo::new(&conn).get_group(del_bg).is_err());
    assert!(CycleRepo::new(&conn).get(del_cyc).is_err());
    assert!(BookRepo::new(&conn).get(del_book).is_err());

    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn a13_rule_apis_return_bridge_error_with_rule_err_prefix() {
    // 清理 DB_PATH 使 require_rules_dir 失败，验证 9 个规则 API 均返 BridgeError + RULE_ERR:
    let _guard = BridgeGlobalsGuard::new(temp_dir("rule_err"));
    close_global_conn_for_rescue();
    let msgs = vec![
        invalidate_rule_caches().unwrap_err().message,
        reload_subscriptions().unwrap_err().message,
        rule_subscriptions().unwrap_err().message,
        import_rule_subscription(vec![], None, "file".into(), None, None, false)
            .unwrap_err()
            .message,
        update_rule_subscription(vec![]).unwrap_err().message,
        rename_rule_subscription("x".into(), "y".into())
            .unwrap_err()
            .message,
        set_rule_subscription_enabled("x".into(), true)
            .unwrap_err()
            .message,
        delete_rule_subscription("x".into()).unwrap_err().message,
        delete_rule_subscription_file("x".into())
            .unwrap_err()
            .message,
    ];
    for m in msgs {
        assert!(
            m.starts_with("RULE_ERR:"),
            "expected RULE_ERR: prefix, got {m}"
        );
    }
}

#[test]
fn a05_search_details_page_bx_state_2_matched_net_cents() {
    let conn = seeded_conn();
    let acc = make_account(&conn, DEFAULT_BOOK_ID, "现金", 0);
    let now = 1_700_000_000_000i64;
    // 普通支出 1000（计入 regular）
    DetailRepo::new(&conn)
        .insert(&Detail {
            book_id: DEFAULT_BOOK_ID,
            detail_type: detail_type::EXPENSE,
            amount_cents: 1_000,
            account_id: Some(acc),
            time_ms: now,
            ..Default::default()
        })
        .unwrap();
    // 普通收入 600（计入 regular）
    DetailRepo::new(&conn)
        .insert(&Detail {
            book_id: DEFAULT_BOOK_ID,
            detail_type: detail_type::INCOME,
            amount_cents: 600,
            account_id: Some(acc),
            time_ms: now + 1,
            ..Default::default()
        })
        .unwrap();
    // 已报销支出(bx_state=2) 500 退 150 → matched_net = 350（不计入 regular）
    DetailRepo::new(&conn)
        .insert(&Detail {
            book_id: DEFAULT_BOOK_ID,
            detail_type: detail_type::EXPENSE,
            amount_cents: 500,
            refund_amount_cents: Some(150),
            bx_state: 2,
            account_id: Some(acc),
            time_ms: now + 2,
            ..Default::default()
        })
        .unwrap();

    let all = search_details_page_on(
        &conn,
        DEFAULT_BOOK_ID,
        String::new(),
        SearchFilterDto::default(),
        20,
        0,
    )
    .unwrap();
    assert_eq!(all.expense_cents, 1_000);
    assert_eq!(all.income_cents, 600);
    assert_eq!(all.matched_net_cents, 1_000 + 600 + 350);

    let bx2 = search_details_page_on(
        &conn,
        DEFAULT_BOOK_ID,
        String::new(),
        SearchFilterDto {
            bx_state: 2,
            ..Default::default()
        },
        20,
        0,
    )
    .unwrap();
    assert_eq!(bx2.total_count, 1);
    assert_eq!(bx2.expense_cents, 0);
    assert_eq!(bx2.income_cents, 0);
    assert_eq!(bx2.matched_net_cents, 350);
}

#[test]
fn a17_rescue_abandon_token_and_v12_upgrade() {
    let dir = temp_dir("rescue_abandon");
    let _guard = BridgeGlobalsGuard::new(dir.clone());
    let dir_str = dir.to_string_lossy().to_string();
    let db_path = dir.join("ledger.db");
    let safety_dir = dir.join("rstar-restore-safety");
    std::fs::create_dir_all(&safety_dir).unwrap();
    std::fs::write(&db_path, b"bad").unwrap();

    // 生成一个 v12 候选库，验证 verify 标识 needs_upgrade=true，commit 升至 v13
    let v12_path = safety_dir.join("rstar-before-restore-v12.db");
    {
        let c = Connection::open(&v12_path).unwrap();
        rstar_storage::migrate::migrate_up_to(&c, 12).unwrap();
        seed_if_empty(&c).unwrap();
        let _ = c.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);");
    }
    let info = inspect_db_rescue(dir_str.clone()).unwrap();
    assert_eq!(info.candidates.len(), 1);
    let cid = info.candidates[0].candidate_id.clone();
    let v = verify_rescue_candidate(dir_str.clone(), cid.clone()).unwrap();
    assert_eq!(v.schema_version, 12);
    assert_eq!(v.target_schema_version, 13);
    assert!(v.needs_upgrade);

    // 显式使用 abandon_token 仅清理候选与日志，不破坏 ledger.db
    discard_db_rescue_artifacts(dir_str.clone(), info.abandon_token).unwrap();
    assert!(!v12_path.exists());
    assert!(db_path.exists());

    // 二次造候选走 commit 升级至 v13
    let v12_path2 = safety_dir.join("rstar-before-restore-v12b.db");
    {
        let c = Connection::open(&v12_path2).unwrap();
        rstar_storage::migrate::migrate_up_to(&c, 12).unwrap();
        seed_if_empty(&c).unwrap();
        let _ = c.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);");
    }
    let info2 = inspect_db_rescue(dir_str.clone()).unwrap();
    let v2 =
        verify_rescue_candidate(dir_str.clone(), info2.candidates[0].candidate_id.clone()).unwrap();
    let app = commit_db_rescue(
        dir_str.clone(),
        info2.candidates[0].candidate_id.clone(),
        v2.confirm_token.clone(),
    )
    .unwrap();
    assert_eq!(app.book_id, DEFAULT_BOOK_ID);
    assert_eq!(rstar_storage::peek_version(&db_path).unwrap(), 13);
    discard_db_rescue_artifacts(dir_str, v2.confirm_token).unwrap();

    close_global_conn_for_rescue();
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn b10_restore_batch_midway_failure_rolls_back_all_rows() {
    let conn = seeded_conn();
    let acc = make_account(&conn, DEFAULT_BOOK_ID, "现金", 0);
    let now = 1_700_000_000_000i64;
    let ok_det = DetailRepo::new(&conn)
        .insert(&Detail {
            book_id: DEFAULT_BOOK_ID,
            detail_type: detail_type::EXPENSE,
            amount_cents: 100,
            account_id: Some(acc),
            time_ms: now,
            deleted: true,
            ..Default::default()
        })
        .unwrap();
    let bad_diff = DetailRepo::new(&conn)
        .insert(&Detail {
            book_id: DEFAULT_BOOK_ID,
            detail_type: detail_type::EXPENSE,
            from_src: source::REFUND,
            refund_parent_id: Some(ok_det),
            amount_cents: 20,
            account_id: Some(acc),
            time_ms: now + 1,
            deleted: true,
            ..Default::default()
        })
        .unwrap();
    // ok_det 在前、非法的退款差额行在后 → 整批回滚，ok_det 必须仍处于 deleted=true！
    let err = restore_recycle_batch_on(
        &conn,
        &BatchRecycleInput {
            book_id: DEFAULT_BOOK_ID,
            scope: 0,
            targets: vec![
                RecycleTargetRef {
                    tab: RECYCLE_TAB_DETAIL,
                    id: ok_det,
                },
                RecycleTargetRef {
                    tab: RECYCLE_TAB_DETAIL,
                    id: bad_diff,
                },
            ],
            internal_tabs: vec![],
        },
    )
    .unwrap_err();
    assert!(err.to_string().contains("退款差额行"), "{err}");
    assert!(
        DetailRepo::new(&conn).get(ok_det).unwrap().deleted,
        "中途失败必须整批回滚，先处理的明细不得残留为已恢复"
    );
    assert!(DetailRepo::new(&conn).get(bad_diff).unwrap().deleted);
}
