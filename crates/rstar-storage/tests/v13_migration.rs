#![allow(clippy::unwrap_used)]

use std::path::PathBuf;

use rstar_core::{detail_type, source};
use rstar_storage::backup::{
    create_v13_safety_copy, inspect_legacy_snapshot, list_snapshots, prepare_confirmed_candidate,
    restore_prepared_with_safety, V13_SAFETY_PREFIX,
};
use rstar_storage::backup_package::{write_package, RuleInput};
use rstar_storage::migrate::{
    current_version, migrate, migrate_candidate_with_expected, migrate_up_to,
    migrate_v12_to_v13_with_expected, migrate_v13_in_tx, MigrationExpectation, SCHEMA_VERSION,
};
use rstar_storage::repo::{AccountRepo, DetailRepo};
use rstar_storage::restore_bundle::{commit_restore, confirm_restore, inspect_bundle};
use rstar_storage::{apply_pragmas, open, seed};
use rusqlite::Connection;

fn temp_dir(tag: &str) -> PathBuf {
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let dir = std::env::temp_dir().join(format!("rstar-v13-{tag}-{}-{nanos}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

/// 构造含碰撞周期 #1、父单 #1、退款子单 #10、差额行 #11、悬空孤儿 #12、NULL 父孤儿 #13 的 v12 库。
fn build_v12_refund_collision_db(path: &std::path::Path) {
    let conn = Connection::open(path).unwrap();
    apply_pragmas(&conn, false).unwrap();
    migrate_up_to(&conn, 12).unwrap();
    assert_eq!(current_version(&conn).unwrap(), 12);
    seed::seed_default_data(&conn).unwrap();
    let acc: i64 = conn
        .query_row(
            "SELECT id FROM accounts WHERE deleted = 0 ORDER BY id LIMIT 1",
            [],
            |r| r.get(0),
        )
        .unwrap();
    let (gid, cid): (i64, i64) = conn
        .query_row(
            "SELECT g.id, c.id FROM type_groups g JOIN categories c ON c.group_id = g.id
             WHERE g.detail_type = 0 LIMIT 1",
            [],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .unwrap();

    // 周期 id = 1（与父明细 id = 1 故意同号碰撞）
    conn.execute(
        "INSERT INTO cycles(id, book_id, account_id, amount_cents, cycle_type, next_create_ms, detail_type, deleted)
         VALUES (1, 1, ?1, 50000, 2, 1700000000000, 0, 0)",
        rusqlite::params![acc],
    )
    .unwrap();
    // 周期生成行（from_src = 3, cycle_id = 1）
    conn.execute(
        "INSERT INTO details(id, book_id, detail_type, from_src, time_ms, amount_cents, account_id, group_id, category_id, cycle_id, deleted)
         VALUES (2, 1, 0, ?1, 1700000000000, 50000, ?2, ?3, ?4, 1, 0)",
        rusqlite::params![source::CYCLE, acc, gid, cid],
    )
    .unwrap();
    // 父明细 id = 1（退款累计 300）
    conn.execute(
        "INSERT INTO details(id, book_id, detail_type, from_src, time_ms, amount_cents, account_id, group_id, category_id, refund_amount_cents, deleted)
         VALUES (1, 1, 0, 0, 1700000000000, 1000, ?1, ?2, ?3, 300, 0)",
        rusqlite::params![acc, gid, cid],
    )
    .unwrap();
    // 退款子单 id = 10（旧版用 cycle_id = 1 指向父明细 #1）
    conn.execute(
        "INSERT INTO details(id, book_id, detail_type, from_src, time_ms, amount_cents, account_id, cycle_id, remark, deleted)
         VALUES (10, 1, ?1, ?2, 1700000001000, 300, ?3, 1, '退款', 0)",
        rusqlite::params![detail_type::SYSTEM, source::REFUND, acc],
    )
    .unwrap();
    // 退款差额行 id = 11（旧版同样用 cycle_id = 1 指向父明细 #1）
    conn.execute(
        "INSERT INTO details(id, book_id, detail_type, from_src, time_ms, amount_cents, account_id, cycle_id, remark, deleted)
         VALUES (11, 1, 0, ?1, 1700000001000, 50, ?2, 1, '退款差额', 0)",
        rusqlite::params![source::REFUND, acc],
    )
    .unwrap();
    // 悬空孤儿行 id = 12（指向不存在父单 99999）
    conn.execute(
        "INSERT INTO details(id, book_id, detail_type, from_src, time_ms, amount_cents, account_id, cycle_id, remark, deleted)
         VALUES (12, 1, ?1, ?2, 1700000002000, 100, ?3, 99999, '孤儿引用', 0)",
        rusqlite::params![detail_type::SYSTEM, source::REFUND, acc],
    )
    .unwrap();
    // NULL 父孤儿行 id = 13
    conn.execute(
        "INSERT INTO details(id, book_id, detail_type, from_src, time_ms, amount_cents, account_id, cycle_id, remark, deleted)
         VALUES (13, 1, ?1, ?2, 1700000003000, 200, ?3, NULL, '空父退款', 0)",
        rusqlite::params![detail_type::SYSTEM, source::REFUND, acc],
    )
    .unwrap();
    AccountRepo::new(&conn).recalc_balance(acc).unwrap();
}

#[test]
fn v12_to_v13_splits_refund_parent_preserves_orphans_and_is_idempotent() {
    let dir = temp_dir("split");
    let db = dir.join("ledger.db");
    build_v12_refund_collision_db(&db);

    let conn = Connection::open(&db).unwrap();
    apply_pragmas(&conn, false).unwrap();
    migrate(&conn).unwrap();
    assert_eq!(current_version(&conn).unwrap(), SCHEMA_VERSION);
    assert_eq!(SCHEMA_VERSION, 13);

    // 外键检查零错误（无自引用 FK，悬空孤儿不会阻断打开）。
    let mut fk_stmt = conn.prepare("PRAGMA foreign_key_check").unwrap();
    assert!(!fk_stmt.exists([]).unwrap());

    // 新索引替换旧索引
    let old_idx: i64 = conn
        .query_row(
            "SELECT COUNT(*) FROM sqlite_master WHERE type='index' AND name='idx_details_refund_children'",
            [],
            |r| r.get(0),
        )
        .unwrap();
    let new_idx: i64 = conn
        .query_row(
            "SELECT COUNT(*) FROM sqlite_master WHERE type='index' AND name='idx_details_refund_parent'",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(old_idx, 0);
    assert_eq!(new_idx, 1);

    let repo = DetailRepo::new(&conn);
    // 周期生成行 cycle_id 不变、refund_parent_id 为 None
    let cyc_det = repo.get(2).unwrap();
    assert_eq!(cyc_det.cycle_id, Some(1));
    assert_eq!(cyc_det.refund_parent_id, None);
    // 退款子单与差额行均已迁到 refund_parent_id 且 cycle_id 清空
    let child = repo.get(10).unwrap();
    assert_eq!(child.refund_parent_id, Some(1));
    assert_eq!(child.cycle_id, None);
    let diff = repo.get(11).unwrap();
    assert_eq!(diff.refund_parent_id, Some(1));
    assert_eq!(diff.cycle_id, None);
    // 悬空孤儿与空父孤儿原样保留（零删除）
    let orphan_missing = repo.get(12).unwrap();
    assert_eq!(orphan_missing.refund_parent_id, Some(99999));
    assert_eq!(orphan_missing.cycle_id, None);
    let orphan_null = repo.get(13).unwrap();
    assert_eq!(orphan_null.refund_parent_id, None);
    assert_eq!(orphan_null.cycle_id, None);
    // 仓储查询走 refund_parent_id
    assert_eq!(repo.list_refunds(1).unwrap().len(), 1);
    assert_eq!(repo.refund_sum(1).unwrap(), 300);

    // 幂等重跑
    let out = migrate_v13_in_tx(&conn).unwrap();
    assert!(out.already_migrated);
    assert_eq!(current_version(&conn).unwrap(), 13);
    migrate(&conn).unwrap();
    assert_eq!(repo.list_refunds(1).unwrap().len(), 1);

    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn v10_and_v11_upgrade_through_v12_to_v13() {
    let dir = temp_dir("v10-v11");
    // v10 → v13
    let v10 = dir.join("v10.db");
    {
        let conn = Connection::open(&v10).unwrap();
        migrate_up_to(&conn, 10).unwrap();
        conn.execute_batch(
            "INSERT INTO currencies(id, code, name) VALUES (0,'CNY','人民币');
             INSERT INTO books(id, name) VALUES (1,'b1');
             INSERT INTO accounts(id, book_id, name, type) VALUES (1,1,'现金',0);
             INSERT INTO details(id, book_id, detail_type, from_src, time_ms, amount_cents, account_id, refund_amount_cents)
                 VALUES (1, 1, 0, 0, 1000, 500, 1, 100);
             INSERT INTO details(id, book_id, detail_type, from_src, time_ms, amount_cents, account_id, cycle_id)
                 VALUES (2, 1, 4, 5, 1001, 100, 1, 1);",
        )
        .unwrap();
        migrate(&conn).unwrap();
        assert_eq!(current_version(&conn).unwrap(), 13);
        let child = DetailRepo::new(&conn).get(2).unwrap();
        assert_eq!(child.refund_parent_id, Some(1));
        assert_eq!(child.cycle_id, None);
    }

    // v11（含外币待审计本）→ v13 保留 currency_audit=1
    let v11 = dir.join("v11.db");
    {
        let conn = Connection::open(&v11).unwrap();
        migrate_up_to(&conn, 11).unwrap();
        conn.execute_batch(
            "INSERT INTO currencies(id, code, name, symbol, decimals, decimals_unknown, rate_e8, rate_source)
                 VALUES (0,'CNY','人民币','¥',2,0,100000000,'base'),
                        (1,'USD','美元','$',2,0,700000000,'manual');
             INSERT INTO books(id, name, currency_id, currency_audit) VALUES (1,'外币本',1,1);
             INSERT INTO accounts(id, book_id, name, type, currency_id) VALUES (1,1,'美元卡',0,1);",
        )
        .unwrap();
        migrate(&conn).unwrap();
        assert_eq!(current_version(&conn).unwrap(), 13);
        let audit: i64 = conn
            .query_row("SELECT currency_audit FROM books WHERE id = 1", [], |r| {
                r.get(0)
            })
            .unwrap();
        assert_eq!(audit, 1);
    }

    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn v12_backup_restore_and_rstar_bundle_restore_to_v13() {
    let dir = temp_dir("restore-v12");
    let v12_db = dir.join("v12-backup.db");
    build_v12_refund_collision_db(&v12_db);

    // 1) inspect_legacy_snapshot 对 v12 返回零删除预览 + 退款/孤儿统计 + expected
    let insp = inspect_legacy_snapshot(&v12_db, &dir.join("sandbox")).unwrap();
    assert_eq!(insp.original_schema_version, 12);
    let preview = insp.migration_preview.unwrap();
    assert!(preview.deleted_details.is_empty());
    assert_eq!(preview.refund_rows_count, 3);
    assert_eq!(preview.orphan_count, 2);
    let digest = insp.logical_state_digest.unwrap();

    // 错误摘要被 migrate_v12_to_v13_with_expected 拒绝
    let bad_db = dir.join("v12-bad.db");
    std::fs::copy(&v12_db, &bad_db).unwrap();
    let bad_conn = Connection::open(&bad_db).unwrap();
    let bad_exp = MigrationExpectation::new_v12_to_v13(preview.source_digest.clone(), "bad".into());
    assert!(migrate_v12_to_v13_with_expected(&bad_conn, &bad_exp).is_err());
    assert_eq!(current_version(&bad_conn).unwrap(), 12);

    // 2) .db 候选恢复到 v13
    let live_db = dir.join("ledger.db");
    let mut slot = Some(rstar_storage::open_new(&live_db).unwrap());
    seed::seed_default_data(slot.as_ref().unwrap()).unwrap();
    let expected = MigrationExpectation::new_v12_to_v13(preview.source_digest.clone(), digest);
    let cc = prepare_confirmed_candidate(std::slice::from_ref(&dir), &v12_db, &live_db).unwrap();
    let c_conn = rstar_storage::open_confirmed_migration(&cc.work).unwrap();
    let out = migrate_candidate_with_expected(&c_conn, &expected).unwrap();
    assert!(out.deleted_ids.is_empty());
    assert_eq!(current_version(&c_conn).unwrap(), 13);
    drop(c_conn);
    let safety = create_v13_safety_copy(slot.as_ref().unwrap(), &dir, 1_764_000_000_000).unwrap();
    assert!(safety
        .file_name()
        .unwrap()
        .to_string_lossy()
        .starts_with(V13_SAFETY_PREFIX));
    assert!(
        list_snapshots(&dir).unwrap().is_empty(),
        "v13 安全副本不进普通备份列表"
    );
    restore_prepared_with_safety(&mut slot, &live_db, &cc.work, &safety, open).unwrap();
    let restored = slot.unwrap();
    assert_eq!(current_version(&restored).unwrap(), 13);
    assert_eq!(
        DetailRepo::new(&restored).get(10).unwrap().refund_parent_id,
        Some(1)
    );
    assert_eq!(
        DetailRepo::new(&restored).get(12).unwrap().refund_parent_id,
        Some(99999)
    );

    // 3) .rstar 加密包（v12）预检、确认并真正提交恢复至 v13（B1 回归）
    let pkg = dir.join("v12.rstar");
    write_package(
        &v12_db,
        &[],
        &RuleInput::empty(),
        &pkg,
        Some("pw12345678"),
        1_700_000_000_000,
    )
    .unwrap();
    let rules_dir = dir.join("rules");
    std::fs::create_dir_all(&rules_dir).unwrap();
    let stage_dir = dir.join("stage");
    let photo_dir = dir.join("photos");
    let safety_dir = dir.join("safety");
    std::fs::create_dir_all(&safety_dir).unwrap();
    let b_preview = inspect_bundle(
        &pkg,
        Some("pw12345678"),
        &stage_dir,
        Some(&restored),
        Some(&rules_dir),
        1_700_000_000_100,
    )
    .unwrap();
    assert!(b_preview.migration_required);
    assert_eq!(b_preview.schema_version, 12);
    confirm_restore(
        &b_preview.ticket,
        b_preview.confirm_token.as_deref().unwrap(),
    )
    .unwrap();
    let mut bundle_slot = Some(restored);
    let attempt = commit_restore(
        &mut bundle_slot,
        &live_db,
        &photo_dir,
        Some(&rules_dir),
        &safety_dir,
        &b_preview.ticket,
        1_700_000_000_200,
        open,
    );
    let outcome = attempt.result.unwrap();
    assert!(outcome.safety_copy.is_some());
    let committed = bundle_slot.unwrap();
    assert_eq!(current_version(&committed).unwrap(), 13);
    let repo = DetailRepo::new(&committed);
    assert_eq!(repo.get(2).unwrap().cycle_id, Some(1));
    assert_eq!(repo.get(2).unwrap().refund_parent_id, None);
    assert_eq!(repo.get(10).unwrap().refund_parent_id, Some(1));
    assert_eq!(repo.get(10).unwrap().cycle_id, None);
    assert_eq!(repo.get(11).unwrap().refund_parent_id, Some(1));
    assert_eq!(repo.get(11).unwrap().cycle_id, None);
    assert_eq!(repo.get(12).unwrap().refund_parent_id, Some(99999));
    assert_eq!(repo.get(13).unwrap().refund_parent_id, None);
    // staging 应已清理
    let remaining_stage = std::fs::read_dir(&stage_dir)
        .map(|it| it.count())
        .unwrap_or(0);
    assert_eq!(remaining_stage, 0, "commit_restore 后应清理 staging 目录");

    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn v12_rstar_bundle_commit_restore_no_refund_and_with_refund_cases() {
    let dir = temp_dir("rstar-v12-cases");
    for (case_name, insert_refund) in [("no-refund", false), ("with-refund", true)] {
        let case_dir = dir.join(case_name);
        std::fs::create_dir_all(&case_dir).unwrap();
        let src_db = case_dir.join("src.db");
        {
            let conn = Connection::open(&src_db).unwrap();
            apply_pragmas(&conn, false).unwrap();
            migrate_up_to(&conn, 12).unwrap();
            seed::seed_default_data(&conn).unwrap();
            let acc: i64 = conn
                .query_row(
                    "SELECT id FROM accounts WHERE deleted = 0 ORDER BY id LIMIT 1",
                    [],
                    |r| r.get(0),
                )
                .unwrap();
            let (gid, cid): (i64, i64) = conn
                .query_row(
                    "SELECT g.id, c.id FROM type_groups g JOIN categories c ON c.group_id = g.id
                     WHERE g.detail_type = 0 LIMIT 1",
                    [],
                    |r| Ok((r.get(0)?, r.get(1)?)),
                )
                .unwrap();
            conn.execute(
                "INSERT INTO details(id, book_id, detail_type, from_src, time_ms, amount_cents, account_id, group_id, category_id, refund_amount_cents, deleted)
                 VALUES (1, 1, 0, 0, 1700000000000, 1000, ?1, ?2, ?3, ?4, 0)",
                rusqlite::params![acc, gid, cid, if insert_refund { 250 } else { 0 }],
            )
            .unwrap();
            if insert_refund {
                conn.execute(
                    "INSERT INTO details(id, book_id, detail_type, from_src, time_ms, amount_cents, account_id, cycle_id, remark, deleted)
                     VALUES (10, 1, ?1, ?2, 1700000001000, 250, ?3, 1, '退款子单', 0)",
                    rusqlite::params![detail_type::SYSTEM, source::REFUND, acc],
                )
                .unwrap();
            }
            AccountRepo::new(&conn).recalc_balance(acc).unwrap();
        }
        let pkg = case_dir.join("case.rstar");
        write_package(
            &src_db,
            &[],
            &RuleInput::empty(),
            &pkg,
            Some("pw12345678"),
            1_700_000_000_000,
        )
        .unwrap();
        let live_db = case_dir.join("ledger.db");
        let live = rstar_storage::open_new(&live_db).unwrap();
        seed::seed_default_data(&live).unwrap();
        let rules_dir = case_dir.join("rules");
        let stage_dir = case_dir.join("stage");
        let photo_dir = case_dir.join("photos");
        let safety_dir = case_dir.join("safety");
        std::fs::create_dir_all(&rules_dir).unwrap();
        std::fs::create_dir_all(&safety_dir).unwrap();
        let prev = inspect_bundle(
            &pkg,
            Some("pw12345678"),
            &stage_dir,
            Some(&live),
            Some(&rules_dir),
            1_700_000_000_100,
        )
        .unwrap();
        assert!(prev.migration_required);
        assert_eq!(prev.schema_version, 12);
        confirm_restore(&prev.ticket, prev.confirm_token.as_deref().unwrap()).unwrap();
        let mut slot = Some(live);
        let attempt = commit_restore(
            &mut slot,
            &live_db,
            &photo_dir,
            Some(&rules_dir),
            &safety_dir,
            &prev.ticket,
            1_700_000_000_200,
            open,
        );
        let outcome = attempt.result.unwrap();
        assert!(outcome.safety_copy.is_some());
        let after = slot.unwrap();
        assert_eq!(current_version(&after).unwrap(), 13);
        if insert_refund {
            assert_eq!(
                DetailRepo::new(&after).get(10).unwrap().refund_parent_id,
                Some(1)
            );
            assert_eq!(DetailRepo::new(&after).get(10).unwrap().cycle_id, None);
        }
    }
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn future_version_rejected_and_migrate_up_to_range() {
    let dir = temp_dir("future");
    let db = dir.join("future.db");
    let conn = Connection::open(&db).unwrap();
    migrate(&conn).unwrap();
    conn.pragma_update(None, "user_version", 14).unwrap();
    drop(conn);
    let err = open(&db).unwrap_err().to_string();
    assert!(err.contains("MIGRATION_ERR:future_version:"), "{err}");
    let err2 = inspect_legacy_snapshot(&db, &dir.join("sb"))
        .unwrap_err()
        .to_string();
    assert!(
        err2.contains("MIGRATION_ERR:future_version:") || err2.contains("不支持"),
        "{err2}"
    );

    let mem = Connection::open_in_memory().unwrap();
    migrate_up_to(&mem, 12).unwrap();
    assert_eq!(current_version(&mem).unwrap(), 12);
    assert!(migrate_up_to(&mem, 13).is_err());
    assert!(migrate_up_to(&mem, -1).is_err());

    let _ = std::fs::remove_dir_all(&dir);
}
