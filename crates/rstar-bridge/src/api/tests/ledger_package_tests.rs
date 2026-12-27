//! 统一账单包 Bridge API 回归（ADR-0107 / 事项 111 B2）。
//!
//! 全部使用合成数据与临时目录；覆盖 8 个 API、DTO 映射、错误码归一、
//! Q3-B/Q4-A、TOCTOU、取消与 panic 清理。

#![allow(clippy::unwrap_used, clippy::expect_used)]

use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::MutexGuard;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use rstar_core::detail_type;
use rstar_storage::account_init::{FILE_MARKER, HEADER_LINE as ACCOUNT_HEADER_LINE};
use rstar_storage::csvio::HEADER;
use rstar_storage::ledger_package::{LedgerPackageImportOptions, LedgerPackageImportPlan};
use rstar_storage::ledger_package_export::{
    build_ledger_package_export_snapshot, LedgerPackageExportOptions,
};
use rstar_storage::photo_package::PhotoImportMode;
use rstar_storage::repo::{Detail, DetailRepo};
use rstar_storage::seed;
use rusqlite::Connection;
use sha2::{Digest, Sha256};

use super::*;

use crate::api_impl::ledger_package::{
    force_ledger_package_export_progress_panic_for_test,
    force_ledger_package_import_post_stage_panic_for_test,
    force_ledger_package_import_post_stage_rewrite_for_test,
    prepare_ledger_package_export_session_for_test, prepare_ledger_package_import_session_for_test,
    reset_ledger_package_sessions_for_test, run_ledger_package_export_worker_for_test,
    run_ledger_package_import_worker_for_test,
};

const BOOK_ID: i64 = seed::DEFAULT_BOOK_ID;
const TZ_CN: i64 = 8 * 3_600_000;
const NOW_MS: i64 = 1_786_761_000_000;
const BASE_TIME: i64 = 1_786_761_000_000;
const EXPORTED_AT: i64 = 1_766_300_000_000;

static TEST_SEQ: AtomicUsize = AtomicUsize::new(0);

struct LedgerTestGuard {
    dir: PathBuf,
    photo_root: PathBuf,
    _lock: MutexGuard<'static, ()>,
}

impl LedgerTestGuard {
    fn new(tag: &str) -> Self {
        let lock = crate::api::BRIDGE_TEST_GLOBALS_LOCK
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        reset_ledger_package_sessions_for_test();
        let now = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!(
            "rstar-ledger-bridge-{tag}-{}-{}-{now}",
            std::process::id(),
            TEST_SEQ.fetch_add(1, Ordering::Relaxed)
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        let photo_root = dir.join("rstar-photos");
        fs::create_dir_all(photo_root.join("gen-test").join("photos").join("book_1")).unwrap();
        fs::write(photo_root.join("CURRENT"), "gen-test").unwrap();
        let db_path = dir.join("ledger.db");
        let conn = rstar_storage::open_new(&db_path).unwrap();
        seed::seed_default_data(&conn).unwrap();
        seed::ensure_preset_currencies(&conn).unwrap();
        *crate::api::CONN
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner()) = Some(conn);
        *crate::api::DB_PATH
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner()) = Some(db_path);
        *crate::api::PENDING_MIGRATION
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner()) = None;
        Self {
            dir,
            photo_root,
            _lock: lock,
        }
    }

    fn photo_root_string(&self) -> String {
        self.photo_root.to_string_lossy().into_owned()
    }

    fn package(&self, name: &str, bytes: &[u8]) -> PathBuf {
        let path = self.dir.join(name);
        fs::write(&path, bytes).unwrap();
        path
    }

    fn out_path(&self, name: &str) -> PathBuf {
        self.dir.join(name)
    }

    fn staging_dir(&self, session_id: i64) -> PathBuf {
        self.photo_root
            .join(".import-staging")
            .join(session_id.to_string())
    }

    fn book_dir(&self) -> PathBuf {
        self.photo_root
            .join("gen-test")
            .join("photos")
            .join(format!("book_{BOOK_ID}"))
    }
}

impl Drop for LedgerTestGuard {
    fn drop(&mut self) {
        reset_ledger_package_sessions_for_test();
        *crate::api::CONN
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner()) = None;
        *crate::api::DB_PATH
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner()) = None;
        *crate::api::PENDING_MIGRATION
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner()) = None;
        let _ = fs::remove_dir_all(&self.dir);
    }
}

fn with_db<T>(f: impl FnOnce(&Connection) -> Result<T, rstar_storage::StorageError>) -> T {
    crate::api::with_conn(f).unwrap()
}

fn db_count(table: &str) -> i64 {
    with_db(|conn| {
        Ok(
            conn.query_row(&format!("SELECT COUNT(*) FROM {table}"), [], |row| {
                row.get::<_, i64>(0)
            })?,
        )
    })
}

fn sha256_hex(bytes: &[u8]) -> String {
    format!("{:x}", Sha256::digest(bytes))
}

fn png(tag: &[u8]) -> Vec<u8> {
    let mut out = vec![0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];
    out.extend_from_slice(tag);
    out
}

fn v1_row(
    type_: &str,
    date: &str,
    group: &str,
    category: &str,
    amount: &str,
    account: &str,
    remark: &str,
) -> Vec<String> {
    [
        type_, date, group, category, amount, account, "", "", "", "", "", "", remark, "CNY", "",
        "", "", "",
    ]
    .into_iter()
    .map(str::to_string)
    .collect()
}

fn v1_csv(rows: &[Vec<String>]) -> Vec<u8> {
    let mut out = format!("\u{FEFF}{HEADER}\r\n");
    for row in rows {
        assert_eq!(row.len(), 18);
        out.push_str(&row.join(","));
        out.push_str("\r\n");
    }
    out.into_bytes()
}

fn account_csv(rows: &[[&str; 9]], bom: bool) -> Vec<u8> {
    let mut out = String::new();
    if bom {
        out.push('\u{FEFF}');
    }
    out.push_str(FILE_MARKER);
    out.push_str("\r\n");
    out.push_str(ACCOUNT_HEADER_LINE);
    out.push_str("\r\n");
    for row in rows {
        out.push_str(&row.join(","));
        out.push_str("\r\n");
    }
    out.into_bytes()
}

fn photos_csv(rows: &[(i64, i64, String, String)], bom: bool) -> Vec<u8> {
    let mut out = String::new();
    if bom {
        out.push('\u{FEFF}');
    }
    out.push_str("数据行号,图片顺序,图片路径,SHA256\r\n");
    for (data_row, order, path, sha) in rows {
        out.push_str(&format!("{data_row},{order},{path},{sha}\r\n"));
    }
    out.into_bytes()
}

fn import_manifest(
    contents: &str,
    account_rows: i64,
    ledger_rows: i64,
    photos_included: i64,
    photo_bytes: i64,
    conversion: Option<&str>,
) -> Vec<u8> {
    let conversion = conversion
        .map(|value| format!(",\"conversion\":{value}"))
        .unwrap_or_default();
    format!(
        "{{\"format\":\"rstar-ledger-package-v1\",\"kind\":\"import\",\"created_at_ms\":1766800000000,\"contents\":{{{contents}}},\"stats\":{{\"account_rows\":{account_rows},\"ledger_rows\":{ledger_rows},\"photos_included\":{photos_included},\"photo_bytes\":{photo_bytes}}}{conversion}}}"
    )
    .into_bytes()
}

fn manifest_with_format(format: &str) -> Vec<u8> {
    format!(
        "{{\"format\":\"{format}\",\"kind\":\"import\",\"created_at_ms\":1766800000000,\"contents\":{{}},\"stats\":{{\"account_rows\":0,\"ledger_rows\":0,\"photos_included\":0,\"photo_bytes\":0}}}}"
    )
    .into_bytes()
}

fn crc32(data: &[u8]) -> u32 {
    let mut crc = 0xFFFF_FFFFu32;
    for &byte in data {
        crc ^= u32::from(byte);
        for _ in 0..8 {
            crc = if crc & 1 != 0 {
                (crc >> 1) ^ 0xEDB8_8320
            } else {
                crc >> 1
            };
        }
    }
    !crc
}

fn build_stored_zip(entries: &[(String, Vec<u8>)]) -> Vec<u8> {
    let mut data = Vec::new();
    let mut central = Vec::new();
    for (name, bytes) in entries {
        let name_bytes = name.as_bytes();
        let crc = crc32(bytes);
        let size = u32::try_from(bytes.len()).unwrap();
        let name_len = u16::try_from(name_bytes.len()).unwrap();
        let offset = u32::try_from(data.len()).unwrap();
        data.extend_from_slice(&0x0403_4b50u32.to_le_bytes());
        data.extend_from_slice(&20u16.to_le_bytes());
        data.extend_from_slice(&0x0800u16.to_le_bytes());
        data.extend_from_slice(&0u16.to_le_bytes());
        data.extend_from_slice(&0u16.to_le_bytes());
        data.extend_from_slice(&0x0021u16.to_le_bytes());
        data.extend_from_slice(&crc.to_le_bytes());
        data.extend_from_slice(&size.to_le_bytes());
        data.extend_from_slice(&size.to_le_bytes());
        data.extend_from_slice(&name_len.to_le_bytes());
        data.extend_from_slice(&0u16.to_le_bytes());
        data.extend_from_slice(name_bytes);
        data.extend_from_slice(bytes);

        central.extend_from_slice(&0x0201_4b50u32.to_le_bytes());
        central.extend_from_slice(&20u16.to_le_bytes());
        central.extend_from_slice(&20u16.to_le_bytes());
        central.extend_from_slice(&0x0800u16.to_le_bytes());
        central.extend_from_slice(&0u16.to_le_bytes());
        central.extend_from_slice(&0u16.to_le_bytes());
        central.extend_from_slice(&0x0021u16.to_le_bytes());
        central.extend_from_slice(&crc.to_le_bytes());
        central.extend_from_slice(&size.to_le_bytes());
        central.extend_from_slice(&size.to_le_bytes());
        central.extend_from_slice(&name_len.to_le_bytes());
        central.extend_from_slice(&0u16.to_le_bytes());
        central.extend_from_slice(&0u16.to_le_bytes());
        central.extend_from_slice(&0u16.to_le_bytes());
        central.extend_from_slice(&0u16.to_le_bytes());
        central.extend_from_slice(&0u32.to_le_bytes());
        central.extend_from_slice(&offset.to_le_bytes());
        central.extend_from_slice(name_bytes);
    }
    let cd_offset = u32::try_from(data.len()).unwrap();
    let cd_size = u32::try_from(central.len()).unwrap();
    let entry_count = u16::try_from(entries.len()).unwrap();
    data.extend_from_slice(&central);
    data.extend_from_slice(&0x0605_4b50u32.to_le_bytes());
    data.extend_from_slice(&0u16.to_le_bytes());
    data.extend_from_slice(&0u16.to_le_bytes());
    data.extend_from_slice(&entry_count.to_le_bytes());
    data.extend_from_slice(&entry_count.to_le_bytes());
    data.extend_from_slice(&cd_size.to_le_bytes());
    data.extend_from_slice(&cd_offset.to_le_bytes());
    data.extend_from_slice(&0u16.to_le_bytes());
    data
}

fn write_zip(dir: &Path, name: &str, entries: &[(&str, Vec<u8>)]) -> PathBuf {
    let owned: Vec<(String, Vec<u8>)> = entries
        .iter()
        .map(|(n, bytes)| ((*n).to_string(), bytes.clone()))
        .collect();
    let path = dir.join(name);
    fs::write(&path, build_stored_zip(&owned)).unwrap();
    path
}

fn plan_dto_for(pkg: &Path, mode: PhotoImportModeDto) -> LedgerPackageImportPlanDto {
    let sha = sha256_hex(&fs::read(pkg).unwrap());
    LedgerPackageImportPlanDto {
        expected_source_sha256: sha,
        mode,
        allow_duplicate: false,
        update_existing_account_names: Vec::new(),
        account_kind_overrides: Vec::new(),
        item_resolutions: Vec::new(),
        blank_field_resolutions: Vec::new(),
        skipped_lines: Vec::new(),
    }
}

fn wait_import_terminal(session_id: i64) -> LedgerPackageImportProgressDto {
    let deadline = Instant::now() + Duration::from_secs(20);
    loop {
        let progress = ledger_package_import_poll(session_id).unwrap();
        match progress.state {
            PhotoImportStateDto::Running
            | PhotoImportStateDto::Finalizing
            | PhotoImportStateDto::Canceling => {
                assert!(
                    Instant::now() < deadline,
                    "import session {session_id} timed out in {:?}",
                    progress.state
                );
                std::thread::sleep(Duration::from_millis(5));
            }
            PhotoImportStateDto::Done
            | PhotoImportStateDto::Failed
            | PhotoImportStateDto::Canceled => return progress,
        }
    }
}

fn wait_export_terminal(session_id: i64) -> LedgerPackageExportProgressDto {
    let deadline = Instant::now() + Duration::from_secs(20);
    loop {
        let progress = ledger_package_export_poll(session_id).unwrap();
        match progress.state {
            PhotoExportStateDto::Running
            | PhotoExportStateDto::Finalizing
            | PhotoExportStateDto::Canceling => {
                assert!(
                    Instant::now() < deadline,
                    "export session {session_id} timed out in {:?}",
                    progress.state
                );
                std::thread::sleep(Duration::from_millis(5));
            }
            PhotoExportStateDto::Done
            | PhotoExportStateDto::Failed
            | PhotoExportStateDto::Canceled => return progress,
        }
    }
}

fn assert_ledger_err<T: std::fmt::Debug>(result: Result<T, BridgeError>, prefix: &str) {
    let err = result.unwrap_err();
    assert!(
        err.message.starts_with(prefix),
        "expected prefix `{prefix}`, got `{}`",
        err.message
    );
}

fn full_package_bytes(ledger: &[u8], photo: &[u8]) -> Vec<u8> {
    let sha = sha256_hex(photo);
    let rel = format!("photos/r1/1_{sha}.png");
    let contents = "\"accounts_file\":\"accounts.csv\",\"accounts_format\":\"rstar-account-init-v1\",\"ledger_file\":\"ledger.csv\",\"ledger_format\":\"standard-ledger-v1\",\"photos_manifest\":\"photos.csv\"";
    let accounts = account_csv(
        &[["合成新账户", "储蓄卡", "", "CNY", "88.50", "", "", "", "是"]],
        true,
    );
    let entries = vec![
        (
            "manifest.json",
            import_manifest(contents, 1, 1, 1, photo.len() as i64, None),
        ),
        ("accounts.csv", accounts),
        ("ledger.csv", ledger.to_vec()),
        ("photos.csv", photos_csv(&[(1, 1, rel.clone(), sha)], true)),
        (rel.as_str(), photo.to_vec()),
    ];
    build_stored_zip(
        &entries
            .into_iter()
            .map(|(n, b)| (n.to_string(), b))
            .collect::<Vec<_>>(),
    )
}

fn write_full_package(guard: &LedgerTestGuard, name: &str) -> PathBuf {
    let ledger = v1_csv(&[v1_row(
        "支出",
        "2026-11-01 08:00:00",
        "餐饮",
        "早餐",
        "10.00",
        "合成新账户",
        "合成备注",
    )]);
    let photo = png(b"bridge-photo");
    guard.package(name, &full_package_bytes(&ledger, &photo))
}

fn storage_plan_for(pkg: &Path) -> LedgerPackageImportPlan {
    LedgerPackageImportPlan {
        expected_source_sha256: sha256_hex(&fs::read(pkg).unwrap()),
        mode: PhotoImportMode::New,
        allow_duplicate: false,
        update_existing_account_names: Vec::new(),
        account_kind_overrides: Vec::new(),
        item_resolutions: Vec::new(),
        blank_field_resolutions: Vec::new(),
        skipped_lines: Vec::new(),
    }
}

fn storage_options(photo_root: &Path, session_id: i64) -> LedgerPackageImportOptions {
    LedgerPackageImportOptions {
        source_file_name: format!("session-{session_id}.zip"),
        photo_root: photo_root.to_path_buf(),
        session_id,
        now_ms: NOW_MS,
        utc_offset_ms: TZ_CN,
        available_bytes: i64::MAX,
    }
}

fn seed_export_detail(guard: &LedgerTestGuard) {
    let photo = png(b"export-photo");
    fs::write(
        guard
            .photo_root
            .join("gen-test")
            .join("photos")
            .join("book_1")
            .join("a.png"),
        &photo,
    )
    .unwrap();
    with_db(|conn| {
        let (group_id, category_id): (i64, i64) = conn.query_row(
            "SELECT g.id, c.id FROM type_groups g JOIN categories c ON c.group_id = g.id
             WHERE g.book_id = ?1 AND g.detail_type = ?2 ORDER BY g.id, c.id LIMIT 1",
            rusqlite::params![BOOK_ID, detail_type::EXPENSE],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )?;
        DetailRepo::new(conn).insert(&Detail {
            book_id: BOOK_ID,
            detail_type: detail_type::EXPENSE,
            time_ms: BASE_TIME,
            amount_cents: 1_200,
            group_id: Some(group_id),
            category_id: Some(category_id),
            account_id: Some(seed::DEFAULT_ACCOUNT_ID),
            remark: Some("合成导出".into()),
            img_json: Some(r#"{"s":["book_1/a.png"]}"#.into()),
            ..Default::default()
        })?;
        Ok(())
    });
}

fn new_book(name: &str) -> i64 {
    with_db(|conn| {
        conn.execute(
            "INSERT INTO books(name, currency_id) VALUES (?1, 0)",
            [name],
        )?;
        Ok(conn.last_insert_rowid())
    })
}

fn dir_has_zip_or_part(dir: &Path) -> bool {
    fs::read_dir(dir)
        .unwrap()
        .filter_map(Result::ok)
        .any(|entry| {
            let name = entry.file_name().to_string_lossy().into_owned();
            name.ends_with(".zip") || name.ends_with(".part")
        })
}

#[test]
fn preflight_maps_q3b_dto_and_passes_through_stable_errors() {
    let guard = LedgerTestGuard::new("preflight");
    let accounts = account_csv(
        &[["合成缺类型账户", "", "", "CNY", "12.00", "", "", "", "是"]],
        true,
    );
    let ledger = v1_csv(&[
        v1_row(
            "支出",
            "2026-11-01",
            "餐饮",
            "早餐",
            "10.00",
            "现金",
            "仅日期",
        ),
        v1_row(
            "支出",
            "2026-11-02 08:00:00",
            "",
            "",
            "20.00",
            "现金",
            "缺大类",
        ),
        v1_row(
            "支出",
            "2026-11-03 08:00:00",
            "餐饮",
            "早餐",
            "30.00",
            "",
            "缺账户",
        ),
    ]);
    let contents = "\"accounts_file\":\"accounts.csv\",\"accounts_format\":\"rstar-account-init-v1\",\"ledger_file\":\"ledger.csv\",\"ledger_format\":\"standard-ledger-v1\"";
    let conversion = "{\"tool_version\":\"2.0.0\",\"source_kind\":\"generic_csv\",\"source_file_sha256\":\"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef\",\"missing_fields_declared\":[\"category\",\"account_opening\"],\"inferred_count\":0,\"excluded_rows_count\":2}";
    let pkg = write_zip(
        &guard.dir,
        "q3b.zip",
        &[
            (
                "manifest.json",
                import_manifest(contents, 1, 3, 0, 0, Some(conversion)),
            ),
            ("accounts.csv", accounts),
            ("ledger.csv", ledger),
        ],
    );
    let pre = ledger_package_preflight(pkg.to_string_lossy().into_owned(), NOW_MS, TZ_CN).unwrap();
    assert_eq!(pre.book_id, BOOK_ID);
    assert_eq!(pre.package_format, "rstar-ledger-package-v1");
    assert_eq!(pre.source_sha256, sha256_hex(&fs::read(&pkg).unwrap()));
    assert!(pre.has_accounts && pre.has_ledger && !pre.has_photos);
    assert_eq!(pre.accounts.as_ref().unwrap().total, 1);
    assert_eq!(pre.accounts.as_ref().unwrap().create_count, 1);
    assert_eq!(pre.missing_account_kinds.len(), 1);
    assert_eq!(pre.missing_account_kinds[0].line, 3);
    assert_eq!(pre.missing_account_kinds[0].name, "合成缺类型账户");
    assert_eq!(pre.missing_account_kinds[0].opening_balance_cents, 1_200);
    assert!(pre.missing_account_kinds[0].include_in_net);
    assert_eq!(pre.date_only_rows, 1);
    assert_eq!(pre.blank_field_items.len(), 2);
    let group_item = pre
        .blank_field_items
        .iter()
        .find(|item| item.kind == "group")
        .unwrap();
    assert_eq!(group_item.detail_type, 0);
    assert_eq!(group_item.affected_rows, 1);
    assert_eq!(group_item.sample_lines, vec![3]);
    let account_item = pre
        .blank_field_items
        .iter()
        .find(|item| item.kind == "account")
        .unwrap();
    assert_eq!(account_item.detail_type, 0);
    assert_eq!(account_item.affected_rows, 1);
    assert_eq!(account_item.sample_lines, vec![4]);
    let ledger_pre = pre.ledger.as_ref().unwrap();
    assert_eq!(ledger_pre.book_id, BOOK_ID);
    assert_eq!(ledger_pre.total, 3);
    assert_eq!(ledger_pre.valid_rows, 1);
    assert_eq!(ledger_pre.needs_mapping_rows, 2);
    assert_eq!(ledger_pre.invalid_rows, 0);
    let conv = pre.conversion.as_ref().unwrap();
    assert_eq!(conv.tool_version, "2.0.0");
    assert_eq!(conv.source_kind, "generic_csv");
    assert_eq!(
        conv.source_file_sha256,
        "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
    );
    assert_eq!(
        conv.missing_fields_declared,
        vec!["category", "account_opening"]
    );
    assert_eq!(conv.inferred_count, 0);
    assert_eq!(conv.excluded_rows_count, 2);
    assert_eq!(pre.total_photos, 0);
    assert_eq!(pre.required_import_bytes, 40 * 1024 * 1024);
    assert_eq!(db_count("details"), 0);
    assert_eq!(db_count("import_batches"), 0);
    assert!(!guard.photo_root.join(".import-staging").exists());

    let bad_zip = guard.package("bad.zip", b"not a zip");
    assert_ledger_err(
        ledger_package_preflight(bad_zip.to_string_lossy().into_owned(), NOW_MS, TZ_CN),
        "LEDGER_PKG_ERR:invalid_zip:",
    );
    let missing_manifest = write_zip(
        &guard.dir,
        "missing-manifest.zip",
        &[("ledger.csv", v1_csv(&[]))],
    );
    assert_ledger_err(
        ledger_package_preflight(
            missing_manifest.to_string_lossy().into_owned(),
            NOW_MS,
            TZ_CN,
        ),
        "LEDGER_PKG_ERR:missing_manifest:",
    );
    let unsupported = write_zip(
        &guard.dir,
        "unsupported.zip",
        &[(
            "manifest.json",
            manifest_with_format("rstar-ledger-package-v2"),
        )],
    );
    assert_ledger_err(
        ledger_package_preflight(unsupported.to_string_lossy().into_owned(), NOW_MS, TZ_CN),
        "LEDGER_PKG_ERR:package_version_unsupported:",
    );

    let csv_pkg = write_zip(
        &guard.dir,
        "bad-ledger-csv.zip",
        &[
            (
                "manifest.json",
                import_manifest(
                    "\"ledger_file\":\"ledger.csv\",\"ledger_format\":\"standard-ledger-v1\"",
                    0,
                    1,
                    0,
                    0,
                    None,
                ),
            ),
            ("ledger.csv", b"wrong,header\r\n,,\r\n".to_vec()),
        ],
    );
    let csv_err = ledger_package_preflight(csv_pkg.to_string_lossy().into_owned(), NOW_MS, TZ_CN)
        .unwrap_err();
    assert!(
        csv_err.message.starts_with("CSV_ERR:"),
        "{}",
        csv_err.message
    );

    let xlsx_pkg = write_zip(
        &guard.dir,
        "bad-ledger-xlsx.zip",
        &[
            (
                "manifest.json",
                import_manifest(
                    "\"ledger_file\":\"ledger.xlsx\",\"ledger_format\":\"standard-ledger-v1\"",
                    0,
                    1,
                    0,
                    0,
                    None,
                ),
            ),
            ("ledger.xlsx", b"not an xlsx file".to_vec()),
        ],
    );
    let xlsx_err = ledger_package_preflight(xlsx_pkg.to_string_lossy().into_owned(), NOW_MS, TZ_CN)
        .unwrap_err();
    assert!(
        xlsx_err.message.starts_with("XLSX_ERR:"),
        "{}",
        xlsx_err.message
    );

    let legacy_pkg = write_zip(
        &guard.dir,
        "legacy-bad-photos.zip",
        &[
            ("ledger.csv", v1_csv(&[])),
            ("photos.csv", b"wrong,header\r\n".to_vec()),
        ],
    );
    let legacy_err =
        ledger_package_preflight(legacy_pkg.to_string_lossy().into_owned(), NOW_MS, TZ_CN)
            .unwrap_err();
    assert!(
        legacy_err.message.starts_with("PHOTO_PKG_ERR:"),
        "{}",
        legacy_err.message
    );
}

#[test]
fn import_new_package_reports_dto_writes_photos_and_cleans_staging() {
    let guard = LedgerTestGuard::new("import-new");
    let pkg = write_full_package(&guard, "import-new.zip");
    let pre = ledger_package_preflight(pkg.to_string_lossy().into_owned(), NOW_MS, TZ_CN).unwrap();
    let mut plan = plan_dto_for(&pkg, PhotoImportModeDto::New);
    assert_eq!(plan.expected_source_sha256, pre.source_sha256);
    let session = ledger_package_import_begin(
        pkg.to_string_lossy().into_owned(),
        "import-new.zip".into(),
        guard.photo_root_string(),
        NOW_MS,
        TZ_CN,
        i64::MAX,
        plan.clone(),
    )
    .unwrap();
    assert_eq!(session.supplement_target_batch_id, 0);
    let progress = wait_import_terminal(session.session_id);
    assert_eq!(progress.state, PhotoImportStateDto::Done);
    assert!(progress.error_code.is_none());
    assert_eq!(progress.total_photos, 1);
    assert_eq!(progress.processed_photos, 1);
    let result = progress.result.as_ref().unwrap();
    assert_eq!(result.accounts_created, 1);
    assert_eq!(result.accounts_updated, 0);
    assert_eq!(result.accounts_kept, 0);
    assert_eq!(result.created_accounts, 0);
    assert_eq!(result.created_groups, 0);
    assert_eq!(result.created_categories, 0);
    assert_eq!(result.created_members, 0);
    assert_eq!(result.photos_linked, 1);
    assert_eq!(result.photos_written, 1);
    assert_eq!(result.photos_reused, 0);
    assert_eq!(result.mode, PhotoImportModeDto::New);
    assert_eq!(result.affected_rows, 1);
    assert_eq!(result.supplemented_batch_id, 0);
    assert_eq!(result.supplement_id, 0);
    let ledger_report = result.ledger_report.as_ref().unwrap();
    assert_eq!(ledger_report.total, 1);
    assert_eq!(ledger_report.imported, 1);
    assert_eq!(ledger_report.skipped, 0);
    assert!(ledger_report.batch_id > 0);
    assert!(ledger_report.issues.is_empty());
    assert_eq!(ledger_report.skipped_member_split_count, 0);
    assert_eq!(ledger_report.dropped_tags_count, 0);
    assert_eq!(ledger_report.dropped_shops_count, 0);

    let batch_id = ledger_report.batch_id;
    assert_eq!(db_count("details"), 1);
    assert_eq!(db_count("import_batches"), 1);
    with_db(|conn| {
        let source: String = conn.query_row(
            "SELECT source FROM import_batches WHERE id = ?1",
            [batch_id],
            |row| row.get(0),
        )?;
        assert_eq!(source, "package_csv");
        let img_json: Option<String> =
            conn.query_row("SELECT img_json FROM details LIMIT 1", [], |row| row.get(0))?;
        let photo_sha = sha256_hex(&png(b"bridge-photo"));
        assert!(img_json
            .as_deref()
            .unwrap()
            .contains(&format!("book_{BOOK_ID}/import_{photo_sha}.png")));
        Ok(())
    });
    let placed = guard
        .book_dir()
        .join(format!("import_{}.png", sha256_hex(&png(b"bridge-photo"))));
    assert_eq!(fs::read(&placed).unwrap(), png(b"bridge-photo"));
    assert!(!guard.staging_dir(session.session_id).exists());

    // 预检即使已读取过 DTO，重复预检也不会写库；第二次导入未带 allow_duplicate 走既有重复错误。
    let duplicate_plan = plan_dto_for(&pkg, PhotoImportModeDto::New);
    let duplicate_session = ledger_package_import_begin(
        pkg.to_string_lossy().into_owned(),
        "import-new.zip".into(),
        guard.photo_root_string(),
        NOW_MS + 1000,
        TZ_CN,
        i64::MAX,
        duplicate_plan,
    )
    .unwrap();
    let duplicate = wait_import_terminal(duplicate_session.session_id);
    assert_eq!(duplicate.state, PhotoImportStateDto::Failed);
    assert_eq!(duplicate.error_code.as_deref(), Some("CSV_ERR:duplicate"));
    assert_eq!(db_count("details"), 1);
    assert!(!guard.staging_dir(duplicate_session.session_id).exists());

    plan.allow_duplicate = true;
    let allow_session = ledger_package_import_begin(
        pkg.to_string_lossy().into_owned(),
        "import-new.zip".into(),
        guard.photo_root_string(),
        NOW_MS + 2000,
        TZ_CN,
        i64::MAX,
        plan,
    )
    .unwrap();
    let allowed = wait_import_terminal(allow_session.session_id);
    assert_eq!(allowed.state, PhotoImportStateDto::Done);
    assert_eq!(db_count("details"), 2);
    assert_eq!(db_count("import_batches"), 2);
}

#[test]
fn q3b_import_plan_failures_leave_zero_writes_and_confirmed_plan_succeeds() {
    let guard = LedgerTestGuard::new("q3b-import");
    let accounts = account_csv(
        &[["合成缺类型账户", "", "", "CNY", "12.00", "", "", "", "是"]],
        true,
    );
    let ledger = v1_csv(&[
        v1_row(
            "支出",
            "2026-11-01",
            "餐饮",
            "早餐",
            "10.00",
            "现金",
            "仅日期",
        ),
        v1_row(
            "支出",
            "2026-11-02 08:00:00",
            "",
            "",
            "20.00",
            "现金",
            "缺大类",
        ),
        v1_row(
            "支出",
            "2026-11-03 08:00:00",
            "餐饮",
            "早餐",
            "30.00",
            "",
            "缺账户",
        ),
    ]);
    let contents = "\"accounts_file\":\"accounts.csv\",\"accounts_format\":\"rstar-account-init-v1\",\"ledger_file\":\"ledger.csv\",\"ledger_format\":\"standard-ledger-v1\"";
    let pkg = write_zip(
        &guard.dir,
        "q3b-import.zip",
        &[
            ("manifest.json", import_manifest(contents, 1, 3, 0, 0, None)),
            ("accounts.csv", accounts),
            ("ledger.csv", ledger),
        ],
    );
    let pkg_s = pkg.to_string_lossy().into_owned();

    // 缺账户类型选择 -> worker 返回 account_kind_unresolved。
    let first = ledger_package_import_begin(
        pkg_s.clone(),
        "q3b-import.zip".into(),
        guard.photo_root_string(),
        NOW_MS,
        TZ_CN,
        i64::MAX,
        plan_dto_for(&pkg, PhotoImportModeDto::New),
    )
    .unwrap();
    let first_done = wait_import_terminal(first.session_id);
    assert_eq!(first_done.state, PhotoImportStateDto::Failed);
    assert_eq!(
        first_done.error_code.as_deref(),
        Some("LEDGER_PKG_ERR:account_kind_unresolved")
    );
    assert_eq!(db_count("details"), 0);
    assert_eq!(db_count("import_batches"), 0);
    assert!(!guard.staging_dir(first.session_id).exists());

    // 已在预检选择账户类型但缺大类/缺账户确认 -> blank_field_unresolved。
    let mut second_plan = plan_dto_for(&pkg, PhotoImportModeDto::New);
    second_plan.account_kind_overrides = vec![LedgerPackageAccountKindOverrideDto {
        name: "合成缺类型账户".into(),
        kind: 1,
    }];
    let second = ledger_package_import_begin(
        pkg_s.clone(),
        "q3b-import.zip".into(),
        guard.photo_root_string(),
        NOW_MS + 1000,
        TZ_CN,
        i64::MAX,
        second_plan.clone(),
    )
    .unwrap();
    let second_done = wait_import_terminal(second.session_id);
    assert_eq!(second_done.state, PhotoImportStateDto::Failed);
    assert_eq!(
        second_done.error_code.as_deref(),
        Some("LEDGER_PKG_ERR:blank_field_unresolved")
    );
    assert_eq!(db_count("details"), 0);
    assert!(!guard.staging_dir(second.session_id).exists());

    // 补齐全部确认 -> 单事务成功，不写 NULL 外键，仅日期行落本地日零点。
    second_plan.blank_field_resolutions = vec![
        LedgerPackageBlankFieldResolutionDto {
            kind: "group".into(),
            detail_type: 0,
            action: "create".into(),
            existing_id: 0,
            create_name: "合成大类".into(),
            create_account_type: 0,
            create_icon: String::new(),
        },
        LedgerPackageBlankFieldResolutionDto {
            kind: "account".into(),
            detail_type: 0,
            action: "map_existing".into(),
            existing_id: seed::DEFAULT_ACCOUNT_ID,
            create_name: String::new(),
            create_account_type: 0,
            create_icon: String::new(),
        },
    ];
    let third = ledger_package_import_begin(
        pkg_s,
        "q3b-import.zip".into(),
        guard.photo_root_string(),
        NOW_MS + 2000,
        TZ_CN,
        i64::MAX,
        second_plan,
    )
    .unwrap();
    let third_done = wait_import_terminal(third.session_id);
    assert_eq!(third_done.state, PhotoImportStateDto::Done);
    let result = third_done.result.as_ref().unwrap();
    assert_eq!(result.accounts_created, 1);
    assert_eq!(result.created_groups, 1);
    assert_eq!(result.created_accounts, 0);
    let ledger_report = result.ledger_report.as_ref().unwrap();
    assert_eq!(ledger_report.total, 3);
    assert_eq!(ledger_report.imported, 3);
    assert_eq!(ledger_report.skipped, 0);
    assert_eq!(result.affected_rows, 3);
    with_db(|conn| {
        let null_count: i64 = conn.query_row(
            "SELECT COUNT(*) FROM details
             WHERE book_id = ?1 AND (group_id IS NULL OR account_id IS NULL)",
            [BOOK_ID],
            |row| row.get(0),
        )?;
        assert_eq!(null_count, 0);
        let date_time_ms: i64 = conn.query_row(
            "SELECT time_ms FROM details WHERE remark = '仅日期'",
            [],
            |row| row.get(0),
        )?;
        assert_eq!(date_time_ms.rem_euclid(86_400_000), 16 * 3_600_000);
        let kind: i64 = conn.query_row(
            "SELECT type FROM accounts WHERE book_id = ?1 AND name = '合成缺类型账户' AND deleted = 0",
            [BOOK_ID],
            |row| row.get(0),
        )?;
        assert_eq!(kind, 1);
        Ok(())
    });
    assert!(!guard.staging_dir(third.session_id).exists());
}

#[test]
fn account_only_and_supplement_flows_use_unified_bridge() {
    let guard = LedgerTestGuard::new("account-supplement");
    let account_only = write_zip(
        &guard.dir,
        "accounts-only.zip",
        &[
            (
                "manifest.json",
                import_manifest(
                    "\"accounts_file\":\"accounts.csv\",\"accounts_format\":\"rstar-account-init-v1\"",
                    1,
                    0,
                    0,
                    0,
                    None,
                ),
            ),
            (
                "accounts.csv",
                account_csv(
                    &[["合成仅账户", "储蓄卡", "", "CNY", "88.50", "", "", "", "是"]],
                    true,
                ),
            ),
        ],
    );
    let pre = ledger_package_preflight(account_only.to_string_lossy().into_owned(), NOW_MS, TZ_CN)
        .unwrap();
    assert!(pre.has_accounts && !pre.has_ledger);
    assert!(pre.ledger.is_none());
    let session = ledger_package_import_begin(
        account_only.to_string_lossy().into_owned(),
        "accounts-only.zip".into(),
        guard.photo_root_string(),
        NOW_MS,
        TZ_CN,
        i64::MAX,
        plan_dto_for(&account_only, PhotoImportModeDto::New),
    )
    .unwrap();
    let done = wait_import_terminal(session.session_id);
    assert_eq!(done.state, PhotoImportStateDto::Done);
    let result = done.result.as_ref().unwrap();
    assert_eq!(result.accounts_created, 1);
    assert!(result.ledger_report.is_none());
    assert_eq!(result.photos_linked, 0);
    assert_eq!(db_count("details"), 0);
    assert_eq!(db_count("import_batches"), 0);
    let fp_count: i64 = with_db(|conn| {
        Ok(conn.query_row(
            "SELECT COUNT(*) FROM configs WHERE key LIKE 'import_fp:%'",
            [],
            |row| row.get(0),
        )?)
    });
    assert_eq!(fp_count, 0);

    // 通过既有 CSV 导入建立可补图批次，再经统一包补图（忽略包内 accounts.csv）。
    let ledger = v1_csv(&[v1_row(
        "支出",
        "2026-11-01 08:00:00",
        "餐饮",
        "早餐",
        "10.00",
        "现金",
        "补图备注",
    )]);
    let ledger_path = guard.package("supplement-ledger.csv", &ledger);
    let csv_report = import_csv(
        ledger_path.to_string_lossy().into_owned(),
        NOW_MS,
        TZ_CN,
        Some(false),
    )
    .unwrap();
    let batch_id = csv_report.batch_id;
    assert!(batch_id > 0);
    let photo = png(b"supplement-photo");
    let sha = sha256_hex(&photo);
    let rel = format!("photos/r1/1_{sha}.png");
    let extra_accounts = account_csv(
        &[[
            "补图跳过账户",
            "储蓄卡",
            "",
            "CNY",
            "1.00",
            "",
            "",
            "",
            "是",
        ]],
        true,
    );
    let contents = "\"accounts_file\":\"accounts.csv\",\"accounts_format\":\"rstar-account-init-v1\",\"ledger_file\":\"ledger.csv\",\"ledger_format\":\"standard-ledger-v1\",\"photos_manifest\":\"photos.csv\"";
    let pkg = write_zip(
        &guard.dir,
        "supplement.zip",
        &[
            (
                "manifest.json",
                import_manifest(contents, 1, 1, 1, photo.len() as i64, None),
            ),
            ("accounts.csv", extra_accounts),
            ("ledger.csv", ledger),
            (
                "photos.csv",
                photos_csv(&[(1, 1, rel.clone(), sha.clone())], true),
            ),
            (rel.as_str(), photo.clone()),
        ],
    );
    let pre = ledger_package_preflight(pkg.to_string_lossy().into_owned(), NOW_MS, TZ_CN).unwrap();
    assert_eq!(pre.supplement_target_batch_id, batch_id);
    assert_eq!(pre.conflict_rows, 0);
    let session = ledger_package_import_begin(
        pkg.to_string_lossy().into_owned(),
        "supplement.zip".into(),
        guard.photo_root_string(),
        NOW_MS + 1000,
        TZ_CN,
        i64::MAX,
        plan_dto_for(&pkg, PhotoImportModeDto::SupplementExisting),
    )
    .unwrap();
    assert_eq!(session.supplement_target_batch_id, batch_id);
    let done = wait_import_terminal(session.session_id);
    assert_eq!(done.state, PhotoImportStateDto::Done);
    let result = done.result.as_ref().unwrap();
    assert_eq!(result.mode, PhotoImportModeDto::SupplementExisting);
    assert_eq!(result.ledger_report, None);
    assert_eq!(result.accounts_created, 0);
    assert_eq!(result.affected_rows, 1);
    assert_eq!(result.photos_linked, 1);
    assert_eq!(result.photos_written, 1);
    assert_eq!(result.supplemented_batch_id, batch_id);
    assert!(result.supplement_id > 0);
    let skipped_account_count: i64 = with_db(|conn| {
        Ok(conn.query_row(
            "SELECT COUNT(*) FROM accounts WHERE name = '补图跳过账户'",
            [],
            |row| row.get(0),
        )?)
    });
    assert_eq!(skipped_account_count, 0);
    assert_eq!(db_count("import_batches"), 1);
    let needed = guard.book_dir().join(format!("import_{sha}.png"));
    assert_eq!(fs::read(&needed).unwrap(), photo);
    assert!(!guard.staging_dir(session.session_id).exists());

    // 目标明细已有图片 -> 预检冲突，begin 直接拒绝且不 spawn。
    let pre_again =
        ledger_package_preflight(pkg.to_string_lossy().into_owned(), NOW_MS, TZ_CN).unwrap();
    assert_eq!(pre_again.conflict_rows, 1);
    assert_ledger_err(
        ledger_package_import_begin(
            pkg.to_string_lossy().into_owned(),
            "supplement.zip".into(),
            guard.photo_root_string(),
            NOW_MS + 2000,
            TZ_CN,
            i64::MAX,
            plan_dto_for(&pkg, PhotoImportModeDto::SupplementExisting),
        ),
        "LEDGER_PKG_ERR:supplement_target_has_photos:",
    );
}

#[test]
fn supplement_without_matching_batch_is_rejected_before_spawn() {
    let guard = LedgerTestGuard::new("supplement-missing");
    let pkg = write_full_package(&guard, "supplement-missing.zip");
    assert_ledger_err(
        ledger_package_import_begin(
            pkg.to_string_lossy().into_owned(),
            "supplement-missing.zip".into(),
            guard.photo_root_string(),
            NOW_MS,
            TZ_CN,
            i64::MAX,
            plan_dto_for(&pkg, PhotoImportModeDto::SupplementExisting),
        ),
        "LEDGER_PKG_ERR:supplement_batch_not_found:",
    );
    assert_eq!(db_count("details"), 0);
    assert!(!guard.photo_root.join(".import-staging").exists());
}

#[test]
fn import_rejects_invalid_stale_space_busy_sessions_and_toc_to_u() {
    let guard = LedgerTestGuard::new("import-errors");
    let pkg = write_full_package(&guard, "import-errors.zip");
    let pkg_s = pkg.to_string_lossy().into_owned();
    let plan = plan_dto_for(&pkg, PhotoImportModeDto::New);

    let mut stale_plan = plan.clone();
    stale_plan.expected_source_sha256 = "0".repeat(64);
    assert_ledger_err(
        ledger_package_import_begin(
            pkg_s.clone(),
            "import-errors.zip".into(),
            guard.photo_root_string(),
            NOW_MS,
            TZ_CN,
            i64::MAX,
            stale_plan,
        ),
        "LEDGER_PKG_ERR:preflight_stale:",
    );
    assert_ledger_err(
        ledger_package_import_begin(
            pkg_s.clone(),
            "import-errors.zip".into(),
            guard.photo_root_string(),
            NOW_MS,
            TZ_CN,
            1,
            plan.clone(),
        ),
        "LEDGER_PKG_ERR:insufficient_space:",
    );
    let bad_zip = guard.package("bad-import.zip", b"not a zip");
    assert_ledger_err(
        ledger_package_import_begin(
            bad_zip.to_string_lossy().into_owned(),
            "bad-import.zip".into(),
            guard.photo_root_string(),
            NOW_MS,
            TZ_CN,
            i64::MAX,
            plan_dto_for(&bad_zip, PhotoImportModeDto::New),
        ),
        "LEDGER_PKG_ERR:invalid_zip:",
    );
    assert_ledger_err(
        ledger_package_import_poll(9_999),
        "LEDGER_PKG_ERR:session_not_found:",
    );
    assert_ledger_err(
        ledger_package_import_cancel(9_999),
        "LEDGER_PKG_ERR:session_not_found:",
    );
    assert_eq!(db_count("details"), 0);
    assert_eq!(db_count("import_batches"), 0);

    // 活跃会话阻断新的导入。
    prepare_ledger_package_import_session_for_test(
        1,
        PhotoImportStateDto::Running,
        "LEDGER_PKG_ERR:canceled",
    );
    assert_ledger_err(
        ledger_package_import_begin(
            pkg_s,
            "import-errors.zip".into(),
            guard.photo_root_string(),
            NOW_MS,
            TZ_CN,
            i64::MAX,
            plan.clone(),
        ),
        "LEDGER_PKG_ERR:import_busy:",
    );
    reset_ledger_package_sessions_for_test();

    // Running -> Canceling 公开取消转换；重复取消返回 false。
    prepare_ledger_package_import_session_for_test(
        2,
        PhotoImportStateDto::Running,
        "LEDGER_PKG_ERR:canceled",
    );
    assert!(ledger_package_import_cancel(2).unwrap());
    assert_eq!(
        ledger_package_import_poll(2).unwrap().state,
        PhotoImportStateDto::Canceling
    );
    assert!(!ledger_package_import_cancel(2).unwrap());
    reset_ledger_package_sessions_for_test();

    // TOCTOU：staging 后包文件被改写，apply 的 SHA 校验拒绝且事务零写入。
    let toc_pkg = write_full_package(&guard, "toctou.zip");
    let toc_plan = storage_plan_for(&toc_pkg);
    prepare_ledger_package_import_session_for_test(
        50,
        PhotoImportStateDto::Running,
        "LEDGER_PKG_ERR:canceled",
    );
    force_ledger_package_import_post_stage_rewrite_for_test();
    run_ledger_package_import_worker_for_test(
        50,
        toc_pkg.clone(),
        storage_options(&guard.photo_root, 50),
        toc_plan,
    );
    let stale = ledger_package_import_poll(50).unwrap();
    assert_eq!(stale.state, PhotoImportStateDto::Failed);
    assert_eq!(
        stale.error_code.as_deref(),
        Some("LEDGER_PKG_ERR:preflight_stale")
    );
    assert_eq!(db_count("details"), 0);
    assert_eq!(db_count("import_batches"), 0);
    assert!(!guard.staging_dir(50).exists());
    assert!(!guard
        .book_dir()
        .join(format!("import_{}.png", sha256_hex(&png(b"bridge-photo"))))
        .exists());
    reset_ledger_package_sessions_for_test();

    // 取消收尾：清理 staging，写入零条数据。
    let cancel_pkg = write_full_package(&guard, "cancel-import.zip");
    let cancel_plan = storage_plan_for(&cancel_pkg);
    prepare_ledger_package_import_session_for_test(
        51,
        PhotoImportStateDto::Canceling,
        "LEDGER_PKG_ERR:canceled",
    );
    fs::create_dir_all(guard.staging_dir(51)).unwrap();
    fs::write(guard.staging_dir(51).join("junk.part"), b"partial").unwrap();
    run_ledger_package_import_worker_for_test(
        51,
        cancel_pkg,
        storage_options(&guard.photo_root, 51),
        cancel_plan,
    );
    let canceled = ledger_package_import_poll(51).unwrap();
    assert_eq!(canceled.state, PhotoImportStateDto::Canceled);
    assert_eq!(
        canceled.error_code.as_deref(),
        Some("LEDGER_PKG_ERR:canceled")
    );
    assert!(canceled.result.is_none());
    assert!(!guard.staging_dir(51).exists());
    assert_eq!(db_count("details"), 0);
    reset_ledger_package_sessions_for_test();

    // worker panic：返回 internal_error，并清理 staging。
    let panic_pkg = write_full_package(&guard, "panic-import.zip");
    force_ledger_package_import_post_stage_panic_for_test();
    let session = ledger_package_import_begin(
        panic_pkg.to_string_lossy().into_owned(),
        "panic-import.zip".into(),
        guard.photo_root_string(),
        NOW_MS,
        TZ_CN,
        i64::MAX,
        plan_dto_for(&panic_pkg, PhotoImportModeDto::New),
    )
    .unwrap();
    let failed = wait_import_terminal(session.session_id);
    assert_eq!(failed.state, PhotoImportStateDto::Failed);
    assert_eq!(
        failed.error_code.as_deref(),
        Some("LEDGER_PKG_ERR:internal_error")
    );
    assert!(failed.result.is_none());
    assert!(!guard.staging_dir(session.session_id).exists());
    assert_eq!(db_count("details"), 0);
    assert_eq!(db_count("import_batches"), 0);
}

#[test]
fn export_probe_begin_poll_is_deterministic_and_account_only_works() {
    let guard = LedgerTestGuard::new("export-happy");
    seed_export_detail(&guard);
    let photo = png(b"export-photo");
    let probe = ledger_package_export_probe(BOOK_ID, TZ_CN, EXPORTED_AT).unwrap();
    assert_eq!(probe.exported_at_ms, EXPORTED_AT);
    assert_eq!(probe.account_rows, 1);
    assert_eq!(probe.ledger_rows, 1);
    assert_eq!(probe.ledger_format, "standard-ledger-v1");
    assert_eq!(probe.referenced_photos, 1);
    assert_eq!(probe.included_photos, 1);
    assert_eq!(probe.missing_photos, 0);
    assert_eq!(probe.unsupported_photos, 0);
    assert_eq!(probe.invalid_refs, 0);
    assert_eq!(probe.included_photo_bytes, photo.len() as i64);
    assert!(probe.accounts_csv_bytes > 0);
    assert!(probe.ledger_csv_bytes > 0);
    assert!(probe.manifest_bytes > 0);
    assert_eq!(
        probe.required_export_bytes,
        probe.accounts_csv_bytes
            + probe.ledger_csv_bytes
            + probe.included_photo_bytes
            + probe.manifest_bytes
            + 8 * 1024 * 1024
    );
    assert!(!dir_has_zip_or_part(&guard.dir));

    let out1 = guard.out_path("export-1.zip");
    assert_ledger_err(
        ledger_package_export_begin(
            BOOK_ID,
            TZ_CN,
            EXPORTED_AT,
            guard.photo_root_string(),
            out1.to_string_lossy().into_owned(),
            probe.required_export_bytes - 1,
        ),
        "LEDGER_PKG_ERR:insufficient_space:",
    );
    assert!(!out1.exists());
    assert!(!guard.out_path("export-1.zip.part").exists());

    let session = ledger_package_export_begin(
        BOOK_ID,
        TZ_CN,
        EXPORTED_AT,
        guard.photo_root_string(),
        out1.to_string_lossy().into_owned(),
        probe.required_export_bytes,
    )
    .unwrap();
    let done = wait_export_terminal(session.session_id);
    assert_eq!(done.state, PhotoExportStateDto::Done);
    assert!(done.error_code.is_none());
    let report = done.result.as_ref().unwrap();
    assert_eq!(report.path, out1.to_string_lossy());
    assert_eq!(report.account_rows, 1);
    assert_eq!(report.ledger_rows, 1);
    assert_eq!(report.ledger_format, "standard-ledger-v1");
    assert_eq!(report.photos_included, 1);
    assert_eq!(report.photo_bytes, photo.len() as i64);
    assert_eq!(report.photos_skipped_missing, 0);
    assert_eq!(report.photos_skipped_unsupported, 0);
    assert_eq!(report.photos_skipped_invalid, 0);
    assert!(report.missing_photos.is_empty());
    assert!(report.unsupported_photos.is_empty());
    assert!(report.invalid_refs.is_empty());
    assert!(out1.is_file());
    assert!(!guard.out_path("export-1.zip.part").exists());
    let bytes1 = fs::read(&out1).unwrap();
    assert!(bytes1.starts_with(b"PK\x03\x04"));
    for name in ["manifest.json", "accounts.csv", "ledger.csv", "photos.csv"] {
        assert!(
            bytes1
                .windows(name.len())
                .any(|window| window == name.as_bytes()),
            "export missing entry name {name}"
        );
    }

    // 同快照 + 同 exported_at_ms 的两次导出字节一致。
    let out2 = guard.out_path("export-2.zip");
    let session2 = ledger_package_export_begin(
        BOOK_ID,
        TZ_CN,
        EXPORTED_AT,
        guard.photo_root_string(),
        out2.to_string_lossy().into_owned(),
        i64::MAX,
    )
    .unwrap();
    let done2 = wait_export_terminal(session2.session_id);
    assert_eq!(done2.state, PhotoExportStateDto::Done);
    let bytes2 = fs::read(&out2).unwrap();
    assert_eq!(bytes1, bytes2);

    // 输出路径必须在允许目录内且为 .zip。
    let outside = guard
        .dir
        .parent()
        .unwrap()
        .join("rstar-ledger-outside-not-allowed.zip");
    assert_ledger_err(
        ledger_package_export_begin(
            BOOK_ID,
            TZ_CN,
            EXPORTED_AT,
            guard.photo_root_string(),
            outside.to_string_lossy().into_owned(),
            i64::MAX,
        ),
        "LEDGER_PKG_ERR:export_write_error:",
    );
    assert_ledger_err(
        ledger_package_export_begin(
            BOOK_ID,
            TZ_CN,
            EXPORTED_AT,
            "relative-photo-root".into(),
            guard
                .out_path("bad-root.zip")
                .to_string_lossy()
                .into_owned(),
            i64::MAX,
        ),
        "LEDGER_PKG_ERR:export_write_error:",
    );

    // 仅账户账本（0 流水）可导出。
    let account_only_book = new_book("合成仅账户导出账本");
    with_db(|conn| {
        conn.execute(
            "INSERT INTO accounts(book_id, type, name, currency_id) VALUES (?1, 0, '合成账户', 0)",
            [account_only_book],
        )?;
        Ok(())
    });
    let only_probe = ledger_package_export_probe(account_only_book, TZ_CN, EXPORTED_AT).unwrap();
    assert_eq!(only_probe.account_rows, 1);
    assert_eq!(only_probe.ledger_rows, 0);
    assert_eq!(only_probe.included_photos, 0);
    let only_out = guard.out_path("export-account-only.zip");
    let only_session = ledger_package_export_begin(
        account_only_book,
        TZ_CN,
        EXPORTED_AT,
        guard.photo_root_string(),
        only_out.to_string_lossy().into_owned(),
        i64::MAX,
    )
    .unwrap();
    let only_done = wait_export_terminal(only_session.session_id);
    assert_eq!(only_done.state, PhotoExportStateDto::Done);
    let only_report = only_done.result.as_ref().unwrap();
    assert_eq!(only_report.account_rows, 1);
    assert_eq!(only_report.ledger_rows, 0);
    assert_eq!(only_report.photos_included, 0);
    assert!(only_out.is_file());
}

#[test]
fn export_q4a_blocks_in_fixed_order_with_bare_account_codes_and_zero_files() {
    let guard = LedgerTestGuard::new("export-q4a");
    let out = guard.out_path("blocked.zip");

    // ① 账本不存在。
    assert_ledger_err(
        ledger_package_export_probe(9_999, TZ_CN, EXPORTED_AT),
        "LEDGER_PKG_ERR:book_not_found:",
    );
    assert_ledger_err(
        ledger_package_export_begin(
            9_999,
            TZ_CN,
            EXPORTED_AT,
            guard.photo_root_string(),
            out.to_string_lossy().into_owned(),
            i64::MAX,
        ),
        "LEDGER_PKG_ERR:book_not_found:",
    );
    assert!(!dir_has_zip_or_part(&guard.dir));

    // ⑤ 0 账户且 0 流水。
    let empty_book = new_book("合成空账本");
    assert_ledger_err(
        ledger_package_export_probe(empty_book, TZ_CN, EXPORTED_AT),
        "LEDGER_PKG_ERR:empty_package:",
    );

    // ② 既有 export_preflight（引用已删账户）先于限额/空包。
    with_db(|conn| {
        conn.execute(
            "UPDATE accounts SET deleted = 1 WHERE id = ?1",
            [seed::DEFAULT_ACCOUNT_ID],
        )?;
        DetailRepo::new(conn).insert(&Detail {
            book_id: BOOK_ID,
            detail_type: detail_type::EXPENSE,
            time_ms: BASE_TIME,
            amount_cents: 1_000,
            account_id: Some(seed::DEFAULT_ACCOUNT_ID),
            ..Default::default()
        })?;
        Ok(())
    });
    let export_err = ledger_package_export_probe(BOOK_ID, TZ_CN, EXPORTED_AT).unwrap_err();
    assert!(
        export_err
            .message
            .starts_with("EXPORT_ERR:export_ref_deleted"),
        "{}",
        export_err.message
    );
    assert!(!dir_has_zip_or_part(&guard.dir));

    // ④ 同名存活账户 -> 裸码 account_export_duplicate_name；begin 与 probe 一致。
    let dup_book = new_book("合成重名账本");
    with_db(|conn| {
        conn.execute_batch("BEGIN")?;
        {
            conn.execute(
                "INSERT INTO accounts(book_id, type, name, currency_id) VALUES (?1, 0, '合成账户0000', 0)",
                [dup_book],
            )?;
            conn.execute(
                "INSERT INTO accounts(book_id, type, name, currency_id) VALUES (?1, 0, '合成账户0000', 0)",
                [dup_book],
            )?;
        }
        conn.execute_batch("COMMIT")?;
        Ok(())
    });
    let dup_probe = ledger_package_export_probe(dup_book, TZ_CN, EXPORTED_AT).unwrap_err();
    assert_eq!(dup_probe.message, "account_export_duplicate_name");
    let dup_begin = ledger_package_export_begin(
        dup_book,
        TZ_CN,
        EXPORTED_AT,
        guard.photo_root_string(),
        out.to_string_lossy().into_owned(),
        i64::MAX,
    )
    .unwrap_err();
    assert_eq!(dup_begin.message, "account_export_duplicate_name");
    assert!(!dir_has_zip_or_part(&guard.dir));

    // ④ 非主币存活账户 -> 裸码 account_export_foreign_currency。
    let fx_book = new_book("合成外币账本");
    let usd_id: i64 = with_db(|conn| {
        Ok(
            conn.query_row("SELECT id FROM currencies WHERE code = 'USD'", [], |row| {
                row.get(0)
            })?,
        )
    });
    with_db(|conn| {
        conn.execute(
            "INSERT INTO accounts(book_id, type, name, currency_id) VALUES (?1, 0, '合成外币账户', ?2)",
            rusqlite::params![fx_book, usd_id],
        )?;
        Ok(())
    });
    let fx_probe = ledger_package_export_probe(fx_book, TZ_CN, EXPORTED_AT).unwrap_err();
    assert_eq!(fx_probe.message, "account_export_foreign_currency");
    assert!(!dir_has_zip_or_part(&guard.dir));

    // ③ 账户超过 2,000 且带同名仍先报 export_limit_exceeded（限额先于同名）。
    let limit_book = new_book("合成超限账本");
    with_db(|conn| {
        let tx = conn.unchecked_transaction()?;
        {
            let mut stmt = tx.prepare(
                "INSERT INTO accounts(book_id, type, name, currency_id) VALUES (?1, 0, ?2, 0)",
            )?;
            for i in 0..2_001 {
                let name = if i == 2_000 {
                    "合成账户0000".to_string()
                } else {
                    format!("合成账户{i:04}")
                };
                stmt.execute(rusqlite::params![limit_book, name])?;
            }
        }
        tx.commit()?;
        Ok(())
    });
    assert_ledger_err(
        ledger_package_export_probe(limit_book, TZ_CN, EXPORTED_AT),
        "LEDGER_PKG_ERR:export_limit_exceeded:",
    );
    assert!(!dir_has_zip_or_part(&guard.dir));
}

#[test]
fn export_cancel_busy_sessions_and_panic_cleanup_remove_part() {
    let guard = LedgerTestGuard::new("export-states");
    seed_export_detail(&guard);
    let out = guard.out_path("export-states.zip");

    prepare_ledger_package_export_session_for_test(1, PhotoExportStateDto::Running);
    assert_ledger_err(
        ledger_package_export_begin(
            BOOK_ID,
            TZ_CN,
            EXPORTED_AT,
            guard.photo_root_string(),
            out.to_string_lossy().into_owned(),
            i64::MAX,
        ),
        "LEDGER_PKG_ERR:export_busy:",
    );
    assert_ledger_err(
        ledger_package_export_poll(9_999),
        "LEDGER_PKG_ERR:session_not_found:",
    );
    assert_ledger_err(
        ledger_package_export_cancel(9_999),
        "LEDGER_PKG_ERR:session_not_found:",
    );
    reset_ledger_package_sessions_for_test();

    prepare_ledger_package_export_session_for_test(2, PhotoExportStateDto::Running);
    assert!(ledger_package_export_cancel(2).unwrap());
    assert_eq!(
        ledger_package_export_poll(2).unwrap().state,
        PhotoExportStateDto::Canceling
    );
    assert!(!ledger_package_export_cancel(2).unwrap());
    reset_ledger_package_sessions_for_test();

    // 已请求取消的 worker 清理 `.part`、不落位最终 ZIP。
    let cancel_out = guard.out_path("export-cancel.zip");
    let snapshot = crate::api::with_conn(|conn| {
        build_ledger_package_export_snapshot(
            conn,
            LedgerPackageExportOptions {
                book_id: BOOK_ID,
                utc_offset_ms: TZ_CN,
                exported_at_ms: EXPORTED_AT,
                photo_root: guard.photo_root.clone(),
                out_path: cancel_out.clone(),
                available_bytes: i64::MAX,
            },
        )
    })
    .unwrap();
    prepare_ledger_package_export_session_for_test(700, PhotoExportStateDto::Canceling);
    fs::write(guard.out_path("export-cancel.zip.part"), b"partial").unwrap();
    run_ledger_package_export_worker_for_test(700, snapshot);
    let canceled = ledger_package_export_poll(700).unwrap();
    assert_eq!(canceled.state, PhotoExportStateDto::Canceled);
    assert_eq!(
        canceled.error_code.as_deref(),
        Some("LEDGER_PKG_ERR:canceled")
    );
    assert!(canceled.result.is_none());
    assert!(!cancel_out.exists());
    assert!(!guard.out_path("export-cancel.zip.part").exists());
    reset_ledger_package_sessions_for_test();

    // worker 进度 panic：catch_unwind 后返回 internal_error，并清理 `.part`。
    let panic_out = guard.out_path("export-panic.zip");
    force_ledger_package_export_progress_panic_for_test();
    let session = ledger_package_export_begin(
        BOOK_ID,
        TZ_CN,
        EXPORTED_AT,
        guard.photo_root_string(),
        panic_out.to_string_lossy().into_owned(),
        i64::MAX,
    )
    .unwrap();
    let failed = wait_export_terminal(session.session_id);
    assert_eq!(failed.state, PhotoExportStateDto::Failed);
    assert_eq!(
        failed.error_code.as_deref(),
        Some("LEDGER_PKG_ERR:internal_error")
    );
    assert!(failed.result.is_none());
    assert!(!panic_out.exists());
    assert!(!guard.out_path("export-panic.zip.part").exists());
    assert_eq!(db_count("details"), 1);
}
