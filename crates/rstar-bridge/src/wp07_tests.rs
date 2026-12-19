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
            clear_card_num: true, // clear && Some 在新建态同样按互斥冲突拒绝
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

#[test]
fn a11_income_refund_restore_positive_sum_and_cross_book_guard() {
    let conn = seeded_conn();
    let acc = make_account(&conn, DEFAULT_BOOK_ID, "银行卡", 0);
    let (gid, cid) = make_cat_pair(
        &conn,
        DEFAULT_BOOK_ID,
        detail_type::INCOME,
        "工资组",
        "工资",
    );
    let now = 1_700_000_000_000i64;
    let parent_id = save_detail_full_on(
        &conn,
        DetailSaveInput {
            book_id: DEFAULT_BOOK_ID,
            detail_type: i64::from(detail_type::INCOME),
            amount_cents: 1_000,
            account_id: acc,
            group_id: gid,
            category_id: cid,
            occurred_at_ms: now,
            now_ms: now,
            currency_id: RMB_ID,
            local_date: "2026-12-01".into(),
            ..Default::default()
        },
    )
    .unwrap();
    let child_id = save_detail_refund_on(
        &conn,
        RefundSaveInput {
            parent_id,
            account_id: acc,
            amount_cents: 400,
            time_ms: now + 10,
            difference_cents: 0,
            now_ms: now + 10,
            ..Default::default()
        },
    )
    .unwrap();
    let child = DetailRepo::new(&conn).get(child_id).unwrap();
    assert_eq!(child.amount_cents, -400, "收入退款子单带负号");

    // 软删退款子单并把父单 refund_amount_cents 清空，模拟回收站恢复
    DetailRepo::new(&conn).soft_delete(child_id).unwrap();
    let mut parent = DetailRepo::new(&conn).get(parent_id).unwrap();
    parent.refund_amount_cents = None;
    DetailRepo::new(&conn).update(&parent).unwrap();

    restore_recycle_on(&conn, RECYCLE_TAB_DETAIL, child_id).unwrap();
    let parent_after = DetailRepo::new(&conn).get(parent_id).unwrap();
    assert_eq!(
        parent_after.refund_amount_cents,
        Some(400),
        "收入退款子单恢复后父单 refund_amount_cents 必须为正数"
    );

    // 跨账本损坏父单引用必须被拒绝
    let book2 = BookRepo::new(&conn)
        .insert(&Book {
            name: "异本".into(),
            ..Default::default()
        })
        .unwrap();
    let foreign_parent = DetailRepo::new(&conn)
        .insert(&Detail {
            book_id: book2,
            detail_type: detail_type::EXPENSE,
            amount_cents: 500,
            account_id: Some(acc),
            time_ms: now,
            ..Default::default()
        })
        .unwrap();
    let bad_child = DetailRepo::new(&conn)
        .insert(&Detail {
            book_id: DEFAULT_BOOK_ID,
            detail_type: detail_type::SYSTEM,
            from_src: source::REFUND,
            refund_parent_id: Some(foreign_parent),
            amount_cents: 100,
            account_id: Some(acc),
            time_ms: now + 20,
            deleted: true,
            ..Default::default()
        })
        .unwrap();
    let cross_err = restore_recycle_on(&conn, RECYCLE_TAB_DETAIL, bad_child).unwrap_err();
    assert!(
        cross_err.to_string().contains("同一账本"),
        "跨账本父单必须被拒: {cross_err}"
    );
}

#[test]
fn a17_wal_snapshot_token_binding_and_journal_rejection() {
    let dir = temp_dir("rescue_wal");
    let _guard = BridgeGlobalsGuard::new(dir.clone());
    let dir_str = dir.to_string_lossy().to_string();
    let db_path = dir.join("ledger.db");
    let safety_dir = dir.join("rstar-restore-safety");
    std::fs::create_dir_all(&safety_dir).unwrap();
    std::fs::write(&db_path, b"broken-db").unwrap();

    // 构造带未 checkpoint WAL 的 v13 候选库
    let wal_cand = safety_dir.join("rstar-before-restore-wal.db");
    let wal_sidecar = PathBuf::from(format!("{}-wal", wal_cand.display()));
    {
        let conn = rstar_storage::open_new(&wal_cand).unwrap();
        seed_if_empty(&conn).unwrap();
        let _ = conn.execute_batch("PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;");
        DetailRepo::new(&conn)
            .insert(&Detail {
                book_id: DEFAULT_BOOK_ID,
                detail_type: detail_type::EXPENSE,
                time_ms: 1_700_000_000_000,
                amount_cents: 9_999,
                account_id: Some(1),
                ..Default::default()
            })
            .unwrap();
        // 不 checkpoint，直接忘关连接前拷贝 WAL 字节保留独立快照
        std::fs::copy(&wal_sidecar, dir.join("saved.wal")).unwrap();
    }
    let saved_wal = std::fs::read(dir.join("saved.wal")).unwrap();
    if !wal_sidecar.exists() || std::fs::metadata(&wal_sidecar).unwrap().len() == 0 {
        // 若 drop 连接触发自动 checkpoint，重新构造确保存在真实非空 -wal 文件
        let conn = rusqlite::Connection::open(&wal_cand).unwrap();
        conn.execute_batch("PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;")
            .unwrap();
        conn.execute(
            "INSERT INTO details(book_id, detail_type, from_src, time_ms, amount_cents, account_id, deleted)
             VALUES (1, 0, 0, 1700000000001, 8888, 1, 0)",
            [],
        )
        .unwrap();
        let main_bytes = std::fs::read(&wal_cand).unwrap();
        let wal_bytes = std::fs::read(&wal_sidecar).unwrap();
        assert!(!wal_bytes.is_empty(), "应产生真实非空 WAL");
        let _ = saved_wal;
        drop(conn);
        std::fs::write(&wal_cand, main_bytes).unwrap();
        std::fs::write(&wal_sidecar, wal_bytes).unwrap();
    }
    let _ = std::fs::remove_file(dir.join("saved.wal"));

    let main_before = std::fs::read(&wal_cand).unwrap();
    let wal_before = std::fs::read(&wal_sidecar).unwrap();
    let main_mtime_before = std::fs::metadata(&wal_cand).unwrap().modified().unwrap();
    let wal_mtime_before = std::fs::metadata(&wal_sidecar).unwrap().modified().unwrap();

    // 1) verify 只读且不改变主库/-wal 字节与 mtime
    let info = inspect_db_rescue(dir_str.clone()).unwrap();
    assert_eq!(info.candidates.len(), 1);
    let cid = info.candidates[0].candidate_id.clone();
    let v = verify_rescue_candidate(dir_str.clone(), cid.clone()).unwrap();
    assert!(v.quick_check_ok);
    assert!(v.details_count >= 1);
    assert_eq!(std::fs::read(&wal_cand).unwrap(), main_before);
    assert_eq!(std::fs::read(&wal_sidecar).unwrap(), wal_before);
    assert_eq!(
        std::fs::metadata(&wal_cand).unwrap().modified().unwrap(),
        main_mtime_before
    );
    assert_eq!(
        std::fs::metadata(&wal_sidecar).unwrap().modified().unwrap(),
        wal_mtime_before
    );

    // 2) verify 后篡改 -wal 必须令令牌失效
    let mut tampered = wal_before.clone();
    tampered.push(0xAA);
    std::fs::write(&wal_sidecar, &tampered).unwrap();
    let err = commit_db_rescue(dir_str.clone(), cid.clone(), v.confirm_token.clone()).unwrap_err();
    assert!(err.message.contains("RESCUE_ERR:"), "{err:?}");

    // 还原 -wal，重新 verify -> commit 后必须保留全部 WAL 行
    std::fs::write(&wal_sidecar, &wal_before).unwrap();
    let v2 = verify_rescue_candidate(dir_str.clone(), cid.clone()).unwrap();
    commit_db_rescue(dir_str.clone(), cid.clone(), v2.confirm_token.clone()).unwrap();
    let opened = rstar_storage::open(&db_path).unwrap();
    let details_after: i64 = opened
        .query_row("SELECT COUNT(*) FROM details WHERE deleted = 0", [], |r| {
            r.get(0)
        })
        .unwrap();
    assert_eq!(details_after, v2.details_count, "commit 不得丢失 WAL 行");
    drop(opened);

    // 3) 存在非空 -journal 时 verify 必须拒绝
    let journal_path = PathBuf::from(format!("{}-journal", wal_cand.display()));
    std::fs::write(&journal_path, b"hot-rollback-journal").unwrap();
    let j_err = verify_rescue_candidate(dir_str.clone(), cid).unwrap_err();
    assert!(j_err.message.contains("-journal"), "{j_err:?}");

    close_global_conn_for_rescue();
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn a17_backup_roots_derivation_priority_and_exclusions() {
    // 1) Android 包布局纯字符串推导 + 非法包名拒绝
    let derived = crate::rescue::backup_roots_for_db_dir(std::path::Path::new(
        "/data/user/0/com.cxincx.rstar/files",
    ));
    let strings: Vec<String> = derived
        .iter()
        .map(|p| p.to_string_lossy().replace('\\', "/"))
        .collect();
    assert!(strings.iter().any(
        |s| s.ends_with("/storage/emulated/0/Android/data/com.cxincx.rstar/files/R星记账备份")
    ));
    assert!(strings
        .iter()
        .any(|s| s.ends_with("/sdcard/Android/data/com.cxincx.rstar/files/R星记账备份")));

    let data_derived = crate::rescue::backup_roots_for_db_dir(std::path::Path::new(
        "/data/data/com.demo.app/files",
    ));
    assert!(data_derived.iter().any(|p| p
        .to_string_lossy()
        .replace('\\', "/")
        .ends_with("/storage/emulated/0/Android/data/com.demo.app/files/R星记账备份")));

    let bad =
        crate::rescue::backup_roots_for_db_dir(std::path::Path::new("/data/user/0/bad..pkg/files"));
    assert!(!bad
        .iter()
        .any(|p| p.to_string_lossy().contains("Android/data")));

    // 2) 组优先序（旧 db_dir .rollback 必须排在新 backup_root 安全副本之前）+ 三处排除 .restore-rollback-*
    let root = temp_dir("rescue_prio");
    let db_dir = root.join("app_files");
    let safety_dir = db_dir.join("rstar-restore-safety");
    let ext_backup_root = root.join("external_R星记账备份");
    std::fs::create_dir_all(&safety_dir).unwrap();
    std::fs::create_dir_all(&ext_backup_root).unwrap();
    std::fs::write(db_dir.join("ledger.db"), b"bad").unwrap();

    let rb = db_dir.join(".ledger.db.rollback-old");
    {
        let c = rstar_storage::open_new(&rb).unwrap();
        seed_if_empty(&c).unwrap();
    }
    // 排除项：三处放 .restore-rollback-*
    std::fs::write(db_dir.join(".restore-rollback-1"), b"x").unwrap();
    std::fs::write(safety_dir.join(".restore-rollback-2"), b"x").unwrap();
    std::fs::write(ext_backup_root.join(".restore-rollback-3"), b"x").unwrap();

    // 稍后再写 ext_backup_root 里的安全副本，确保 mtime 更新但仍排在 db_dir 之后
    std::thread::sleep(std::time::Duration::from_millis(30));
    let bk = ext_backup_root.join("rstar-before-restore-newer.db");
    {
        let c = rstar_storage::open_new(&bk).unwrap();
        seed_if_empty(&c).unwrap();
    }
    let dir_canon = db_dir.canonicalize().unwrap();
    let info =
        crate::rescue::inspect_db_rescue_inner(&db_dir, &dir_canon, &[ext_backup_root]).unwrap();
    assert_eq!(info.candidates.len(), 2, "应排除全部 .restore-rollback-*");
    assert_eq!(info.candidates[0].source, "db_rollback");
    assert_eq!(info.candidates[1].source, "backup_safety");
    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn a17_v11_upgrade_token_replay_abandon_commit_gate_and_restore_error() {
    let dir = temp_dir("rescue_v11_edge");
    let _guard = BridgeGlobalsGuard::new(dir.clone());
    let dir_str = dir.to_string_lossy().to_string();
    let db_path = dir.join("ledger.db");
    let safety_dir = dir.join("rstar-restore-safety");
    std::fs::create_dir_all(&safety_dir).unwrap();
    std::fs::write(&db_path, b"corrupt").unwrap();

    let v11_path = safety_dir.join("rstar-before-restore-v11.db");
    {
        let c = Connection::open(&v11_path).unwrap();
        rstar_storage::migrate::migrate_up_to(&c, 11).unwrap();
        seed_if_empty(&c).unwrap();
        let _ = c.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);");
    }

    let info = inspect_db_rescue(dir_str.clone()).unwrap();
    assert_eq!(info.candidates.len(), 1);
    let cid = info.candidates[0].candidate_id.clone();

    // abandon_token 绝不可用于 commit
    let ab_err =
        commit_db_rescue(dir_str.clone(), cid.clone(), info.abandon_token.clone()).unwrap_err();
    assert!(ab_err.message.contains("RESCUE_ERR:"), "{ab_err:?}");

    let v = verify_rescue_candidate(dir_str.clone(), cid.clone()).unwrap();
    assert_eq!(v.schema_version, 11);
    assert!(v.needs_upgrade);

    // 正常 commit v11 -> v13
    commit_db_rescue(dir_str.clone(), cid.clone(), v.confirm_token.clone()).unwrap();
    assert_eq!(rstar_storage::peek_version(&db_path).unwrap(), 13);

    // token 重放必须被拒
    let replay_err =
        commit_db_rescue(dir_str.clone(), cid.clone(), v.confirm_token.clone()).unwrap_err();
    assert!(replay_err.message.contains("RESCUE_ERR:"), "{replay_err:?}");

    // recovery_gate 持有期间 discard_db_rescue_artifacts 必须拒绝
    {
        let _gate = crate::recovery_gate::enter("test_busy").unwrap();
        let g_err =
            discard_db_rescue_artifacts(dir_str.clone(), v.confirm_token.clone()).unwrap_err();
        assert!(!g_err.message.is_empty());
    }

    // restore_moved_pairs 遇到无法还原的 quarantine 文件必须返回 Err 而非吞掉
    let existing_q = dir.join("existing-quarantine.db");
    std::fs::write(&existing_q, b"q").unwrap();
    let bad_orig = dir.join("nonexistent-parent-dir").join("ledger.db");
    let rp_err = crate::rescue::test_restore_moved_pairs(&[(bad_orig, existing_q)]).unwrap_err();
    assert!(!rp_err.is_empty());

    close_global_conn_for_rescue();
    let _ = std::fs::remove_dir_all(&dir);
}

#[cfg(unix)]
#[test]
fn a17_symlink_candidate_and_wal_rejected() {
    let dir = temp_dir("rescue_sym");
    let _guard = BridgeGlobalsGuard::new(dir.clone());
    let dir_str = dir.to_string_lossy().to_string();
    let db_path = dir.join("ledger.db");
    let safety_dir = dir.join("rstar-restore-safety");
    std::fs::create_dir_all(&safety_dir).unwrap();
    std::fs::write(&db_path, b"corrupt").unwrap();
    let real = dir.join("real.db");
    {
        let c = rstar_storage::open_new(&real).unwrap();
        seed_if_empty(&c).unwrap();
    }
    std::os::unix::fs::symlink(&real, safety_dir.join("rstar-before-restore-sym.db")).unwrap();
    let info = inspect_db_rescue(dir_str.clone()).unwrap();
    assert!(info.candidates.is_empty(), "符号链接候选必须被排除");

    // 真实普通文件候选 + 符号链接 -wal 边车 -> verify 必须拒绝
    let wal_cand = safety_dir.join("rstar-before-restore-symwal.db");
    {
        let c = rstar_storage::open_new(&wal_cand).unwrap();
        seed_if_empty(&c).unwrap();
    }
    let fake_wal_target = dir.join("real.wal");
    std::fs::write(&fake_wal_target, b"fake-wal").unwrap();
    std::os::unix::fs::symlink(
        &fake_wal_target,
        PathBuf::from(format!("{}-wal", wal_cand.display())),
    )
    .unwrap();
    let info_wal = inspect_db_rescue(dir_str.clone()).unwrap();
    assert_eq!(info_wal.candidates.len(), 1);
    let wal_err =
        verify_rescue_candidate(dir_str, info_wal.candidates[0].candidate_id.clone()).unwrap_err();
    assert!(
        wal_err.message.contains("RESCUE_ERR:") && wal_err.message.contains("WAL"),
        "{wal_err:?}"
    );
    close_global_conn_for_rescue();
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn b10_scope0_order_independence_diff_normalization_and_duplicates() {
    let now = 1_700_000_000_000i64;
    let setup = || {
        let conn = seeded_conn();
        let acc = make_account(&conn, DEFAULT_BOOK_ID, "现金", 0);
        let (gid, cid) = make_cat_pair(&conn, DEFAULT_BOOK_ID, detail_type::EXPENSE, "餐", "午");
        let parent = save_detail_full_on(
            &conn,
            DetailSaveInput {
                book_id: DEFAULT_BOOK_ID,
                detail_type: i64::from(detail_type::EXPENSE),
                amount_cents: 1_000,
                account_id: acc,
                group_id: gid,
                category_id: cid,
                occurred_at_ms: now,
                now_ms: now,
                currency_id: RMB_ID,
                local_date: "2026-12-01".into(),
                ..Default::default()
            },
        )
        .unwrap();
        let child = save_detail_refund_on(
            &conn,
            RefundSaveInput {
                parent_id: parent,
                account_id: acc,
                amount_cents: 300,
                difference_cents: 50,
                time_ms: now + 5,
                now_ms: now + 5,
                ..Default::default()
            },
        )
        .unwrap();
        let diff: i64 = conn
            .query_row(
                "SELECT id FROM details WHERE from_src = ?1 AND detail_type <> ?2 AND refund_parent_id = ?3",
                rusqlite::params![source::REFUND, detail_type::SYSTEM, parent],
                |r| r.get(0),
            )
            .unwrap();
        (conn, parent, child, diff)
    };

    // 1) [child, parent] 与 [parent, child] 结果一致
    let (c1, p1, ch1, d1) = setup();
    for id in [p1, ch1, d1] {
        DetailRepo::new(&c1).soft_delete(id).unwrap();
    }
    let r1 = restore_recycle_batch_on(
        &c1,
        &BatchRecycleInput {
            book_id: DEFAULT_BOOK_ID,
            scope: 0,
            targets: vec![
                RecycleTargetRef {
                    tab: RECYCLE_TAB_DETAIL,
                    id: ch1,
                },
                RecycleTargetRef {
                    tab: RECYCLE_TAB_DETAIL,
                    id: p1,
                },
            ],
            internal_tabs: vec![],
        },
    )
    .unwrap();
    let (c2, p2, ch2, d2) = setup();
    for id in [p2, ch2, d2] {
        DetailRepo::new(&c2).soft_delete(id).unwrap();
    }
    let r2 = restore_recycle_batch_on(
        &c2,
        &BatchRecycleInput {
            book_id: DEFAULT_BOOK_ID,
            scope: 0,
            targets: vec![
                RecycleTargetRef {
                    tab: RECYCLE_TAB_DETAIL,
                    id: p2,
                },
                RecycleTargetRef {
                    tab: RECYCLE_TAB_DETAIL,
                    id: ch2,
                },
            ],
            internal_tabs: vec![],
        },
    )
    .unwrap();
    assert_eq!(r1, r2);
    assert_eq!(r1.requested, 2);
    assert_eq!(r1.affected, 2);
    assert!(!DetailRepo::new(&c1).get(p1).unwrap().deleted);
    assert!(!DetailRepo::new(&c1).get(ch1).unwrap().deleted);
    assert!(!DetailRepo::new(&c1).get(d1).unwrap().deleted);

    // 2) [diff, child] 与 [child, diff] 结果一致；单独 [diff] 在展开阶段直接拒绝
    let (c3, _p3, ch3, d3) = setup();
    DetailRepo::new(&c3).soft_delete(ch3).unwrap();
    DetailRepo::new(&c3).soft_delete(d3).unwrap();
    let only_diff_err = restore_recycle_batch_on(
        &c3,
        &BatchRecycleInput {
            book_id: DEFAULT_BOOK_ID,
            scope: 0,
            targets: vec![RecycleTargetRef {
                tab: RECYCLE_TAB_DETAIL,
                id: d3,
            }],
            internal_tabs: vec![],
        },
    )
    .unwrap_err();
    assert!(only_diff_err.to_string().contains("退款差额行"));
    let r3 = restore_recycle_batch_on(
        &c3,
        &BatchRecycleInput {
            book_id: DEFAULT_BOOK_ID,
            scope: 0,
            targets: vec![
                RecycleTargetRef {
                    tab: RECYCLE_TAB_DETAIL,
                    id: d3,
                },
                RecycleTargetRef {
                    tab: RECYCLE_TAB_DETAIL,
                    id: ch3,
                },
            ],
            internal_tabs: vec![],
        },
    )
    .unwrap();
    let (c4, _p4, ch4, d4) = setup();
    DetailRepo::new(&c4).soft_delete(ch4).unwrap();
    DetailRepo::new(&c4).soft_delete(d4).unwrap();
    let r4 = restore_recycle_batch_on(
        &c4,
        &BatchRecycleInput {
            book_id: DEFAULT_BOOK_ID,
            scope: 0,
            targets: vec![
                RecycleTargetRef {
                    tab: RECYCLE_TAB_DETAIL,
                    id: ch4,
                },
                RecycleTargetRef {
                    tab: RECYCLE_TAB_DETAIL,
                    id: d4,
                },
            ],
            internal_tabs: vec![],
        },
    )
    .unwrap();
    assert_eq!(r3, r4);
    assert_eq!(r3.requested, 2);
    assert_eq!(r3.affected, 2);
    assert_eq!(r3.extra_combo_members, 0);

    // 3) 重复目标在 restore 与 purge 均拒绝
    DetailRepo::new(&c4).soft_delete(ch4).unwrap();
    let dup_restore = restore_recycle_batch_on(
        &c4,
        &BatchRecycleInput {
            book_id: DEFAULT_BOOK_ID,
            scope: 0,
            targets: vec![
                RecycleTargetRef {
                    tab: RECYCLE_TAB_DETAIL,
                    id: ch4,
                },
                RecycleTargetRef {
                    tab: RECYCLE_TAB_DETAIL,
                    id: ch4,
                },
            ],
            internal_tabs: vec![],
        },
    )
    .unwrap_err();
    assert!(dup_restore.to_string().contains("重复"));
    let dup_purge = purge_recycle_batch_on(
        &c4,
        &BatchRecycleInput {
            book_id: DEFAULT_BOOK_ID,
            scope: 0,
            targets: vec![
                RecycleTargetRef {
                    tab: RECYCLE_TAB_DETAIL,
                    id: ch4,
                },
                RecycleTargetRef {
                    tab: RECYCLE_TAB_DETAIL,
                    id: ch4,
                },
            ],
            internal_tabs: vec![],
        },
        std::path::Path::new("unused_photos"),
    )
    .unwrap_err();
    assert!(dup_purge.to_string().contains("重复"));
}

fn setup_all_8_deleted_recycle_tabs(
    conn: &Connection,
    now: i64,
) -> (i64, i64, i64, i64, i64, i64, i64, i64) {
    let acc = make_account(conn, DEFAULT_BOOK_ID, "已删户", 0);
    let (gid, cid) = make_cat_pair(conn, DEFAULT_BOOK_ID, detail_type::EXPENSE, "组X", "类X");
    let bg = BudgetRepo::new(conn)
        .insert_group(&BudgetGroup {
            book_id: DEFAULT_BOOK_ID,
            name: "预算组X".into(),
            ..Default::default()
        })
        .unwrap();
    let bid = BudgetRepo::new(conn)
        .insert_budget(&Budget {
            book_id: DEFAULT_BOOK_ID,
            month: "2023-11".into(),
            limit_cents: 50_000,
            ..Default::default()
        })
        .unwrap();
    let cyc = CycleRepo::new(conn)
        .insert(&Cycle {
            book_id: DEFAULT_BOOK_ID,
            data_json: Some("{}".into()),
            ..Default::default()
        })
        .unwrap();
    let det = DetailRepo::new(conn)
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
    let del_book = BookRepo::new(conn)
        .insert(&Book {
            name: "已删本".into(),
            deleted: true,
            ..Default::default()
        })
        .unwrap();
    for sql in [
        format!("UPDATE accounts SET deleted = 1 WHERE id = {acc}"),
        format!("UPDATE type_groups SET deleted = 1 WHERE id = {gid}"),
        format!("UPDATE categories SET deleted = 1 WHERE id = {cid}"),
        format!("UPDATE budget_groups SET deleted = 1 WHERE id = {bg}"),
        format!("UPDATE budgets SET deleted = 1 WHERE id = {bid}"),
        format!("UPDATE cycles SET deleted = 1 WHERE id = {cyc}"),
    ] {
        conn.execute(&sql, []).unwrap();
    }
    (det, acc, gid, cid, del_book, bg, bid, cyc)
}

#[test]
fn b10_scope1_whitelists() {
    let conn = seeded_conn();
    let now = 1_700_000_000_000i64;
    let (det, acc, gid, cid, del_book, bg, bid, cyc) = setup_all_8_deleted_recycle_tabs(&conn, now);

    // scope=1 全部合法白名单组合正向校验（每组前重设软删确保真实命中）
    for tabs in [
        vec![0],
        vec![1],
        vec![2],
        vec![3],
        vec![2, 3],
        vec![4],
        vec![5],
        vec![6],
        vec![5, 6],
        vec![7],
    ] {
        for &t in &tabs {
            let sql = match t {
                0 => format!("UPDATE details SET deleted = 1 WHERE id = {det}"),
                1 => format!("UPDATE accounts SET deleted = 1 WHERE id = {acc}"),
                2 => format!("UPDATE type_groups SET deleted = 1 WHERE id = {gid}"),
                3 => format!("UPDATE categories SET deleted = 1 WHERE id = {cid}"),
                4 => format!("UPDATE books SET deleted = 1 WHERE id = {del_book}"),
                5 => format!("UPDATE budget_groups SET deleted = 1 WHERE id = {bg}"),
                6 => format!("UPDATE budgets SET deleted = 1 WHERE id = {bid}"),
                7 => format!("UPDATE cycles SET deleted = 1 WHERE id = {cyc}"),
                _ => unreachable!(),
            };
            conn.execute(&sql, []).unwrap();
        }
        let expected = i64::try_from(tabs.len()).unwrap();
        let rep = restore_recycle_batch_on(
            &conn,
            &BatchRecycleInput {
                book_id: DEFAULT_BOOK_ID,
                scope: 1,
                targets: vec![],
                internal_tabs: tabs,
            },
        )
        .unwrap();
        assert_eq!(rep.requested, expected);
        assert_eq!(rep.affected, expected);
    }
    assert!(!BookRepo::new(&conn).get(del_book).unwrap().deleted);
    assert!(!DetailRepo::new(&conn).get(det).unwrap().deleted);
}

#[test]
fn b10_scope2_restore_order_and_failpoint_rollback() {
    let conn = seeded_conn();
    let photo_dir = temp_dir("scope2_fp");
    let now = 1_700_000_000_000i64;
    let (det, acc, gid, cid, del_book, bg, bid, cyc) = setup_all_8_deleted_recycle_tabs(&conn, now);
    let mark_all_deleted = |c: &Connection| {
        for sql in [
            format!("UPDATE details SET deleted = 1 WHERE id = {det}"),
            format!("UPDATE accounts SET deleted = 1 WHERE id = {acc}"),
            format!("UPDATE type_groups SET deleted = 1 WHERE id = {gid}"),
            format!("UPDATE categories SET deleted = 1 WHERE id = {cid}"),
            format!("UPDATE budget_groups SET deleted = 1 WHERE id = {bg}"),
            format!("UPDATE budgets SET deleted = 1 WHERE id = {bid}"),
            format!("UPDATE cycles SET deleted = 1 WHERE id = {cyc}"),
            format!("UPDATE books SET deleted = 1 WHERE id = {del_book}"),
        ] {
            c.execute(&sql, []).unwrap();
        }
    };
    let assert_all_deleted = |c: &Connection| {
        assert!(DetailRepo::new(c).get(det).unwrap().deleted);
        assert!(AccountRepo::new(c).get(acc).unwrap().deleted);
        assert!(CategoryRepo::new(c).get_group(gid).unwrap().deleted);
        assert!(CategoryRepo::new(c).get_category(cid).unwrap().deleted);
        assert!(BudgetRepo::new(c).get_group(bg).unwrap().deleted);
        assert!(BudgetRepo::new(c).get_budget(bid).unwrap().deleted);
        assert!(CycleRepo::new(c).get(cyc).unwrap().deleted);
        assert!(BookRepo::new(c).get(del_book).unwrap().deleted);
    };

    // 1) scope=2 恢复中途 failpoint（末尾 RECYCLE_TAB_DETAIL）→ 全 8 tab 整批回滚
    TEST_RESTORE_ORDER_TRACE.with(|v| v.borrow_mut().clear());
    TEST_RESTORE_FAIL_AT_TAB.with(|c| c.set(Some(RECYCLE_TAB_DETAIL)));
    let r_fp = restore_recycle_batch_on(
        &conn,
        &BatchRecycleInput {
            book_id: DEFAULT_BOOK_ID,
            scope: 2,
            targets: vec![],
            internal_tabs: vec![],
        },
    );
    TEST_RESTORE_FAIL_AT_TAB.with(|c| c.set(None));
    assert!(r_fp.is_err());
    let trace_fail = TEST_RESTORE_ORDER_TRACE.with(|v| v.borrow().clone());
    assert_eq!(trace_fail, RECYCLE_RESTORE_ORDER.to_vec());
    assert_all_deleted(&conn);

    // 2) scope=2 恢复正向（含已删账本 RECYCLE_TAB_BOOK 豁免）→ 严格按 RECYCLE_RESTORE_ORDER 执行
    TEST_RESTORE_ORDER_TRACE.with(|v| v.borrow_mut().clear());
    let r_ok = restore_recycle_batch_on(
        &conn,
        &BatchRecycleInput {
            book_id: DEFAULT_BOOK_ID,
            scope: 2,
            targets: vec![],
            internal_tabs: vec![],
        },
    )
    .unwrap();
    let trace_ok = TEST_RESTORE_ORDER_TRACE.with(|v| v.borrow().clone());
    assert_eq!(trace_ok, RECYCLE_RESTORE_ORDER.to_vec());
    assert_eq!(r_ok.requested, 8);
    assert_eq!(r_ok.affected, 8);
    assert_eq!(r_ok.extra_combo_members, 0);
    assert!(!DetailRepo::new(&conn).get(det).unwrap().deleted);
    assert!(!AccountRepo::new(&conn).get(acc).unwrap().deleted);
    assert!(!CategoryRepo::new(&conn).get_group(gid).unwrap().deleted);
    assert!(!CategoryRepo::new(&conn).get_category(cid).unwrap().deleted);
    assert!(!BudgetRepo::new(&conn).get_group(bg).unwrap().deleted);
    assert!(!BudgetRepo::new(&conn).get_budget(bid).unwrap().deleted);
    assert!(!CycleRepo::new(&conn).get(cyc).unwrap().deleted);
    assert!(!BookRepo::new(&conn).get(del_book).unwrap().deleted);

    // 3) scope=2 彻底删除中途 failpoint（末尾 RECYCLE_TAB_BOOK）→ 全 8 tab 整批回滚
    mark_all_deleted(&conn);
    TEST_PURGE_FAIL_AT_TAB.with(|c| c.set(Some(RECYCLE_TAB_BOOK)));
    let fp_res = purge_recycle_batch_on(
        &conn,
        &BatchRecycleInput {
            book_id: DEFAULT_BOOK_ID,
            scope: 2,
            targets: vec![],
            internal_tabs: vec![],
        },
        &photo_dir,
    );
    TEST_PURGE_FAIL_AT_TAB.with(|c| c.set(None));
    assert!(fp_res.is_err());
    assert_all_deleted(&conn);
    let _ = std::fs::remove_dir_all(&photo_dir);
}

#[test]
fn b10_batch_purge_photo_tombstones_once_on_commit_zero_on_rollback() {
    let dir = temp_dir("purge_tombstone");
    let _guard = BridgeGlobalsGuard::new(dir.clone());
    *DB_PATH.lock().unwrap() = Some(dir.join("ledger.db"));
    let conn = rstar_storage::open_new(&dir.join("ledger.db")).unwrap();
    seed_if_empty(&conn).unwrap();
    let acc = make_account(&conn, DEFAULT_BOOK_ID, "现金", 0);
    let now = 1_700_000_000_000i64;
    let photo_det = DetailRepo::new(&conn)
        .insert(&Detail {
            book_id: DEFAULT_BOOK_ID,
            detail_type: detail_type::EXPENSE,
            amount_cents: 100,
            account_id: Some(acc),
            time_ms: now,
            img_json: Some(r#"["p/2026/a.jpg"]"#.into()),
            deleted: true,
            ..Default::default()
        })
        .unwrap();
    let live_det = DetailRepo::new(&conn)
        .insert(&Detail {
            book_id: DEFAULT_BOOK_ID,
            detail_type: detail_type::EXPENSE,
            amount_cents: 200,
            account_id: Some(acc),
            time_ms: now + 1,
            deleted: false,
            ..Default::default()
        })
        .unwrap();
    let ops_path = rstar_storage::photo_sync::sync_dir_for_db(&dir.join("ledger.db"))
        .join(rstar_storage::photo_sync::DELETE_OPS_FILE);

    // 1 个合法已删 + 1 个未删非法目标 -> 整批回滚，零物理删且零墓碑
    let err = purge_recycle_batch_on(
        &conn,
        &BatchRecycleInput {
            book_id: DEFAULT_BOOK_ID,
            scope: 0,
            targets: vec![
                RecycleTargetRef {
                    tab: RECYCLE_TAB_DETAIL,
                    id: photo_det,
                },
                RecycleTargetRef {
                    tab: RECYCLE_TAB_DETAIL,
                    id: live_det,
                },
            ],
            internal_tabs: vec![],
        },
        &dir,
    )
    .unwrap_err();
    assert!(!err.to_string().is_empty());
    assert!(DetailRepo::new(&conn).get(photo_det).is_ok());
    assert!(!ops_path.exists());

    // 事务内已物理删除首条含图明细后、后续 tab 注入失败 -> 回滚且零墓碑
    let del_acc = AccountRepo::new(&conn)
        .insert(&Account {
            book_id: DEFAULT_BOOK_ID,
            name: "待删卡".into(),
            deleted: true,
            ..Default::default()
        })
        .unwrap();
    TEST_PURGE_FAIL_AT_TAB.with(|c| c.set(Some(RECYCLE_TAB_ACCOUNT)));
    let mid_err = purge_recycle_batch_on(
        &conn,
        &BatchRecycleInput {
            book_id: DEFAULT_BOOK_ID,
            scope: 0,
            targets: vec![
                RecycleTargetRef {
                    tab: RECYCLE_TAB_DETAIL,
                    id: photo_det,
                },
                RecycleTargetRef {
                    tab: RECYCLE_TAB_ACCOUNT,
                    id: del_acc,
                },
            ],
            internal_tabs: vec![],
        },
        &dir,
    )
    .unwrap_err();
    TEST_PURGE_FAIL_AT_TAB.with(|c| c.set(None));
    assert!(mid_err.to_string().contains("injected purge failure"));
    assert!(DetailRepo::new(&conn).get(photo_det).is_ok());
    assert!(AccountRepo::new(&conn).get(del_acc).is_ok());
    assert!(!ops_path.exists());

    // 仅传合法已删明细 -> commit 后一次性写入 1 条墓碑
    purge_recycle_batch_on(
        &conn,
        &BatchRecycleInput {
            book_id: DEFAULT_BOOK_ID,
            scope: 0,
            targets: vec![RecycleTargetRef {
                tab: RECYCLE_TAB_DETAIL,
                id: photo_det,
            }],
            internal_tabs: vec![],
        },
        &dir,
    )
    .unwrap();
    assert!(DetailRepo::new(&conn).get(photo_det).is_err());
    let text = std::fs::read_to_string(&ops_path).unwrap();
    assert_eq!(text.lines().count(), 1, "{text}");
    assert!(text.contains("p/2026/a.jpg"));
    close_global_conn_for_rescue();
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn b10_batch_update_times_ms_rejects_non_positive_and_rolls_back() {
    let conn = seeded_conn();
    let acc = make_account(&conn, DEFAULT_BOOK_ID, "现金", 0);
    let now = 1_700_000_000_000i64;
    let d1 = DetailRepo::new(&conn)
        .insert(&Detail {
            book_id: DEFAULT_BOOK_ID,
            detail_type: detail_type::EXPENSE,
            amount_cents: 100,
            account_id: Some(acc),
            time_ms: now,
            ..Default::default()
        })
        .unwrap();
    let d2 = DetailRepo::new(&conn)
        .insert(&Detail {
            book_id: DEFAULT_BOOK_ID,
            detail_type: detail_type::EXPENSE,
            amount_cents: 200,
            account_id: Some(acc),
            time_ms: now + 100,
            ..Default::default()
        })
        .unwrap();
    let err = update_details_batch_on(
        &conn,
        &BatchUpdateInput {
            ids: vec![d1, d2],
            group_id: 0,
            category_id: 0,
            account_id: 0,
            time_ms: 0,
            times_ms: Some(vec![now + 5_000, 0]),
        },
    )
    .unwrap_err();
    assert!(err.to_string().contains("非法时间值"), "{err}");
    assert_eq!(DetailRepo::new(&conn).get(d1).unwrap().time_ms, now);
    assert_eq!(DetailRepo::new(&conn).get(d2).unwrap().time_ms, now + 100);
}

#[test]
fn a07_auto_settings_three_state_target_book() {
    let conn = seeded_conn();
    let now = 1_700_000_000_000i64;
    let cfg = rstar_storage::repo::ConfigRepo::new(&conn);

    // 1) 有效目标账本
    let live = auto_settings_on(&conn, now, 8 * 3_600_000).unwrap();
    assert!(!live.target_book_deleted);
    assert!(!live.target_book_name.is_empty());

    // 2) 软删目标账本
    let book2 = BookRepo::new(&conn)
        .insert(&Book {
            name: "软删目标本".into(),
            deleted: true,
            ..Default::default()
        })
        .unwrap();
    cfg.set(crate::auto::CONFIG_AUTO_BOOK, &book2.to_string())
        .unwrap();
    let deleted = auto_settings_on(&conn, now, 8 * 3_600_000).unwrap();
    assert!(deleted.target_book_deleted);
    assert_eq!(deleted.target_book_name, "软删目标本");

    // 3) 不存在的目标账本
    cfg.set(crate::auto::CONFIG_AUTO_BOOK, "999999").unwrap();
    let missing = auto_settings_on(&conn, now, 8 * 3_600_000).unwrap();
    assert!(missing.target_book_deleted);
    assert!(missing.target_book_name.is_empty());
}

#[test]
fn a13_template_rename_preserves_budget_exclude() {
    let conn = seeded_conn();
    let acc = make_account(&conn, DEFAULT_BOOK_ID, "现金", 0);
    let (gid, cid) = make_cat_pair(&conn, DEFAULT_BOOK_ID, detail_type::EXPENSE, "餐", "早");
    let now = 1_700_000_000_000i64;
    let det = save_detail_full_on(
        &conn,
        DetailSaveInput {
            book_id: DEFAULT_BOOK_ID,
            detail_type: i64::from(detail_type::EXPENSE),
            amount_cents: 800,
            account_id: acc,
            group_id: gid,
            category_id: cid,
            occurred_at_ms: now,
            now_ms: now,
            currency_id: RMB_ID,
            local_date: "2026-12-01".into(),
            budget_exclude: Some(true),
            ..Default::default()
        },
    )
    .unwrap();
    let tid = insert_template_from_detail_on(&conn, det, "原模板名".into()).unwrap();
    let before = fields_from_json(&TemplateRepo::new(&conn).get(tid).unwrap().detail_json);
    assert!(before.budget_exclude);

    save_template_on(
        &conn,
        TemplateSaveInput {
            edit_id: tid,
            book_id: DEFAULT_BOOK_ID,
            name: "改名模板".into(),
            detail_type: i64::from(detail_type::EXPENSE),
            amount_cents: 800,
            account_id: acc,
            group_id: gid,
            category_id: cid,
            ..Default::default()
        },
    )
    .unwrap();
    let after = fields_from_json(&TemplateRepo::new(&conn).get(tid).unwrap().detail_json);
    assert!(after.budget_exclude, "编辑/改名模板不得丢失 budget_exclude");
}

#[test]
fn a05_search_page_real_refund_and_diff_no_double_count() {
    let conn = seeded_conn();
    let acc = make_account(&conn, DEFAULT_BOOK_ID, "现金", 0);
    let (gid, cid) = make_cat_pair(&conn, DEFAULT_BOOK_ID, detail_type::EXPENSE, "餐", "晚");
    let now = 1_700_000_000_000i64;
    let parent = save_detail_full_on(
        &conn,
        DetailSaveInput {
            book_id: DEFAULT_BOOK_ID,
            detail_type: i64::from(detail_type::EXPENSE),
            amount_cents: 1_000,
            account_id: acc,
            group_id: gid,
            category_id: cid,
            occurred_at_ms: now,
            now_ms: now,
            currency_id: RMB_ID,
            local_date: "2026-12-01".into(),
            ..Default::default()
        },
    )
    .unwrap();
    save_detail_refund_on(
        &conn,
        RefundSaveInput {
            parent_id: parent,
            account_id: acc,
            amount_cents: 300,
            difference_cents: 50,
            time_ms: now + 10,
            now_ms: now + 10,
            ..Default::default()
        },
    )
    .unwrap();
    // 全部设为已报销(bx_state=2)，并在 hide_system=false 下检索
    conn.execute("UPDATE details SET bx_state = 2", []).unwrap();
    conn.execute(
        "INSERT OR REPLACE INTO configs(key, value) VALUES ('hide_system_bills', '0')",
        [],
    )
    .unwrap();
    let page = search_details_page_on(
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
    assert_eq!(page.matched_net_cents, 700, "退款子单与差额行不得双计");
    assert_eq!(page.expense_cents, 0);
    assert_eq!(page.income_cents, 0);
}

#[test]
fn a12_edit_updates_and_create_ignores_clear_when_none() {
    let conn = seeded_conn();
    // 新建时 clear_*=true 且 field=None 忽略，不报错
    let id = save_account_full_on(
        &conn,
        AccountSaveInput {
            book_id: DEFAULT_BOOK_ID,
            name: "忽略清除卡".into(),
            kind: 2,
            clear_card_num: true,
            clear_icon: true,
            clear_expire_date_ms: true,
            clear_shared_limit_group: true,
            ..Default::default()
        },
    )
    .unwrap();
    // 编辑态 Some(新值) 全部更新
    save_account_full_on(
        &conn,
        AccountSaveInput {
            id,
            book_id: DEFAULT_BOOK_ID,
            name: "忽略清除卡".into(),
            kind: 2,
            card_num: Some("5678".into()),
            icon: Some("ic_visa".into()),
            expire_date_ms: Some(1_900_000_000_000),
            shared_limit_group: Some("G2".into()),
            ..Default::default()
        },
    )
    .unwrap();
    let acc = AccountRepo::new(&conn).get(id).unwrap();
    assert_eq!(acc.card_num.as_deref(), Some("5678"));
    assert_eq!(acc.icon.as_deref(), Some("ic_visa"));
    assert_eq!(acc.expire_date, Some(1_900_000_000_000));
    assert_eq!(acc.shared_limit_group.as_deref(), Some("G2"));
}

#[test]
fn b09_combo_transfer_zeroes_preferential_cents() {
    let conn = seeded_conn();
    let a1 = make_account(&conn, DEFAULT_BOOK_ID, "卡A", 0);
    let a2 = make_account(&conn, DEFAULT_BOOK_ID, "卡B", 0);
    let a3 = make_account(&conn, DEFAULT_BOOK_ID, "卡C", 0);
    let now = 1_700_000_000_000i64;
    let ids = save_detail_combo_on(
        &conn,
        ComboSaveInput {
            book_id: DEFAULT_BOOK_ID,
            detail_type: i64::from(detail_type::TRANSFER),
            total_cents: 800,
            target_account_id: a3,
            occurred_at_ms: now,
            now_ms: now,
            currency_id: RMB_ID,
            local_date: "2026-12-01".into(),
            preferential_cents: 99,
            parts: vec![
                ComboPartInput {
                    account_id: a1,
                    amount_cents: 500,
                    target_account_id: a3,
                },
                ComboPartInput {
                    account_id: a2,
                    amount_cents: 300,
                    target_account_id: a3,
                },
            ],
            ..Default::default()
        },
    )
    .unwrap();
    let gid = DetailRepo::new(&conn)
        .get(ids[0])
        .unwrap()
        .combo_group_id
        .unwrap();
    let mut stmt = conn
        .prepare("SELECT preferential_cents FROM details WHERE combo_group_id = ?1")
        .unwrap();
    let prefs: Vec<i64> = stmt
        .query_map([gid], |r| r.get(0))
        .unwrap()
        .collect::<Result<Vec<_>, _>>()
        .unwrap();
    assert_eq!(prefs, vec![0, 0]);
}

#[test]
fn a06_duplicate_category_and_same_name_diff_kind_account_zero() {
    let conn = seeded_conn();
    let src_acc = make_account(&conn, DEFAULT_BOOK_ID, "同名账户", 0);
    let (src_g, src_c) =
        make_cat_pair(&conn, DEFAULT_BOOK_ID, detail_type::EXPENSE, "餐组", "重名");
    let book2 = BookRepo::new(&conn)
        .insert(&Book {
            name: "目标本".into(),
            ..Default::default()
        })
        .unwrap();
    // 目标本账户同名但不同类型 -> 置 0
    make_account(&conn, book2, "同名账户", 2);
    // 目标本同名分类重复 2 个 -> 置 0
    let (dst_g, _) = make_cat_pair(&conn, book2, detail_type::EXPENSE, "餐组", "重名");
    CategoryRepo::new(&conn)
        .insert_category(&Category {
            book_id: book2,
            group_id: dst_g,
            detail_type: detail_type::EXPENSE,
            name: "重名".into(),
            ..Default::default()
        })
        .unwrap();
    TemplateRepo::new(&conn)
        .insert(&Template {
            book_id: DEFAULT_BOOK_ID,
            name: "冲突模板".into(),
            detail_json: fields_to_json(&TemplateFields {
                detail_type: detail_type::EXPENSE,
                amount_cents: 100,
                account_id: src_acc,
                group_id: src_g,
                category_id: src_c,
                ..Default::default()
            }),
            ..Default::default()
        })
        .unwrap();
    let copied = copy_templates_to_book_on(&conn, DEFAULT_BOOK_ID, book2).unwrap();
    assert_eq!(copied, 1);
    let dst_tpl = TemplateRepo::new(&conn)
        .list_by_book(book2)
        .unwrap()
        .into_iter()
        .find(|t| t.name == "冲突模板")
        .unwrap();
    let f = fields_from_json(&dst_tpl.detail_json);
    assert_eq!(f.account_id, 0, "同名不同类型账户必须置 0");
    assert_eq!(f.group_id, dst_g);
    assert_eq!(f.category_id, 0, "目标本重名分类必须置 0");
}
