//! 存储层端到端集成测试：标准导入 → 软删余额、快照金额对账、照片引用清理、
//! 照片扫描、撤销导入、批量软删后恢复。
//!
//! 迁移自原 `xxjz_import` 夹具至标准 18 列 CSV 导入与仓储夹具（ADR-0088），
//! 完整保留 6 条端到端覆盖。全部为合成数据，金额单位一律「分」（`i64`）。

#![allow(clippy::unwrap_used)]

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};

use rstar_core::detail_type;
use rstar_storage::csvio::{import_book_from_str, undo_import_batch, HEADER};
use rstar_storage::repo::account::replay_balances;
use rstar_storage::repo::{AccountRepo, BookRepo, Detail, DetailRepo};
use rstar_storage::{backup, open, open_memory, open_new, photo_sync, seed};
use rusqlite::Connection;

/// 合成提交时刻：2026-01-01T00:00:00Z。
const NOW_MS: i64 = 1_767_225_600_000;
/// 2026-11-01T00:00:00Z（月度聚合窗口起点）。
const MONTH_START_MS: i64 = 1_793_491_200_000;
/// 2026-12-01T00:00:00Z（月度聚合窗口终点，右开）。
const MONTH_END_MS: i64 = 1_796_083_200_000;

fn make_temp_root(tag: &str) -> PathBuf {
    static SEQ: AtomicUsize = AtomicUsize::new(0);
    let root = std::env::temp_dir().join(format!(
        "rstar-e2e-{}-{}-{}",
        std::process::id(),
        SEQ.fetch_add(1, Ordering::Relaxed),
        tag,
    ));
    let _ = std::fs::remove_dir_all(&root);
    std::fs::create_dir_all(root.join("gen-test").join("photos")).unwrap();
    std::fs::write(root.join("CURRENT"), "gen-test\n").unwrap();
    root
}

fn photos_dir(root: &Path) -> PathBuf {
    root.join("gen-test").join("photos")
}

fn book_photos_dir(root: &Path, book_id: i64) -> PathBuf {
    photos_dir(root).join(format!("book_{book_id}"))
}

fn detail_ids(conn: &Connection, book_id: i64) -> Vec<i64> {
    let mut stmt = conn
        .prepare("SELECT id FROM details WHERE book_id = ?1 ORDER BY id")
        .unwrap();
    let rows = stmt.query_map([book_id], |r| r.get(0)).unwrap();
    rows.map(|r| r.unwrap()).collect()
}

fn collect_files(dir: &Path, out: &mut Vec<PathBuf>) {
    let entries = match std::fs::read_dir(dir) {
        Ok(entries) => entries,
        Err(_) => return,
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if path.is_dir() {
            collect_files(&path, out);
        } else {
            out.push(path);
        }
    }
}

/// ① 标准导入 3 条支出 → 软删 1 条 → 现金账户余额只扣剩余两条。
#[test]
fn import_then_soft_delete_balance_consistent() {
    let conn = open_memory().unwrap();
    seed::seed_default_data(&conn).unwrap();

    let csv = format!(
        "{HEADER}\r\n\
支出,2026-01-01 08:00:01,餐饮,早餐,100.00,现金,,,,,,,,CNY,,,,\r\n\
支出,2026-01-01 08:00:02,餐饮,早餐,200.00,现金,,,,,,,,CNY,,,,\r\n\
支出,2026-01-01 08:00:03,餐饮,早餐,300.00,现金,,,,,,,,CNY,,,,\r\n"
    );
    let report = import_book_from_str(&conn, seed::DEFAULT_BOOK_ID, 0, &csv, NOW_MS).unwrap();
    assert_eq!(report.imported, 3);
    assert_eq!(report.skipped, 0);

    let account = AccountRepo::new(&conn)
        .list_by_book(seed::DEFAULT_BOOK_ID)
        .unwrap()
        .into_iter()
        .find(|a| a.name == "现金")
        .unwrap();
    assert_eq!(account.opening_balance_cents, 0);

    let ids = detail_ids(&conn, seed::DEFAULT_BOOK_ID);
    assert_eq!(ids.len(), 3);
    DetailRepo::new(&conn).soft_delete(ids[0]).unwrap();

    let balance = AccountRepo::new(&conn).recalc_balance(account.id).unwrap();
    replay_balances(&conn, None).unwrap();
    assert_eq!(balance, -50_000);

    let stored: i64 = conn
        .query_row(
            "SELECT balance_cents FROM accounts WHERE id = ?1",
            [account.id],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(stored, -50_000);
}

/// ② 备份快照 → 打开快照 → 金额与笔数与活库一致。
#[test]
fn snapshot_restore_amount_reconcile() {
    let work_dir = make_temp_root("backup");
    let conn = open_new(&work_dir.join("ledger.db")).unwrap();
    seed::seed_default_data(&conn).unwrap();

    let repo = DetailRepo::new(&conn);
    for (index, amount_cents) in [11_111_i64, 22_222].into_iter().enumerate() {
        repo.insert(&Detail {
            book_id: seed::DEFAULT_BOOK_ID,
            detail_type: detail_type::EXPENSE,
            from_src: 0,
            time_ms: NOW_MS + i64::try_from(index).unwrap(),
            amount_cents,
            currency_id: seed::RMB_ID,
            currency_rate_x1000: 1000,
            account_id: Some(seed::DEFAULT_ACCOUNT_ID),
            last_update_ms: NOW_MS,
            ..Default::default()
        })
        .unwrap();
    }

    let info = backup::create_snapshot(&conn, &work_dir.join("backups"), NOW_MS, "test").unwrap();
    assert_eq!(info.amount_sum_cents, 33_333);
    assert_eq!(info.detail_count, 2);

    let snap = open(&info.path).unwrap();
    let snap_total: i64 = snap
        .query_row(
            "SELECT COALESCE(SUM(amount_cents), 0) FROM details WHERE deleted = 0",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(snap_total, 33_333);

    drop(snap);
    drop(conn);
    std::fs::remove_dir_all(&work_dir).unwrap();
}

/// ③ 账本含照片引用 → 彻底删除账本 → 引用与磁盘文件均归零。
#[test]
fn purge_book_photo_refs_zero() {
    let photo_root = make_temp_root("purge");
    let conn = open_memory().unwrap();
    seed::seed_default_data(&conn).unwrap();

    let book_id = BookRepo::new(&conn)
        .insert(&rstar_storage::repo::Book {
            name: "清理账本".into(),
            ..Default::default()
        })
        .unwrap();

    let dir = book_photos_dir(&photo_root, book_id);
    std::fs::create_dir_all(&dir).unwrap();
    let photo = dir.join("a.jpg");
    std::fs::write(&photo, b"fake-photo").unwrap();

    conn.execute(
        "INSERT INTO details(book_id, detail_type, time_ms, amount_cents, img_json)
         VALUES (?1, ?2, ?3, 1500, ?4)",
        rusqlite::params![
            book_id,
            detail_type::EXPENSE,
            NOW_MS,
            format!(r#"{{"s":["book_{book_id}/a.jpg"]}}"#),
        ],
    )
    .unwrap();

    assert_eq!(photo_sync::referenced_keys(&conn).unwrap().len(), 1);

    BookRepo::new(&conn).purge(book_id, &photo_root).unwrap();

    assert!(
        photo_sync::referenced_keys(&conn).unwrap().is_empty(),
        "账本彻底删除后不得再残留照片引用"
    );
    assert!(!photo.exists(), "账本 purge 后照片文件应被清理");

    let _ = std::fs::remove_dir_all(&photo_root);
}

/// ④ 新照片代、无孤立文件：引用全部有对应文件，扫描不报缺图与多余文件。
#[test]
fn photo_scan_first_round_no_deletes() {
    let photo_root = make_temp_root("scan");
    let conn = open_memory().unwrap();
    seed::seed_default_data(&conn).unwrap();

    let dir = photos_dir(&photo_root).join("book_1");
    std::fs::create_dir_all(&dir).unwrap();
    let file = dir.join("real.jpg");
    std::fs::write(&file, b"real-bytes").unwrap();

    conn.execute(
        "INSERT INTO details(book_id, detail_type, time_ms, amount_cents, img_json)
         VALUES (?1, ?2, ?3, ?4, ?5)",
        rusqlite::params![
            seed::DEFAULT_BOOK_ID,
            detail_type::EXPENSE,
            NOW_MS,
            100,
            r#"{"s":["book_1/real.jpg"]}"#,
        ],
    )
    .unwrap();

    let scan = photo_sync::scan_photo_refs(&conn, &photo_root).unwrap();
    assert_eq!(scan.generation, "gen-test");
    assert_eq!(scan.photos.len(), 1);
    assert_eq!(scan.photos[0].key, "book_1/real.jpg");
    assert_eq!(scan.photos[0].ref_count, 1);
    assert!(!scan.photos[0].missing);

    let mut files = Vec::new();
    collect_files(&photos_dir(&photo_root), &mut files);
    assert_eq!(files, vec![file]);

    let _ = std::fs::remove_dir_all(&photo_root);
}

/// ⑤ 标准导入批次撤销后，明细软删且余额回零；历史 `xxjz-*` 批次保持只读不可撤销。
#[test]
fn undo_standard_import_and_keep_legacy_xxjz_readonly() {
    let conn = open_memory().unwrap();
    seed::seed_default_data(&conn).unwrap();

    let csv = format!(
        "{HEADER}\r\n\
支出,2026-01-01 09:00:01,餐饮,早餐,10.00,现金,,,,,,,,CNY,,,,\r\n\
支出,2026-01-01 09:00:02,餐饮,早餐,20.00,现金,,,,,,,,CNY,,,,\r\n\
支出,2026-01-01 09:00:03,餐饮,早餐,30.00,现金,,,,,,,,CNY,,,,\r\n"
    );
    let report = import_book_from_str(&conn, seed::DEFAULT_BOOK_ID, 0, &csv, NOW_MS).unwrap();
    assert_eq!(report.imported, 3);
    assert_eq!(
        AccountRepo::new(&conn)
            .recalc_balance(seed::DEFAULT_ACCOUNT_ID)
            .unwrap(),
        -6_000
    );

    let undone = undo_import_batch(&conn, seed::DEFAULT_BOOK_ID, report.batch_id).unwrap();
    assert_eq!(undone, 3);
    assert_eq!(
        AccountRepo::new(&conn)
            .recalc_balance(seed::DEFAULT_ACCOUNT_ID)
            .unwrap(),
        0
    );

    // 历史 xxjz-* 批次只读保留，不可撤销。
    conn.execute(
        "INSERT INTO import_batches(book_id, source, file_name, created_ms, total, imported, skipped, status, deleted)
         VALUES (?1, 'xxjz-xls', 'legacy.xls', ?2, 1, 1, 0, 1, 0)",
        rusqlite::params![seed::DEFAULT_BOOK_ID, NOW_MS],
    )
    .unwrap();
    let legacy_batch = conn.last_insert_rowid();
    conn.execute(
        "INSERT INTO details(book_id, detail_type, from_src, time_ms, amount_cents, account_id, import_batch_id, deleted)
         VALUES (?1, 0, 6, ?2, 500, ?3, ?4, 0)",
        rusqlite::params![
            seed::DEFAULT_BOOK_ID,
            NOW_MS,
            seed::DEFAULT_ACCOUNT_ID,
            legacy_batch
        ],
    )
    .unwrap();
    let err = undo_import_batch(&conn, seed::DEFAULT_BOOK_ID, legacy_batch)
        .unwrap_err()
        .to_string();
    assert!(err.contains("只读"), "{err}");
    let still_live: i64 = conn
        .query_row(
            "SELECT COUNT(*) FROM details WHERE import_batch_id = ?1 AND deleted = 0",
            [legacy_batch],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(still_live, 1);
}

/// ⑥ 批量软删 → 回收站恢复 → 月度支出合计回到删除前。
#[test]
fn batch_soft_delete_restore_summary_unchanged() {
    let conn = open_memory().unwrap();
    seed::seed_default_data(&conn).unwrap();
    let repo = DetailRepo::new(&conn);

    let mut ids = Vec::new();
    for index in 0..4 {
        let id = repo
            .insert(&Detail {
                book_id: seed::DEFAULT_BOOK_ID,
                detail_type: detail_type::EXPENSE,
                from_src: 0,
                time_ms: MONTH_START_MS + i64::from(index) * 3_600_000,
                amount_cents: 5_000,
                currency_id: seed::RMB_ID,
                currency_rate_x1000: 1000,
                account_id: Some(seed::DEFAULT_ACCOUNT_ID),
                last_update_ms: MONTH_START_MS,
                ..Default::default()
            })
            .unwrap();
        ids.push(id);
    }

    let before = repo
        .month_summary(seed::DEFAULT_BOOK_ID, MONTH_START_MS, MONTH_END_MS)
        .unwrap();
    assert_eq!(before.expense_cents, 20_000);

    repo.soft_delete_many(&ids).unwrap();
    let during = repo
        .month_summary(seed::DEFAULT_BOOK_ID, MONTH_START_MS, MONTH_END_MS)
        .unwrap();
    assert_eq!(during.expense_cents, 0);

    for id in &ids {
        repo.restore(*id).unwrap();
    }
    let after = repo
        .month_summary(seed::DEFAULT_BOOK_ID, MONTH_START_MS, MONTH_END_MS)
        .unwrap();
    assert_eq!(after.expense_cents, before.expense_cents);
    assert_eq!(after.expense_cents, 20_000);
}
