//! 存储层端到端集成测试：导入 → 软删余额、快照金额对账、照片引用清理、
//! 照片扫描、撤销导入、批量软删后恢复。
//!
//! 纯账务用内存库；涉及照片与快照的用真实临时目录文件库。全部为合成数据，
//! 金额单位一律「分」（`i64`）。

#![allow(clippy::unwrap_used)]

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};

use rstar_core::detail_type;
use rstar_storage::repo::account::replay_balances;
use rstar_storage::repo::{AccountRepo, BookRepo, Detail, DetailRepo};
use rstar_storage::xxjz_import::{
    commit_plan, undo_xxjz_sheet_import, CommitOptions, EntryRow, ImportPlan, ImportSummary,
    MappedRow, MemberShare, ReimburseState, SOURCE_XLS,
};
use rstar_storage::{backup, open, open_memory, open_new, photo_sync, seed};
use rusqlite::Connection;

/// 合成提交时刻：2026-01-01T00:00:00Z。
const NOW_MS: i64 = 1_767_225_600_000;
/// 2026-11-01T00:00:00Z（月度聚合窗口起点）。
const MONTH_START_MS: i64 = 1_793_491_200_000;
/// 2026-12-01T00:00:00Z（月度聚合窗口终点，右开）。
const MONTH_END_MS: i64 = 1_796_083_200_000;

/// 建一个带 `CURRENT` 与当前照片代的临时根目录。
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

fn make_commit_options(photo_root: &Path) -> CommitOptions {
    CommitOptions {
        photo_root: photo_root.to_path_buf(),
        source_file_name: "合成.xls".to_string(),
        source_fingerprint: "fp-e2e-test".to_string(),
        source: SOURCE_XLS.to_string(),
        now_ms: NOW_MS,
        expected_photo_generation: None,
    }
}

fn make_entry(book: &str, account: &str, amount_cents: i64, row: usize) -> EntryRow {
    EntryRow {
        detail_type: detail_type::EXPENSE,
        source_row: row,
        book: book.to_string(),
        time_ms: NOW_MS + row as i64,
        amount_cents,
        group: "餐饮".to_string(),
        category: "午餐".to_string(),
        account: account.to_string(),
        currency: "人民币".to_string(),
        preferential_cents: 0,
        refund_cents: 0,
        refund_account: None,
        not_include: false,
        budget_exclude: false,
        shop: None,
        remark: None,
        tags: vec![],
        members: vec![MemberShare {
            name: "自己".to_string(),
            amount_cents,
        }],
        role_parse_failed: false,
        reimbursement: ReimburseState::None,
        images: vec![],
        link_name: None,
    }
}

fn make_plan(book: &str, rows: Vec<MappedRow>) -> ImportPlan {
    ImportPlan {
        book_name: book.to_string(),
        rows,
        summary: ImportSummary::default(),
        ..Default::default()
    }
}

/// 当前照片代下的 `photos/` 目录（与照片根 `CURRENT` 里的代名一致）。
fn photos_dir(root: &Path) -> PathBuf {
    root.join("gen-test").join("photos")
}

fn book_photos_dir(root: &Path, book_id: i64) -> PathBuf {
    photos_dir(root).join(format!("book_{book_id}"))
}

/// 某账本下全部明细 id（含软删；按 id 升序）。
fn detail_ids(conn: &Connection, book_id: i64) -> Vec<i64> {
    let mut stmt = conn
        .prepare("SELECT id FROM details WHERE book_id = ?1 ORDER BY id")
        .unwrap();
    let rows = stmt.query_map([book_id], |r| r.get(0)).unwrap();
    rows.map(|r| r.unwrap()).collect()
}

/// 递归收集目录下全部文件路径（用于确认没有多出来的孤儿照片）。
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

/// ① 导入 3 条支出 → 软删 1 条 → 现金账户余额只扣剩余两条。
#[test]
fn import_then_soft_delete_balance_consistent() {
    let photo_root = make_temp_root("import-del");
    let conn = open_memory().unwrap();
    seed::seed_default_data(&conn).unwrap();
    let opts = make_commit_options(&photo_root);

    let plan = make_plan(
        "测试账本",
        vec![
            MappedRow::Expense(make_entry("测试账本", "现金", 10_000, 1)),
            MappedRow::Expense(make_entry("测试账本", "现金", 20_000, 2)),
            MappedRow::Expense(make_entry("测试账本", "现金", 30_000, 3)),
        ],
    );
    let report = commit_plan(&conn, &plan, None, &opts).unwrap();
    assert_eq!(report.imported, 3);
    assert_eq!(report.amount_sum_cents, 60_000);

    let account = AccountRepo::new(&conn)
        .list_by_book(report.book_id)
        .unwrap()
        .into_iter()
        .find(|a| a.name == "现金")
        .unwrap();
    assert_eq!(account.opening_balance_cents, 0);

    let ids = detail_ids(&conn, report.book_id);
    assert_eq!(ids.len(), 3);
    DetailRepo::new(&conn).soft_delete(ids[0]).unwrap();

    // replay_balances 是硬对账（只读校验），不写回缓存余额；先按软删后的
    // 明细重算，余额才反映「被软删的 10_000 不计入」。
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

    let _ = std::fs::remove_dir_all(&photo_root);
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

/// ③ 导入账本含照片引用 → 彻底删除账本 → 引用与磁盘文件均归零。
#[test]
fn purge_book_photo_refs_zero() {
    let photo_root = make_temp_root("purge");
    let conn = open_memory().unwrap();
    seed::seed_default_data(&conn).unwrap();
    let opts = make_commit_options(&photo_root);

    let plan = make_plan(
        "清理账本",
        vec![MappedRow::Expense(make_entry("清理账本", "现金", 1_500, 1))],
    );
    let report = commit_plan(&conn, &plan, None, &opts).unwrap();
    let book_id = report.book_id;

    let dir = book_photos_dir(&photo_root, book_id);
    std::fs::create_dir_all(&dir).unwrap();
    let photo = dir.join("a.jpg");
    std::fs::write(&photo, b"fake-photo").unwrap();

    conn.execute(
        "UPDATE details SET img_json = ?1
         WHERE id = (SELECT id FROM details WHERE book_id = ?2 ORDER BY id LIMIT 1)",
        rusqlite::params![format!(r#"{{"s":["book_{book_id}/a.jpg"]}}"#), book_id],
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
    assert!(
        !scan.photos[0].missing,
        "引用的文件存在，不应报缺图（首轮 missing 为空）"
    );

    // 反向检查（磁盘有但 DB 无引用）：磁盘上只应有这一个被引用文件。
    let mut files = Vec::new();
    collect_files(&photos_dir(&photo_root), &mut files);
    assert_eq!(files, vec![file]);

    let _ = std::fs::remove_dir_all(&photo_root);
}

/// ⑤ 导入 → 撤销 → 账本消失、明细分连同本批照片文件一起删除。
///
/// 撤销只清理文件名带 `xxjz_<batch>_` 前缀的本批照片，因此这里按该前缀命名
/// 假文件（普通文件名的照片属于用户其它来源，撤销不应误删）。
#[test]
fn undo_import_book_and_photos_clean() {
    let photo_root = make_temp_root("undo");
    let conn = open_memory().unwrap();
    seed::seed_default_data(&conn).unwrap();
    let opts = make_commit_options(&photo_root);

    let plan = make_plan(
        "撤销账本",
        vec![
            MappedRow::Expense(make_entry("撤销账本", "现金", 1_000, 1)),
            MappedRow::Expense(make_entry("撤销账本", "现金", 2_000, 2)),
            MappedRow::Expense(make_entry("撤销账本", "现金", 3_000, 3)),
        ],
    );
    let report = commit_plan(&conn, &plan, None, &opts).unwrap();
    let book_id = report.book_id;
    let batch_id = report.batch_id;

    let dir = book_photos_dir(&photo_root, book_id);
    std::fs::create_dir_all(&dir).unwrap();
    let file_name = format!("xxjz_{batch_id}_imported.jpg");
    let photo = dir.join(&file_name);
    std::fs::write(&photo, b"fake-photo").unwrap();

    conn.execute(
        "UPDATE details SET img_json = ?1
         WHERE id = (SELECT id FROM details WHERE book_id = ?2 ORDER BY id LIMIT 1)",
        rusqlite::params![
            format!(r#"{{"s":["book_{book_id}/{file_name}"]}}"#),
            book_id
        ],
    )
    .unwrap();

    let undo = undo_xxjz_sheet_import(&conn, book_id, batch_id, &photo_root).unwrap();
    assert!(undo.deleted_details >= 3, "3 条明细均应随账本删除");
    assert_eq!(undo.deleted_photos, 1, "本批假照片文件应被删除");

    assert!(
        !BookRepo::new(&conn)
            .list_all()
            .unwrap()
            .iter()
            .any(|b| b.id == book_id),
        "撤销后账本必须消失"
    );
    assert!(!photo.exists(), "撤销后照片文件必须不存在");

    let _ = std::fs::remove_dir_all(&photo_root);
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
    assert_eq!(during.expense_cents, 0, "全部软删后月度支出应为 0");

    for id in &ids {
        repo.restore(*id).unwrap();
    }
    let after = repo
        .month_summary(seed::DEFAULT_BOOK_ID, MONTH_START_MS, MONTH_END_MS)
        .unwrap();
    assert_eq!(after.expense_cents, before.expense_cents);
    assert_eq!(after.expense_cents, 20_000);
}
