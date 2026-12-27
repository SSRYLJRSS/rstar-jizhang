//! 统一标准账单包 `ledger-package-v1` 导入/导出回归（ADR-0107）。
//!
//! 全部使用合成数据；覆盖唯一 6 步校验顺序、Q3-B compat 隔离、Q4-A 导出阻断、
//! 事务内账户/补图/照片落位与失败清理、BOM 容忍、历史包兼容与 58 码表。

#![allow(clippy::unwrap_used, clippy::expect_used)]

use std::collections::HashSet;
use std::fs::{self, File};
use std::io::{Read, Write};
use std::panic::AssertUnwindSafe;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

use rstar_core::detail_type;
use rstar_storage::account_init::{
    account_init_preflight, FILE_MARKER, HEADER_LINE as ACCOUNT_HEADER_LINE,
};
use rstar_storage::csvio::{import_book_from_path_with, HEADER};
use rstar_storage::import_preflight::import_preflight_path;
use rstar_storage::ledger_package::{
    apply_staged_ledger_package, inspect_ledger_package, ledger_package_preflight,
    stage_ledger_package, LedgerBlankFieldResolution, LedgerPackageAccountKindOverride,
    LedgerPackageImportHooks, LedgerPackageImportOptions, LedgerPackageImportPlan,
    LedgerPackageImportReport, LEDGER_PACKAGE_ERROR_CODES, LEDGER_PKG_ERR_PREFIX,
};
use rstar_storage::ledger_package_export::{
    build_ledger_package_export_snapshot, ledger_package_export_probe,
    probe_ledger_package_export_snapshot, run_ledger_package_export,
    scan_ledger_package_export_snapshot, LedgerPackageExportHooks, LedgerPackageExportOptions,
};
use rstar_storage::photo_export_package::{
    build_photo_export_snapshot, run_photo_export, PhotoExportHooks, PhotoExportOptions,
};
use rstar_storage::photo_package::PhotoImportMode;
use rstar_storage::repo::{Detail, DetailRepo};
use rstar_storage::{open_memory, seed, StorageError};
use rusqlite::Connection;
use sha2::{Digest, Sha256};
use zip::write::SimpleFileOptions;
use zip::{CompressionMethod, ZipWriter};

const BOOK_ID: i64 = seed::DEFAULT_BOOK_ID;
const TZ_CN: i64 = 8 * 3_600_000;
const NOW_MS: i64 = 1_786_761_000_000;
const BASE_TIME: i64 = 1_786_761_000_000;
const EXPORTED_AT: i64 = 1_766_300_000_000;

static SEQ: AtomicUsize = AtomicUsize::new(0);

struct TempDir {
    path: PathBuf,
}

impl TempDir {
    fn new(tag: &str) -> Self {
        let path = std::env::temp_dir().join(format!(
            "rstar-ledger-pkg-{tag}-{}-{}",
            std::process::id(),
            SEQ.fetch_add(1, Ordering::Relaxed)
        ));
        let _ = fs::remove_dir_all(&path);
        fs::create_dir_all(&path).unwrap();
        Self { path }
    }

    fn path(&self) -> &Path {
        &self.path
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.path);
    }
}

fn seeded_db() -> Connection {
    let conn = open_memory().unwrap();
    seed::seed_default_data(&conn).unwrap();
    seed::ensure_preset_currencies(&conn).unwrap();
    conn
}

fn sha256_hex(bytes: &[u8]) -> String {
    format!("{:x}", Sha256::digest(bytes))
}

fn file_sha256(path: &Path) -> String {
    sha256_hex(&fs::read(path).unwrap())
}

fn png(tag: &[u8]) -> Vec<u8> {
    let mut out = vec![0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];
    out.extend_from_slice(tag);
    out
}

fn err_text<T>(result: Result<T, StorageError>) -> String {
    match result {
        Ok(_) => panic!("expected storage error"),
        Err(error) => error.to_string(),
    }
}

fn assert_contains<T>(result: Result<T, StorageError>, needle: &str) {
    let text = err_text(result);
    assert!(
        text.contains(needle),
        "expected `{needle}` in error `{text}`"
    );
}

fn assert_ledger_err<T>(result: Result<T, StorageError>, code: &str) {
    let expected = format!("{LEDGER_PKG_ERR_PREFIX}{code}");
    assert_contains(result, &expected);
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

fn export_manifest(
    contents: &str,
    account_rows: i64,
    ledger_rows: i64,
    photos_included: i64,
    photo_bytes: i64,
) -> Vec<u8> {
    format!(
        "{{\"format\":\"rstar-ledger-package-v1\",\"kind\":\"export\",\"created_at_ms\":1766800000000,\"contents\":{{{contents}}},\"stats\":{{\"account_rows\":{account_rows},\"ledger_rows\":{ledger_rows},\"photos_included\":{photos_included},\"photo_bytes\":{photo_bytes}}},\"export_audit\":{{\"missing_count\":0,\"unsupported_count\":0,\"missing_photos\":[],\"unsupported_photos\":[],\"invalid_refs\":[]}}}}"
    )
    .into_bytes()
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

fn manifest_with_format(format: &str, kind: &str) -> Vec<u8> {
    if kind == "export" {
        format!(
            "{{\"format\":\"{format}\",\"kind\":\"export\",\"created_at_ms\":1766800000000,\"contents\":{{}},\"stats\":{{\"account_rows\":0,\"ledger_rows\":0,\"photos_included\":0,\"photo_bytes\":0}},\"export_audit\":{{\"missing_count\":0,\"unsupported_count\":0,\"missing_photos\":[],\"unsupported_photos\":[],\"invalid_refs\":[]}}}}"
        )
        .into_bytes()
    } else {
        format!(
            "{{\"format\":\"{format}\",\"kind\":\"import\",\"created_at_ms\":1766800000000,\"contents\":{{}},\"stats\":{{\"account_rows\":0,\"ledger_rows\":0,\"photos_included\":0,\"photo_bytes\":0}}}}"
        )
        .into_bytes()
    }
}

fn zip_entries(path: &Path) -> Vec<(String, Vec<u8>)> {
    let mut archive = zip::ZipArchive::new(File::open(path).unwrap()).unwrap();
    let mut out = Vec::new();
    for index in 0..archive.len() {
        let mut entry = archive.by_index(index).unwrap();
        let name = entry.name().to_string();
        let mut data = Vec::new();
        entry.read_to_end(&mut data).unwrap();
        out.push((name, data));
    }
    out
}

fn zip_entry(path: &Path, name: &str) -> Vec<u8> {
    zip_entries(path)
        .into_iter()
        .find(|(entry_name, _)| entry_name == name)
        .map(|(_, data)| data)
        .unwrap_or_else(|| panic!("zip entry not found: {name}"))
}

fn write_zip(path: &Path, entries: &[(String, Vec<u8>)]) {
    let mut writer = ZipWriter::new(File::create(path).unwrap());
    for (name, data) in entries {
        writer
            .start_file(
                name,
                SimpleFileOptions::default().compression_method(CompressionMethod::Deflated),
            )
            .unwrap();
        writer.write_all(data).unwrap();
    }
    writer.finish().unwrap();
}

fn write_package(dir: &Path, name: &str, entries: &[(&str, Vec<u8>)]) -> PathBuf {
    let path = dir.join(name);
    let owned: Vec<(String, Vec<u8>)> = entries
        .iter()
        .map(|(n, data)| ((*n).to_string(), data.clone()))
        .collect();
    write_zip(&path, &owned);
    path
}

fn photo_root(base: &Path, tag: &str) -> PathBuf {
    let root = base.join(format!("photos-{tag}"));
    fs::create_dir_all(root.join("gen-test").join("photos").join("book_1")).unwrap();
    fs::write(root.join("CURRENT"), "gen-test").unwrap();
    root
}

fn write_photo(root: &Path, key: &str, bytes: &[u8]) {
    let path = root.join("gen-test").join("photos").join(key);
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).unwrap();
    }
    fs::write(path, bytes).unwrap();
}

fn import_opts(pkg: &Path, root: &Path, session_id: i64) -> LedgerPackageImportOptions {
    fs::create_dir_all(root).unwrap();
    LedgerPackageImportOptions {
        source_file_name: pkg
            .file_name()
            .unwrap_or_default()
            .to_string_lossy()
            .into_owned(),
        photo_root: root.to_path_buf(),
        session_id,
        now_ms: NOW_MS,
        utc_offset_ms: TZ_CN,
        available_bytes: i64::MAX,
    }
}

fn plan_for(pkg: &Path, mode: PhotoImportMode) -> LedgerPackageImportPlan {
    LedgerPackageImportPlan {
        expected_source_sha256: file_sha256(pkg),
        mode,
        allow_duplicate: false,
        update_existing_account_names: Vec::new(),
        account_kind_overrides: Vec::new(),
        item_resolutions: Vec::new(),
        blank_field_resolutions: Vec::new(),
        skipped_lines: Vec::new(),
    }
}

fn apply_new(
    conn: &Connection,
    pkg: &Path,
    root: &Path,
    session_id: i64,
) -> Result<LedgerPackageImportReport, StorageError> {
    let opts = import_opts(pkg, root, session_id);
    let staged = stage_ledger_package(pkg, &opts, &LedgerPackageImportHooks::default())?;
    let plan = plan_for(pkg, PhotoImportMode::New);
    apply_staged_ledger_package(
        conn,
        BOOK_ID,
        &opts,
        &plan,
        staged,
        &LedgerPackageImportHooks::default(),
    )
}

fn apply_new_with_plan(
    conn: &Connection,
    pkg: &Path,
    root: &Path,
    session_id: i64,
    plan: &LedgerPackageImportPlan,
    hooks: &LedgerPackageImportHooks<'_>,
) -> Result<LedgerPackageImportReport, StorageError> {
    let opts = import_opts(pkg, root, session_id);
    let staged = stage_ledger_package(pkg, &opts, hooks)?;
    apply_staged_ledger_package(conn, BOOK_ID, &opts, plan, staged, hooks)
}

fn export_opts(
    photo_root: &Path,
    out_path: &Path,
    book_id: i64,
    available_bytes: i64,
) -> LedgerPackageExportOptions {
    LedgerPackageExportOptions {
        book_id,
        utc_offset_ms: TZ_CN,
        exported_at_ms: EXPORTED_AT,
        photo_root: photo_root.to_path_buf(),
        out_path: out_path.to_path_buf(),
        available_bytes,
    }
}

fn count(conn: &Connection, table: &str) -> i64 {
    conn.query_row(&format!("SELECT COUNT(*) FROM {table}"), [], |r| r.get(0))
        .unwrap()
}

fn staging_dir(root: &Path, session_id: i64) -> PathBuf {
    root.join(".import-staging").join(session_id.to_string())
}

fn issue_codes(issues: &[rstar_storage::csvio::RowIssue]) -> HashSet<String> {
    issues.iter().map(|issue| issue.code.clone()).collect()
}

#[test]
fn error_code_table_has_exactly_58_unique_stable_codes() {
    assert_eq!(LEDGER_PKG_ERR_PREFIX, "LEDGER_PKG_ERR:");
    assert_eq!(LEDGER_PACKAGE_ERROR_CODES.len(), 58);
    let unique: HashSet<&str> = LEDGER_PACKAGE_ERROR_CODES.into_iter().collect();
    assert_eq!(unique.len(), 58);
    for code in LEDGER_PACKAGE_ERROR_CODES {
        assert!(!code.is_empty());
        assert!(
            code.chars().all(|c| c.is_ascii_lowercase() || c == '_'),
            "unexpected code characters: {code}"
        );
    }
    for expected in [
        "invalid_zip",
        "encrypted_zip",
        "unsafe_path",
        "duplicate_entry",
        "file_too_large",
        "too_many_entries",
        "package_too_large",
        "compression_ratio",
        "missing_manifest",
        "invalid_manifest",
        "invalid_package_layout",
        "package_version_unsupported",
        "empty_package",
        "multiple_ledgers",
        "invalid_photos_header",
        "invalid_photos_row",
        "row_out_of_range",
        "invalid_order",
        "duplicate_mapping",
        "missing_photo",
        "orphan_photo",
        "hash_mismatch",
        "unsupported_photo_format",
        "too_many_photos",
        "photo_too_large",
        "photo_row_not_allowed",
        "invalid_current_generation",
        "current_generation_changed",
        "photo_storage_error",
        "preflight_stale",
        "account_kind_unresolved",
        "blank_field_unresolved",
        "missing_item_unresolved",
        "missing_item_choice_invalid",
        "missing_item_ambiguous",
        "create_name_duplicate",
        "missing_item_conflict",
        "category_parent_unresolved",
        "too_many_missing_items",
        "skip_selection_invalid",
        "skip_line_not_invalid",
        "skip_group_incomplete",
        "too_many_invalid_rows",
        "no_valid_rows",
        "supplement_batch_not_found",
        "supplement_batch_modified",
        "supplement_target_has_photos",
        "insufficient_space",
        "canceled",
        "no_current_book",
        "book_not_found",
        "import_busy",
        "export_busy",
        "session_not_found",
        "export_limit_exceeded",
        "exported_at_mismatch",
        "export_write_error",
        "internal_error",
    ] {
        assert!(
            LEDGER_PACKAGE_ERROR_CODES.contains(&expected),
            "missing stable code {expected}"
        );
    }
}

#[test]
fn six_step_priority_orders_layout_manifest_photos_and_empty_checks() {
    let dir = TempDir::new("six-step");
    let ledger = v1_csv(&[v1_row(
        "支出",
        "2026-11-01 08:00:00",
        "餐饮",
        "早餐",
        "10.00",
        "现金",
        "合成",
    )]);
    let ledger_decl = "\"ledger_file\":\"ledger.csv\",\"ledger_format\":\"standard-ledger-v1\"";
    let p1 = png(b"six-step-one");
    let p2 = png(b"six-step-two");
    let sha1 = sha256_hex(&p1);
    let sha2 = sha256_hex(&p2);
    let path1 = format!("photos/r1/1_{sha1}.png");
    let path2 = format!("photos/r2/1_{sha2}.png");

    // 步骤 1：垃圾文件不是 ZIP。
    let bad_zip = dir.path().join("not-a-zip.zip");
    fs::write(&bad_zip, b"not a zip").unwrap();
    assert_ledger_err(inspect_ledger_package(&bad_zip), "invalid_zip");

    // 步骤 2 先于步骤 3：未知版本即使伴随非法布局也先报版本不支持。
    let unsupported = write_package(
        dir.path(),
        "unsupported.zip",
        &[
            (
                "manifest.json",
                manifest_with_format("rstar-ledger-package-v2", "import"),
            ),
            ("extra.txt", b"x".to_vec()),
        ],
    );
    assert_ledger_err(
        inspect_ledger_package(&unsupported),
        "package_version_unsupported",
    );

    // 非法顶层/嵌套布局（步骤 3）。
    let layout = write_package(
        dir.path(),
        "layout.zip",
        &[
            ("manifest.json", export_manifest(ledger_decl, 0, 1, 0, 0)),
            ("ledger.csv", ledger.clone()),
            ("other/x.txt", b"x".to_vec()),
        ],
    );
    assert_ledger_err(inspect_ledger_package(&layout), "invalid_package_layout");

    // 双账本（步骤 3）。
    let double = write_package(
        dir.path(),
        "double-ledger.zip",
        &[
            ("manifest.json", export_manifest(ledger_decl, 0, 1, 0, 0)),
            ("ledger.csv", ledger.clone()),
            ("ledger.xlsx", b"PK".to_vec()),
        ],
    );
    assert_ledger_err(inspect_ledger_package(&double), "multiple_ledgers");

    // 无 manifest 且不满足历史包 2b 条件的普通 ZIP（步骤 2c）。
    let no_manifest = write_package(
        dir.path(),
        "no-manifest.zip",
        &[
            ("ledger.csv", ledger.clone()),
            ("accounts.csv", account_csv(&[], true)),
        ],
    );
    assert_ledger_err(inspect_ledger_package(&no_manifest), "missing_manifest");

    // 非法 JSON / 重复键 -> invalid_manifest（步骤 2）。
    let bad_json = write_package(
        dir.path(),
        "bad-json.zip",
        &[(
            "manifest.json",
            b"{\"format\":\"rstar-ledger-package-v1\",\"kind\":\"import\",\"kind\":\"export\"}"
                .to_vec(),
        )],
    );
    assert_ledger_err(inspect_ledger_package(&bad_json), "invalid_manifest");

    // 步骤 5：只有 manifest、0 账户 0 流水 -> empty_package。
    let empty = write_package(
        dir.path(),
        "empty.zip",
        &[("manifest.json", import_manifest("", 0, 0, 0, 0, None))],
    );
    assert_ledger_err(inspect_ledger_package(&empty), "empty_package");

    // 步骤 6：孤立图片（manifest stats.photo_bytes 覆盖全部实际条目）。
    let orphan_contents = format!("{ledger_decl},\"photos_manifest\":\"photos.csv\"");
    let orphan = write_package(
        dir.path(),
        "orphan.zip",
        &[
            (
                "manifest.json",
                export_manifest(&orphan_contents, 0, 1, 1, (p1.len() + p2.len()) as i64),
            ),
            ("ledger.csv", ledger.clone()),
            (
                "photos.csv",
                photos_csv(&[(1, 1, path1.clone(), sha1.clone())], false),
            ),
            (&path1, p1.clone()),
            (&path2, p2.clone()),
        ],
    );
    assert_ledger_err(inspect_ledger_package(&orphan), "orphan_photo");

    // 步骤 6：缺图（photo_bytes 按实际 0 字节申报）。
    let missing_photo = write_package(
        dir.path(),
        "missing-photo.zip",
        &[
            (
                "manifest.json",
                export_manifest(&orphan_contents, 0, 1, 1, 0),
            ),
            ("ledger.csv", ledger.clone()),
            (
                "photos.csv",
                photos_csv(&[(1, 1, path1.clone(), sha1.clone())], false),
            ),
        ],
    );
    assert_ledger_err(inspect_ledger_package(&missing_photo), "missing_photo");

    // 仅表头 photos.csv：声明 photos_manifest 时合法通过。
    let header_only_declared = write_package(
        dir.path(),
        "header-declared.zip",
        &[
            (
                "manifest.json",
                export_manifest(&orphan_contents, 0, 1, 0, 0),
            ),
            ("ledger.csv", ledger.clone()),
            ("photos.csv", photos_csv(&[], false)),
        ],
    );
    let inspected = inspect_ledger_package(&header_only_declared).unwrap();
    assert_eq!(inspected.ledger_rows, 1);
    assert_eq!(inspected.photos_included, 0);
    assert_eq!(inspected.photo_bytes, 0);

    // 仅表头 photos.csv 但未声明 photos_manifest -> 步骤 4 invalid_manifest。
    let header_only_undeclared = write_package(
        dir.path(),
        "header-undeclared.zip",
        &[
            ("manifest.json", export_manifest(ledger_decl, 0, 1, 0, 0)),
            ("ledger.csv", ledger.clone()),
            ("photos.csv", photos_csv(&[], false)),
        ],
    );
    assert_ledger_err(
        inspect_ledger_package(&header_only_undeclared),
        "invalid_manifest",
    );

    // 声明 photos_manifest 却缺 photos.csv -> 步骤 4 invalid_manifest。
    let missing_photos_csv = write_package(
        dir.path(),
        "missing-photos-csv.zip",
        &[
            (
                "manifest.json",
                export_manifest(&orphan_contents, 0, 1, 0, 0),
            ),
            ("ledger.csv", ledger.clone()),
        ],
    );
    assert_ledger_err(
        inspect_ledger_package(&missing_photos_csv),
        "invalid_manifest",
    );

    // 存在 photos/** 文件却未声明 photos.csv -> 步骤 4 invalid_manifest。
    let files_without_csv = write_package(
        dir.path(),
        "files-without-csv.zip",
        &[
            (
                "manifest.json",
                export_manifest(ledger_decl, 0, 1, 0, p1.len() as i64),
            ),
            ("ledger.csv", ledger.clone()),
            (&path1, p1.clone()),
        ],
    );
    assert_ledger_err(
        inspect_ledger_package(&files_without_csv),
        "invalid_manifest",
    );

    // 预检错误同样带统一前缀且不触碰 DB。
    let conn = seeded_db();
    assert_ledger_err(
        ledger_package_preflight(&conn, BOOK_ID, &orphan, NOW_MS, TZ_CN),
        "orphan_photo",
    );
    assert_eq!(count(&conn, "details"), 0);
    assert_eq!(count(&conn, "import_batches"), 0);
}

#[test]
fn export_roundtrip_deterministic_zip_and_import_photos() {
    let dir = TempDir::new("roundtrip");
    let conn = seeded_db();
    let (group_id, category_id): (i64, i64) = conn
        .query_row(
            "SELECT g.id, c.id FROM type_groups g JOIN categories c ON c.group_id = g.id
             WHERE g.book_id = ?1 AND g.detail_type = ?2 ORDER BY g.id, c.id LIMIT 1",
            rusqlite::params![BOOK_ID, detail_type::EXPENSE],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .unwrap();
    let photo = png(b"roundtrip-photo");
    let photo_sha = sha256_hex(&photo);
    DetailRepo::new(&conn)
        .insert(&Detail {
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
        })
        .unwrap();
    let root = photo_root(dir.path(), "source");
    write_photo(&root, "book_1/a.png", &photo);
    let out1 = dir.path().join("export-1.zip");
    let out2 = dir.path().join("export-2.zip");

    let snapshot =
        build_ledger_package_export_snapshot(&conn, export_opts(&root, &out1, BOOK_ID, i64::MAX))
            .unwrap();
    assert_eq!(snapshot.account_rows, 1);
    assert_eq!(snapshot.rows.len(), 1);
    let probe = probe_ledger_package_export_snapshot(&snapshot).unwrap();
    assert_eq!(probe.account_rows, 1);
    assert_eq!(probe.ledger_rows, 1);
    assert_eq!(probe.ledger_format, "standard-ledger-v1");
    assert_eq!(probe.included_photos, 1);
    assert_eq!(probe.included_photo_bytes, photo.len() as i64);
    assert_eq!(
        probe.required_export_bytes,
        probe.accounts_csv_bytes
            + probe.ledger_csv_bytes
            + probe.included_photo_bytes
            + probe.manifest_bytes
            + 8 * 1024 * 1024
    );
    let scan = scan_ledger_package_export_snapshot(&snapshot).unwrap();
    assert_eq!(scan.included_photos, 1);
    assert_eq!(scan.missing_photos, 0);
    assert_eq!(scan.invalid_refs, 0);
    let report =
        run_ledger_package_export(&snapshot, &LedgerPackageExportHooks::default()).unwrap();
    assert_eq!(report.account_rows, 1);
    assert_eq!(report.ledger_rows, 1);
    assert_eq!(report.photos_included, 1);
    assert_eq!(report.photo_bytes, photo.len() as i64);
    assert!(!PathBuf::from(format!("{}.part", out1.display())).exists());

    // 相同快照与 exported_at_ms -> 逐字节一致的确定性 ZIP。
    let snapshot2 =
        build_ledger_package_export_snapshot(&conn, export_opts(&root, &out2, BOOK_ID, i64::MAX))
            .unwrap();
    run_ledger_package_export(&snapshot2, &LedgerPackageExportHooks::default()).unwrap();
    assert_eq!(fs::read(&out1).unwrap(), fs::read(&out2).unwrap());

    // 条目固定顺序、manifest/stats/export_audit、photos.csv 与负载一致。
    let entries = zip_entries(&out1);
    let names: Vec<&str> = entries.iter().map(|(name, _)| name.as_str()).collect();
    let expected_photo_path = format!("photos/r1/1_{photo_sha}.png");
    assert_eq!(
        names,
        vec![
            "manifest.json",
            "accounts.csv",
            "ledger.csv",
            "photos.csv",
            expected_photo_path.as_str(),
        ]
    );
    assert_eq!(zip_entry(&out1, &expected_photo_path), photo);
    let manifest_text = String::from_utf8(zip_entry(&out1, "manifest.json")).unwrap();
    assert!(manifest_text.contains("\"format\":\"rstar-ledger-package-v1\""));
    assert!(manifest_text.contains("\"kind\":\"export\""));
    assert!(manifest_text.contains("\"ledger_format\":\"standard-ledger-v1\""));
    assert!(manifest_text.contains("\"photos_manifest\":\"photos.csv\""));
    assert!(manifest_text.contains("\"account_rows\":1"));
    assert!(manifest_text.contains("\"ledger_rows\":1"));
    assert!(manifest_text.contains("\"photos_included\":1"));
    assert!(manifest_text.contains("\"missing_count\":0"));
    assert!(manifest_text.contains("\"unsupported_count\":0"));
    assert!(!manifest_text.contains("\"conversion\""));
    let photos_text = String::from_utf8(zip_entry(&out1, "photos.csv")).unwrap();
    assert_eq!(
        photos_text,
        format!("数据行号,图片顺序,图片路径,SHA256\n1,1,{expected_photo_path},{photo_sha}\n")
    );
    assert!(zip_entry(&out1, "ledger.csv").starts_with(b"\xef\xbb\xbf"));
    assert!(zip_entry(&out1, "accounts.csv").starts_with(b"\xef\xbb\xbf"));

    // 只读预检与摘要。
    let pre = ledger_package_preflight(&conn, BOOK_ID, &out1, NOW_MS, TZ_CN).unwrap();
    assert_eq!(pre.package_format, "rstar-ledger-package-v1");
    assert!(pre.has_accounts && pre.has_ledger && pre.has_photos);
    assert_eq!(pre.total_photos, 1);
    assert_eq!(pre.total_photo_uncompressed_bytes, photo.len() as i64);
    assert_eq!(
        pre.required_import_bytes,
        i64::try_from(photo.len()).unwrap() + 40 * 1024 * 1024
    );
    assert!(pre.accounts.is_some());
    assert_eq!(pre.ledger.as_ref().unwrap().total, 1);
    assert_eq!(pre.date_only_rows, 0);
    let inspected = inspect_ledger_package(&out1).unwrap();
    assert_eq!(inspected.package_format, "rstar-ledger-package-v1");
    assert_eq!(inspected.account_rows, 1);
    assert_eq!(inspected.ledger_rows, 1);
    assert_eq!(
        inspected.ledger_format.as_deref(),
        Some("standard-ledger-v1")
    );
    assert_eq!(inspected.photos_included, 1);
    assert_eq!(inspected.photo_bytes, photo.len() as i64);

    // 往返导入新库：账户保持、账单导入、照片落位并写 img_json 与批次来源。
    let fresh = seeded_db();
    let target_root = photo_root(dir.path(), "target");
    let report = apply_new(&fresh, &out1, &target_root, 1).unwrap();
    assert_eq!(report.accounts_kept, 1);
    assert_eq!(report.accounts_created, 0);
    let ledger_report = report.ledger_report.as_ref().unwrap();
    assert_eq!(
        (
            ledger_report.total,
            ledger_report.imported,
            ledger_report.skipped
        ),
        (1, 1, 0)
    );
    assert_eq!(report.photos_linked, 1);
    assert_eq!(report.photos_written, 1);
    assert_eq!(report.mode, PhotoImportMode::New);
    let batch_id = ledger_report.batch_id;
    assert!(batch_id > 0);
    let source: String = fresh
        .query_row(
            "SELECT source FROM import_batches WHERE id = ?1",
            [batch_id],
            |row| row.get(0),
        )
        .unwrap();
    assert_eq!(source, "package_csv");
    let img_json: Option<String> = fresh
        .query_row("SELECT img_json FROM details LIMIT 1", [], |row| row.get(0))
        .unwrap();
    assert!(img_json
        .as_deref()
        .unwrap()
        .contains(&format!("book_{BOOK_ID}/import_{photo_sha}.png")));
    let placed = target_root
        .join("gen-test")
        .join("photos")
        .join(format!("book_{BOOK_ID}"))
        .join(format!("import_{photo_sha}.png"));
    assert_eq!(fs::read(&placed).unwrap(), photo);
    assert!(!staging_dir(&target_root, 1).exists());
}

#[test]
fn account_only_package_writes_no_batch_or_fingerprint() {
    let dir = TempDir::new("account-only");
    let conn = seeded_db();
    let accounts = account_csv(
        &[["合成新账户", "储蓄卡", "", "CNY", "88.50", "", "", "", "是"]],
        true,
    );
    let contents =
        "\"accounts_file\":\"accounts.csv\",\"accounts_format\":\"rstar-account-init-v1\"";
    let pkg = write_package(
        dir.path(),
        "accounts-only.zip",
        &[
            ("manifest.json", import_manifest(contents, 1, 0, 0, 0, None)),
            ("accounts.csv", accounts),
        ],
    );
    let root = dir.path().join("photo-root");
    fs::create_dir_all(&root).unwrap();
    let pre = ledger_package_preflight(&conn, BOOK_ID, &pkg, NOW_MS, TZ_CN).unwrap();
    assert!(pre.has_accounts);
    assert!(!pre.has_ledger);
    assert!(!pre.has_photos);
    assert!(pre.ledger.is_none());
    assert_eq!(pre.accounts.as_ref().unwrap().total, 1);

    let report = apply_new(&conn, &pkg, &root, 1).unwrap();
    assert_eq!(report.accounts_created, 1);
    assert_eq!(report.accounts_updated, 0);
    assert_eq!(report.accounts_kept, 0);
    assert!(report.ledger_report.is_none());
    assert_eq!(report.created_accounts, 0);
    assert_eq!(report.photos_linked, 0);
    assert_eq!(report.mode, PhotoImportMode::New);
    assert_eq!(report.affected_rows, 0);
    assert_eq!(report.supplemented_batch_id, 0);
    assert_eq!(report.supplement_id, 0);
    let (kind, opening, balance): (i64, i64, i64) = conn
        .query_row(
            "SELECT type, opening_balance_cents, balance_cents FROM accounts
             WHERE book_id = ?1 AND name = '合成新账户' AND deleted = 0",
            [BOOK_ID],
            |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
        )
        .unwrap();
    assert_eq!((kind, opening, balance), (1, 8_850, 8_850));
    assert_eq!(count(&conn, "details"), 0);
    assert_eq!(count(&conn, "import_batches"), 0);
    let fp_count: i64 = conn
        .query_row(
            "SELECT COUNT(*) FROM configs WHERE key LIKE 'import_fp:%'",
            [],
            |row| row.get(0),
        )
        .unwrap();
    assert_eq!(fp_count, 0);
}

#[test]
fn q3b_import_compat_blank_fields_date_only_and_account_override() {
    let dir = TempDir::new("q3b-import");
    let conn = seeded_db();
    // 仅日期行、缺大类行、缺账户行。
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
    let contents = "\"ledger_file\":\"ledger.csv\",\"ledger_format\":\"standard-ledger-v1\"";
    let conversion = "{\"tool_version\":\"2.0.0\",\"source_kind\":\"generic_csv\",\"source_file_sha256\":\"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef\",\"missing_fields_declared\":[\"category\",\"account_opening\"],\"inferred_count\":0,\"excluded_rows_count\":2}";
    let pkg = write_package(
        dir.path(),
        "compat-ledger.zip",
        &[
            (
                "manifest.json",
                import_manifest(contents, 0, 3, 0, 0, Some(conversion)),
            ),
            ("ledger.csv", ledger),
        ],
    );
    let pre = ledger_package_preflight(&conn, BOOK_ID, &pkg, NOW_MS, TZ_CN).unwrap();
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
    assert_eq!(ledger_pre.invalid_rows, 0);
    assert_eq!(ledger_pre.valid_rows, 1);
    assert_eq!(ledger_pre.needs_mapping_rows, 2);
    let codes = issue_codes(&ledger_pre.issues);
    assert!(!codes.contains("date_invalid"));
    assert!(!codes.contains("group_required"));
    assert!(!codes.contains("account_required"));
    let conv = pre.conversion.as_ref().unwrap();
    assert_eq!(conv.tool_version, "2.0.0");
    assert_eq!(conv.source_kind, "generic_csv");
    assert_eq!(
        conv.missing_fields_declared,
        vec!["category", "account_opening"]
    );
    assert_eq!(conv.excluded_rows_count, 2);

    let root = dir.path().join("root");
    fs::create_dir_all(&root).unwrap();
    // 缺确认 -> blank_field_unresolved 且无写入。
    let plan_missing = plan_for(&pkg, PhotoImportMode::New);
    assert_ledger_err(
        apply_new_with_plan(
            &conn,
            &pkg,
            &root,
            1,
            &plan_missing,
            &LedgerPackageImportHooks::default(),
        ),
        "blank_field_unresolved",
    );
    assert_eq!(count(&conn, "details"), 0);
    assert!(!staging_dir(&root, 1).exists());

    // 补齐确认后单事务导入：无 NULL 外键，仅日期行落本地零点，缺大类新建大类。
    let mut plan = plan_for(&pkg, PhotoImportMode::New);
    plan.blank_field_resolutions = vec![
        LedgerBlankFieldResolution {
            kind: "group".to_string(),
            detail_type: 0,
            action: "create".to_string(),
            existing_id: 0,
            create_name: "合成大类".to_string(),
            create_account_type: 0,
            create_icon: String::new(),
        },
        LedgerBlankFieldResolution {
            kind: "account".to_string(),
            detail_type: 0,
            action: "map_existing".to_string(),
            existing_id: seed::DEFAULT_ACCOUNT_ID,
            create_name: String::new(),
            create_account_type: 0,
            create_icon: String::new(),
        },
    ];
    let report = apply_new_with_plan(
        &conn,
        &pkg,
        &root,
        2,
        &plan,
        &LedgerPackageImportHooks::default(),
    )
    .unwrap();
    assert_eq!(report.created_groups, 1);
    assert_eq!(report.created_accounts, 0);
    assert_eq!(report.ledger_report.as_ref().unwrap().imported, 3);
    assert_eq!(report.affected_rows, 3);
    let null_count: i64 = conn
        .query_row(
            "SELECT COUNT(*) FROM details
             WHERE book_id = ?1 AND (group_id IS NULL OR account_id IS NULL)",
            [BOOK_ID],
            |row| row.get(0),
        )
        .unwrap();
    assert_eq!(null_count, 0);
    let new_group_id: i64 = conn
        .query_row(
            "SELECT id FROM type_groups WHERE book_id = ?1 AND name = '合成大类' AND deleted = 0",
            [BOOK_ID],
            |row| row.get(0),
        )
        .unwrap();
    let (group_id, account_id, time_ms): (i64, i64, i64) = conn
        .query_row(
            "SELECT group_id, account_id, time_ms FROM details WHERE remark = '缺大类'",
            [],
            |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
        )
        .unwrap();
    assert_eq!(group_id, new_group_id);
    assert_eq!(account_id, seed::DEFAULT_ACCOUNT_ID);
    let (date_time_ms, date_account): (i64, i64) = conn
        .query_row(
            "SELECT time_ms, account_id FROM details WHERE remark = '仅日期'",
            [],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .unwrap();
    assert_eq!(date_account, seed::DEFAULT_ACCOUNT_ID);
    // 2026-11-01 00:00:00 UTC+8 -> UTC 前一天 16:00。
    assert_eq!(date_time_ms.rem_euclid(86_400_000), 16 * 3_600_000);
    assert!(time_ms > date_time_ms);

    // 缺类型 accounts.csv：compat 预检给待选列表；缺 override 拒绝；给 override 通过。
    let account_pkg = write_package(
        dir.path(),
        "compat-accounts.zip",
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
                account_csv(&[["合成缺类型", "", "", "CNY", "12.00", "", "", "", "是"]], true),
            ),
        ],
    );
    let pre = ledger_package_preflight(&conn, BOOK_ID, &account_pkg, NOW_MS, TZ_CN).unwrap();
    assert_eq!(pre.missing_account_kinds.len(), 1);
    assert_eq!(pre.missing_account_kinds[0].name, "合成缺类型");
    assert_eq!(pre.missing_account_kinds[0].opening_balance_cents, 1_200);
    assert!(pre.missing_account_kinds[0].include_in_net);

    let root2 = dir.path().join("root2");
    fs::create_dir_all(&root2).unwrap();
    let unresolved = plan_for(&account_pkg, PhotoImportMode::New);
    assert_ledger_err(
        apply_new_with_plan(
            &conn,
            &account_pkg,
            &root2,
            3,
            &unresolved,
            &LedgerPackageImportHooks::default(),
        ),
        "account_kind_unresolved",
    );
    assert_eq!(
        conn.query_row(
            "SELECT COUNT(*) FROM accounts WHERE book_id = ?1 AND name = '合成缺类型'",
            [BOOK_ID],
            |row| row.get::<_, i64>(0)
        )
        .unwrap(),
        0
    );

    let mut with_override = plan_for(&account_pkg, PhotoImportMode::New);
    with_override.account_kind_overrides = vec![LedgerPackageAccountKindOverride {
        name: "合成缺类型".to_string(),
        kind: 1,
    }];
    let report = apply_new_with_plan(
        &conn,
        &account_pkg,
        &root2,
        4,
        &with_override,
        &LedgerPackageImportHooks::default(),
    )
    .unwrap();
    assert_eq!(report.accounts_created, 1);
    assert!(report.ledger_report.is_none());
    let kind: i64 = conn
        .query_row(
            "SELECT type FROM accounts WHERE book_id = ?1 AND name = '合成缺类型' AND deleted = 0",
            [BOOK_ID],
            |row| row.get(0),
        )
        .unwrap();
    assert_eq!(kind, 1);
}

#[test]
fn q3b_export_kind_and_independent_apis_stay_strict() {
    let dir = TempDir::new("q3b-strict");
    let conn = seeded_db();
    let ledger = v1_csv(&[
        v1_row(
            "支出",
            "2026-11-01",
            "餐饮",
            "早餐",
            "10.00",
            "现金",
            "日期",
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
    let contents = "\"ledger_file\":\"ledger.csv\",\"ledger_format\":\"standard-ledger-v1\"";
    let export_pkg = write_package(
        dir.path(),
        "strict-export.zip",
        &[
            ("manifest.json", export_manifest(contents, 0, 3, 0, 0)),
            ("ledger.csv", ledger.clone()),
        ],
    );
    let pre = ledger_package_preflight(&conn, BOOK_ID, &export_pkg, NOW_MS, TZ_CN).unwrap();
    assert_eq!(pre.date_only_rows, 0);
    assert!(pre.blank_field_items.is_empty());
    let ledger_pre = pre.ledger.as_ref().unwrap();
    assert_eq!(ledger_pre.invalid_rows, 3);
    let codes = issue_codes(&ledger_pre.issues);
    assert!(codes.contains("date_invalid"), "codes: {codes:?}");
    assert!(codes.contains("group_required"), "codes: {codes:?}");
    assert!(codes.contains("account_required"), "codes: {codes:?}");

    // 统一包 export 严格拒绝缺类型账户：预检报告无效行，提交返回 account_type_invalid。
    let account_pkg = write_package(
        dir.path(),
        "strict-accounts.zip",
        &[
            (
                "manifest.json",
                export_manifest(
                    "\"accounts_file\":\"accounts.csv\",\"accounts_format\":\"rstar-account-init-v1\"",
                    1,
                    0,
                    0,
                    0,
                ),
            ),
            (
                "accounts.csv",
                account_csv(&[["合成缺类型", "", "", "CNY", "1.00", "", "", "", "是"]], true),
            ),
        ],
    );
    let acc_pre = ledger_package_preflight(&conn, BOOK_ID, &account_pkg, NOW_MS, TZ_CN).unwrap();
    let accounts_pre = acc_pre.accounts.as_ref().unwrap();
    assert_eq!(accounts_pre.invalid_rows, 1);
    assert_eq!(accounts_pre.issues[0].code, "account_type_invalid");
    assert!(acc_pre.missing_account_kinds.is_empty());
    let root = dir.path().join("root");
    fs::create_dir_all(&root).unwrap();
    assert_contains(
        apply_new(&conn, &account_pkg, &root, 1),
        "CSV_ERR:account_type_invalid",
    );
    assert_eq!(
        conn.query_row(
            "SELECT COUNT(*) FROM accounts WHERE book_id = ?1 AND name = '合成缺类型'",
            [BOOK_ID],
            |row| row.get::<_, i64>(0)
        )
        .unwrap(),
        0
    );

    // 独立 import_preflight_path 与标准 CSV 导入固定 compat=false。
    let ledger_path = dir.path().join("strict-ledger.csv");
    fs::write(&ledger_path, &ledger).unwrap();
    let direct = import_preflight_path(&conn, BOOK_ID, &ledger_path, NOW_MS, TZ_CN).unwrap();
    assert_eq!(direct.invalid_rows, 3);
    let direct_codes = issue_codes(&direct.issues);
    assert!(direct_codes.contains("date_invalid"));
    assert!(direct_codes.contains("group_required"));
    assert!(direct_codes.contains("account_required"));
    let direct_import =
        import_book_from_path_with(&conn, BOOK_ID, TZ_CN, &ledger_path, NOW_MS, false).unwrap();
    assert_eq!(direct_import.imported, 0);
    assert_eq!(direct_import.batch_id, 0);
    assert_eq!(count(&conn, "details"), 0);

    // 独立 account_init_preflight 固定 compat=false。
    let accounts_path = dir.path().join("strict-accounts.csv");
    fs::write(
        &accounts_path,
        account_csv(
            &[["合成缺类型", "", "", "CNY", "1.00", "", "", "", "是"]],
            true,
        ),
    )
    .unwrap();
    let direct_acc = account_init_preflight(&conn, BOOK_ID, &accounts_path).unwrap();
    assert_eq!(direct_acc.invalid_rows, 1);
    assert_eq!(direct_acc.issues[0].code, "account_type_invalid");
}

fn insert_n_accounts(conn: &Connection, book_id: i64, n: usize) {
    let tx = conn.unchecked_transaction().unwrap();
    {
        let mut stmt = tx
            .prepare("INSERT INTO accounts(book_id, type, name, currency_id) VALUES (?1, 0, ?2, 0)")
            .unwrap();
        for i in 0..n {
            stmt.execute(rusqlite::params![book_id, format!("合成账户{i:04}")])
                .unwrap();
        }
    }
    tx.commit().unwrap();
}

fn new_book(conn: &Connection, name: &str) -> i64 {
    conn.execute(
        "INSERT INTO books(name, currency_id) VALUES (?1, 0)",
        [name],
    )
    .unwrap();
    conn.last_insert_rowid()
}

#[test]
fn q4a_export_blocks_in_fixed_order_and_creates_zero_files() {
    let dir = TempDir::new("q4a-order");
    let conn = seeded_db();
    let root = dir.path().join("photos");
    fs::create_dir_all(&root).unwrap();
    let out = dir.path().join("blocked.zip");
    let opts = |book_id: i64| export_opts(&root, &out, book_id, i64::MAX);

    // ① 账本不存在。
    assert_ledger_err(
        build_ledger_package_export_snapshot(&conn, opts(9_999)),
        "book_not_found",
    );
    assert!(!out.exists());

    // ⑤ 0 账户且 0 流水。
    let empty_book = new_book(&conn, "合成空账本");
    assert_ledger_err(
        build_ledger_package_export_snapshot(&conn, opts(empty_book)),
        "empty_package",
    );
    assert!(!out.exists());

    // ② 既有 export_preflight 先于限额/空包：明细引用已删账户 -> EXPORT_ERR。
    conn.execute(
        "UPDATE accounts SET deleted = 1 WHERE id = ?1",
        [seed::DEFAULT_ACCOUNT_ID],
    )
    .unwrap();
    DetailRepo::new(&conn)
        .insert(&Detail {
            book_id: BOOK_ID,
            detail_type: detail_type::EXPENSE,
            time_ms: BASE_TIME,
            amount_cents: 1_000,
            account_id: Some(seed::DEFAULT_ACCOUNT_ID),
            ..Default::default()
        })
        .unwrap();
    assert_contains(
        build_ledger_package_export_snapshot(&conn, opts(BOOK_ID)),
        "EXPORT_ERR:export_ref_deleted",
    );
    assert!(!out.exists());

    // ④ 同账户同名与外币账户（裸码，非 LEDGER 前缀）且零文件。
    let dup_book = new_book(&conn, "合成重名账本");
    insert_n_accounts(&conn, dup_book, 1);
    conn.execute(
        "INSERT INTO accounts(book_id, type, name, currency_id) VALUES (?1, 0, '合成账户0000', 0)",
        [dup_book],
    )
    .unwrap();
    let dup_err = err_text(build_ledger_package_export_snapshot(&conn, opts(dup_book)));
    assert!(
        dup_err.contains("account_export_duplicate_name"),
        "{dup_err}"
    );
    assert!(!dup_err.contains(LEDGER_PKG_ERR_PREFIX));
    assert!(!out.exists());

    let fx_book = new_book(&conn, "合成外币账本");
    insert_n_accounts(&conn, fx_book, 1);
    conn.execute(
        "INSERT INTO accounts(book_id, type, name, currency_id) VALUES (?1, 0, '合成外币账户', 1)",
        [fx_book],
    )
    .unwrap();
    let fx_err = err_text(build_ledger_package_export_snapshot(&conn, opts(fx_book)));
    assert!(
        fx_err.contains("account_export_foreign_currency"),
        "{fx_err}"
    );
    assert!(!fx_err.contains(LEDGER_PKG_ERR_PREFIX));
    assert!(!out.exists());

    // ③ 限额先于 ④：2001 账户带重名仍应报 export_limit_exceeded。
    let many_dup_book = new_book(&conn, "合成超限重名账本");
    let tx = conn.unchecked_transaction().unwrap();
    {
        let mut stmt = tx
            .prepare("INSERT INTO accounts(book_id, type, name, currency_id) VALUES (?1, 0, ?2, 0)")
            .unwrap();
        for i in 0..2001 {
            let name = if i == 2000 {
                "合成账户0000".to_string()
            } else {
                format!("合成账户{i:04}")
            };
            stmt.execute(rusqlite::params![many_dup_book, name])
                .unwrap();
        }
    }
    tx.commit().unwrap();
    assert_ledger_err(
        build_ledger_package_export_snapshot(&conn, opts(many_dup_book)),
        "export_limit_exceeded",
    );
    assert!(!out.exists());

    // ③ 账户边界：2000 通过；2001 export_limit_exceeded 且零文件。
    let acc_book = new_book(&conn, "合成账户边界账本");
    for i in 0..2000 {
        conn.execute(
            "INSERT INTO accounts(book_id, type, name, currency_id) VALUES (?1, 0, ?2, 0)",
            rusqlite::params![acc_book, format!("边界账户{i:04}")],
        )
        .unwrap();
    }
    let ok_snapshot = build_ledger_package_export_snapshot(&conn, opts(acc_book)).unwrap();
    assert_eq!(ok_snapshot.account_rows, 2000);
    assert!(ok_snapshot.rows.is_empty());
    assert!(!out.exists());
    conn.execute(
        "INSERT INTO accounts(book_id, type, name, currency_id) VALUES (?1, 0, '边界账户2000', 0)",
        [acc_book],
    )
    .unwrap();
    assert_ledger_err(
        build_ledger_package_export_snapshot(&conn, opts(acc_book)),
        "export_limit_exceeded",
    );
    assert!(!out.exists());

    // ③ 流水边界：50000 通过；50001 export_limit_exceeded 且零文件。
    let conn2 = seeded_db();
    let (g, c): (i64, i64) = conn2
        .query_row(
            "SELECT g.id, c.id FROM type_groups g JOIN categories c ON c.group_id = g.id
             WHERE g.book_id = ?1 AND g.detail_type = ?2 ORDER BY g.id, c.id LIMIT 1",
            rusqlite::params![BOOK_ID, detail_type::EXPENSE],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .unwrap();
    let tx = conn2.unchecked_transaction().unwrap();
    {
        let mut stmt = tx
            .prepare(
                "INSERT INTO details(book_id, detail_type, from_src, time_ms, amount_cents,
                    group_id, category_id, account_id)
                 VALUES (?1, ?2, 0, ?3, 100, ?4, ?5, ?6)",
            )
            .unwrap();
        for i in 0..50_000 {
            stmt.execute(rusqlite::params![
                BOOK_ID,
                detail_type::EXPENSE,
                BASE_TIME + i as i64 * 1000,
                g,
                c,
                seed::DEFAULT_ACCOUNT_ID
            ])
            .unwrap();
        }
    }
    tx.commit().unwrap();
    let big_snapshot = build_ledger_package_export_snapshot(&conn2, opts(BOOK_ID)).unwrap();
    assert_eq!(big_snapshot.rows.len(), 50_000);
    assert!(!out.exists());
    conn2
        .execute(
            "INSERT INTO details(book_id, detail_type, from_src, time_ms, amount_cents,
                group_id, category_id, account_id)
             VALUES (?1, ?2, 0, ?3, 100, ?4, ?5, ?6)",
            rusqlite::params![
                BOOK_ID,
                detail_type::EXPENSE,
                BASE_TIME + 50_000_000,
                g,
                c,
                seed::DEFAULT_ACCOUNT_ID
            ],
        )
        .unwrap();
    assert_ledger_err(
        build_ledger_package_export_snapshot(&conn2, opts(BOOK_ID)),
        "export_limit_exceeded",
    );
    assert!(!out.exists());

    // 只读 probe 同样不创建输出文件，且空间不足写入口零文件。
    let probe_root = photo_root(dir.path(), "probe");
    let probe = ledger_package_export_probe(&conn2, &probe_root, BOOK_ID, TZ_CN, EXPORTED_AT);
    assert_ledger_err(probe, "export_limit_exceeded");
    assert!(!out.exists());
}

#[test]
fn export_insufficient_space_cancel_and_panic_cleanup_part_file() {
    let dir = TempDir::new("export-cleanup");
    let conn = seeded_db();
    let (g, c): (i64, i64) = conn
        .query_row(
            "SELECT g.id, c.id FROM type_groups g JOIN categories c ON c.group_id = g.id
             WHERE g.book_id = ?1 AND g.detail_type = ?2 ORDER BY g.id, c.id LIMIT 1",
            rusqlite::params![BOOK_ID, detail_type::EXPENSE],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .unwrap();
    DetailRepo::new(&conn)
        .insert(&Detail {
            book_id: BOOK_ID,
            detail_type: detail_type::EXPENSE,
            time_ms: BASE_TIME,
            amount_cents: 1_200,
            group_id: Some(g),
            category_id: Some(c),
            account_id: Some(seed::DEFAULT_ACCOUNT_ID),
            ..Default::default()
        })
        .unwrap();
    let root = dir.path().join("photos");
    fs::create_dir_all(&root).unwrap();
    let out = dir.path().join("out.zip");

    // 空间不足零文件。
    let snapshot =
        build_ledger_package_export_snapshot(&conn, export_opts(&root, &out, BOOK_ID, 0)).unwrap();
    assert_ledger_err(
        run_ledger_package_export(&snapshot, &LedgerPackageExportHooks::default()),
        "insufficient_space",
    );
    assert!(!out.exists());
    assert!(!dir.path().join("out.zip.part").exists());

    // enter_finalizing 拒绝 -> canceled 且清理 .part。
    let snapshot =
        build_ledger_package_export_snapshot(&conn, export_opts(&root, &out, BOOK_ID, i64::MAX))
            .unwrap();
    let cancel_finalize = || false;
    let hooks = LedgerPackageExportHooks {
        is_canceled: None,
        on_progress: None,
        enter_finalizing: Some(&cancel_finalize),
    };
    assert_ledger_err(run_ledger_package_export(&snapshot, &hooks), "canceled");
    assert!(!out.exists());
    assert!(!dir.path().join("out.zip.part").exists());

    // 写入期间 panic -> PartFileGuard 清理 .part，不留下最终文件。
    let panic_hook = |_: &rstar_storage::ledger_package_export::LedgerPackageExportProgress| {
        panic!("合成导出 panic")
    };
    let hooks = LedgerPackageExportHooks {
        is_canceled: None,
        on_progress: Some(&panic_hook),
        enter_finalizing: None,
    };
    let result = std::panic::catch_unwind(AssertUnwindSafe(|| {
        run_ledger_package_export(&snapshot, &hooks)
    }));
    assert!(result.is_err());
    assert!(!out.exists());
    assert!(!dir.path().join("out.zip.part").exists());
}

#[test]
fn supplement_ignores_accounts_and_reports_three_stable_errors() {
    let dir = TempDir::new("supplement");
    let ledger = v1_csv(&[v1_row(
        "支出",
        "2026-11-01 08:00:00",
        "餐饮",
        "早餐",
        "10.00",
        "现金",
        "待补图",
    )]);
    let ledger_path = dir.path().join("ledger.csv");
    fs::write(&ledger_path, &ledger).unwrap();
    let conn = seeded_db();
    let report =
        import_book_from_path_with(&conn, BOOK_ID, TZ_CN, &ledger_path, NOW_MS, false).unwrap();
    let batch_id = report.batch_id;
    assert!(batch_id > 0);
    let root = photo_root(dir.path(), "supplement-target");

    // 包内附带新账户文件；补图必须正式忽略，不写账户。
    let extra_accounts = account_csv(
        &[[
            "补图必须忽略账户",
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
    let photo = png(b"supplement-photo");
    let sha = sha256_hex(&photo);
    let rel = format!("photos/r1/1_{sha}.png");
    let contents = "\"accounts_file\":\"accounts.csv\",\"accounts_format\":\"rstar-account-init-v1\",\"ledger_file\":\"ledger.csv\",\"ledger_format\":\"standard-ledger-v1\",\"photos_manifest\":\"photos.csv\"";
    let pkg = write_package(
        dir.path(),
        "supplement.zip",
        &[
            (
                "manifest.json",
                import_manifest(contents, 1, 1, 1, photo.len() as i64, None),
            ),
            ("accounts.csv", extra_accounts),
            ("ledger.csv", ledger.clone()),
            (
                "photos.csv",
                photos_csv(&[(1, 1, rel.clone(), sha.clone())], true),
            ),
            (&rel, photo.clone()),
        ],
    );

    // 预检命中既有批次与无冲突状态。
    let pre = ledger_package_preflight(&conn, BOOK_ID, &pkg, NOW_MS, TZ_CN).unwrap();
    assert_eq!(pre.supplement_target_batch_id, batch_id);
    assert_eq!(pre.supplement_target_row_count, 1);
    assert_eq!(pre.conflict_rows, 0);

    // 错误 1：无既有批次。
    let fresh = seeded_db();
    let root_fresh = photo_root(dir.path(), "fresh");
    let opts_fresh = import_opts(&pkg, &root_fresh, 10);
    let staged =
        stage_ledger_package(&pkg, &opts_fresh, &LedgerPackageImportHooks::default()).unwrap();
    let plan_supp = plan_for(&pkg, PhotoImportMode::SupplementExisting);
    assert_ledger_err(
        apply_staged_ledger_package(
            &fresh,
            BOOK_ID,
            &opts_fresh,
            &plan_supp,
            staged,
            &LedgerPackageImportHooks::default(),
        ),
        "supplement_batch_not_found",
    );
    assert_eq!(count(&fresh, "photo_supplement_ops"), 0);

    // 成功补图：忽略 accounts.csv、写批次补图、挂图与落位文件。
    let opts = import_opts(&pkg, &root, 1);
    let staged = stage_ledger_package(&pkg, &opts, &LedgerPackageImportHooks::default()).unwrap();
    let supplement = apply_staged_ledger_package(
        &conn,
        BOOK_ID,
        &opts,
        &plan_supp,
        staged,
        &LedgerPackageImportHooks::default(),
    )
    .unwrap();
    assert_eq!(supplement.mode, PhotoImportMode::SupplementExisting);
    assert_eq!(supplement.affected_rows, 1);
    assert_eq!(supplement.photos_linked, 1);
    assert_eq!(supplement.photos_written, 1);
    assert_eq!(supplement.supplemented_batch_id, batch_id);
    assert!(supplement.supplement_id > 0);
    assert!(supplement.ledger_report.is_none());
    assert_eq!(supplement.accounts_created, 0);
    assert_eq!(
        conn.query_row(
            "SELECT COUNT(*) FROM accounts WHERE name = '补图必须忽略账户'",
            [],
            r_get_count
        )
        .unwrap(),
        0
    );
    assert_eq!(count(&conn, "import_batches"), 1);
    let img_json: Option<String> = conn
        .query_row(
            "SELECT img_json FROM details WHERE import_batch_id = ?1",
            [batch_id],
            |row| row.get(0),
        )
        .unwrap();
    assert!(img_json
        .as_deref()
        .unwrap()
        .contains(&format!("book_{BOOK_ID}/import_{sha}.png")));
    let placed = root
        .join("gen-test")
        .join("photos")
        .join(format!("book_{BOOK_ID}"))
        .join(format!("import_{sha}.png"));
    assert_eq!(fs::read(&placed).unwrap(), photo);

    // 错误 2：目标批次明细被软删 -> modified。
    let conn2 = seeded_db();
    let report2 =
        import_book_from_path_with(&conn2, BOOK_ID, TZ_CN, &ledger_path, NOW_MS, false).unwrap();
    conn2
        .execute(
            "UPDATE details SET deleted = 1 WHERE import_batch_id = ?1",
            [report2.batch_id],
        )
        .unwrap();
    let root2 = photo_root(dir.path(), "modified");
    let opts2 = import_opts(&pkg, &root2, 2);
    let staged2 = stage_ledger_package(&pkg, &opts2, &LedgerPackageImportHooks::default()).unwrap();
    assert_ledger_err(
        apply_staged_ledger_package(
            &conn2,
            BOOK_ID,
            &opts2,
            &plan_supp,
            staged2,
            &LedgerPackageImportHooks::default(),
        ),
        "supplement_batch_modified",
    );
    assert_eq!(count(&conn2, "photo_supplement_ops"), 0);

    // 错误 3：目标批次已有有效图片 -> target_has_photos。
    let conn3 = seeded_db();
    let report3 =
        import_book_from_path_with(&conn3, BOOK_ID, TZ_CN, &ledger_path, NOW_MS, false).unwrap();
    conn3
        .execute(
            "UPDATE details SET img_json = ?1 WHERE import_batch_id = ?2",
            rusqlite::params![r#"{"s":["book_1/existing.png"]}"#, report3.batch_id],
        )
        .unwrap();
    let pre3 = ledger_package_preflight(&conn3, BOOK_ID, &pkg, NOW_MS, TZ_CN).unwrap();
    assert_eq!(pre3.conflict_rows, 1);
    let root3 = photo_root(dir.path(), "has-photos");
    let opts3 = import_opts(&pkg, &root3, 3);
    let staged3 = stage_ledger_package(&pkg, &opts3, &LedgerPackageImportHooks::default()).unwrap();
    assert_ledger_err(
        apply_staged_ledger_package(
            &conn3,
            BOOK_ID,
            &opts3,
            &plan_supp,
            staged3,
            &LedgerPackageImportHooks::default(),
        ),
        "supplement_target_has_photos",
    );
    assert_eq!(count(&conn3, "photo_supplement_ops"), 0);
}

fn r_get_count(row: &rusqlite::Row<'_>) -> rusqlite::Result<i64> {
    row.get(0)
}

#[test]
fn accounts_and_photos_accept_utf8_bom_and_stale_or_cancel_cleanup() {
    let dir = TempDir::new("bom-stale");
    let conn = seeded_db();
    let account_bytes = account_csv(
        &[["合成BOM账户", "现金", "", "CNY", "5.00", "", "", "", "是"]],
        true,
    );
    let ledger = v1_csv(&[v1_row(
        "支出",
        "2026-11-01 08:00:00",
        "餐饮",
        "早餐",
        "10.00",
        "合成BOM账户",
        "BOM测试",
    )]);
    let photo = png(b"bom-photo");
    let sha = sha256_hex(&photo);
    let rel = format!("photos/r1/1_{sha}.png");
    let contents = "\"accounts_file\":\"accounts.csv\",\"accounts_format\":\"rstar-account-init-v1\",\"ledger_file\":\"ledger.csv\",\"ledger_format\":\"standard-ledger-v1\",\"photos_manifest\":\"photos.csv\"";
    let pkg = write_package(
        dir.path(),
        "bom.zip",
        &[
            (
                "manifest.json",
                import_manifest(contents, 1, 1, 1, photo.len() as i64, None),
            ),
            ("accounts.csv", account_bytes.clone()),
            ("ledger.csv", ledger.clone()),
            (
                "photos.csv",
                photos_csv(&[(1, 1, rel.clone(), sha.clone())], true),
            ),
            (&rel, photo.clone()),
        ],
    );
    // 独立账户初始化同样容忍无 BOM 与有 BOM。
    let no_bom_path = dir.path().join("accounts-no-bom.csv");
    fs::write(
        &no_bom_path,
        account_csv(
            &[["合成BOM账户", "现金", "", "CNY", "5.00", "", "", "", "是"]],
            false,
        ),
    )
    .unwrap();
    assert_eq!(
        account_init_preflight(&conn, BOOK_ID, &no_bom_path)
            .unwrap()
            .total,
        1
    );
    let bom_path = dir.path().join("accounts-bom.csv");
    fs::write(&bom_path, &account_bytes).unwrap();
    assert_eq!(
        account_init_preflight(&conn, BOOK_ID, &bom_path)
            .unwrap()
            .total,
        1
    );

    let inspected = inspect_ledger_package(&pkg).unwrap();
    assert_eq!(inspected.account_rows, 1);
    assert_eq!(inspected.ledger_rows, 1);
    assert_eq!(inspected.photos_included, 1);

    // 编译期 TOCTOU：stage 后修改 ZIP -> preflight_stale、零写入、staging 清理。
    let root = photo_root(dir.path(), "stale");
    let opts = import_opts(&pkg, &root, 1);
    let staged = stage_ledger_package(&pkg, &opts, &LedgerPackageImportHooks::default()).unwrap();
    let plan = plan_for(&pkg, PhotoImportMode::New);
    let mut bytes = fs::read(&pkg).unwrap();
    bytes.push(0);
    fs::write(&pkg, &bytes).unwrap();
    assert_ledger_err(
        apply_staged_ledger_package(
            &conn,
            BOOK_ID,
            &opts,
            &plan,
            staged,
            &LedgerPackageImportHooks::default(),
        ),
        "preflight_stale",
    );
    assert_eq!(count(&conn, "details"), 0);
    assert_eq!(count(&conn, "import_batches"), 0);
    assert!(!staging_dir(&root, 1).exists());
    let acc_count: i64 = conn
        .query_row(
            "SELECT COUNT(*) FROM accounts WHERE name = '合成BOM账户'",
            [],
            |row| row.get(0),
        )
        .unwrap();
    assert_eq!(acc_count, 0);

    // 重建有效包以测试 staging 取消清理与提交期回滚/panic 清理。
    let pkg = write_package(
        dir.path(),
        "bom2.zip",
        &[
            (
                "manifest.json",
                import_manifest(contents, 1, 1, 1, photo.len() as i64, None),
            ),
            ("accounts.csv", account_bytes.clone()),
            ("ledger.csv", ledger.clone()),
            (
                "photos.csv",
                photos_csv(&[(1, 1, rel.clone(), sha.clone())], true),
            ),
            (&rel, photo.clone()),
        ],
    );
    // staging 取消。
    let root_cancel_stage = photo_root(dir.path(), "cancel-stage");
    let cancel = || true;
    let hooks = LedgerPackageImportHooks {
        is_canceled: Some(&cancel),
        on_progress: None,
        on_photo_placed: None,
    };
    let opts_cancel = import_opts(&pkg, &root_cancel_stage, 2);
    assert_ledger_err(stage_ledger_package(&pkg, &opts_cancel, &hooks), "canceled");
    assert!(!staging_dir(&root_cancel_stage, 2).exists());

    // 提交期取消（照片已落位后取消）-> 事务回滚、新落位文件与 staging 清理。
    let root_rollback = photo_root(dir.path(), "rollback");
    let opts_rollback = import_opts(&pkg, &root_rollback, 3);
    let staged =
        stage_ledger_package(&pkg, &opts_rollback, &LedgerPackageImportHooks::default()).unwrap();
    let cancel_flag = AtomicBool::new(false);
    let is_canceled = || cancel_flag.load(Ordering::SeqCst);
    let on_placed = || cancel_flag.store(true, Ordering::SeqCst);
    let hooks = LedgerPackageImportHooks {
        is_canceled: Some(&is_canceled),
        on_progress: None,
        on_photo_placed: Some(&on_placed),
    };
    let plan = plan_for(&pkg, PhotoImportMode::New);
    assert_ledger_err(
        apply_staged_ledger_package(&conn, BOOK_ID, &opts_rollback, &plan, staged, &hooks),
        "canceled",
    );
    assert_eq!(count(&conn, "details"), 0);
    assert_eq!(count(&conn, "import_batches"), 0);
    assert_eq!(count(&conn, "accounts"), 1);
    let placed_rollback = root_rollback
        .join("gen-test")
        .join("photos")
        .join(format!("book_{BOOK_ID}"))
        .join(format!("import_{sha}.png"));
    assert!(!placed_rollback.exists());
    assert!(!staging_dir(&root_rollback, 3).exists());

    // 提交期 panic（照片落位后）-> Drop 清理 staging、落位文件与事务。
    let root_panic = photo_root(dir.path(), "panic");
    let opts_panic = import_opts(&pkg, &root_panic, 4);
    let staged =
        stage_ledger_package(&pkg, &opts_panic, &LedgerPackageImportHooks::default()).unwrap();
    let panic_hook = || panic!("合成落位 panic");
    let hooks = LedgerPackageImportHooks {
        is_canceled: None,
        on_progress: None,
        on_photo_placed: Some(&panic_hook),
    };
    let plan = plan_for(&pkg, PhotoImportMode::New);
    let result = std::panic::catch_unwind(AssertUnwindSafe(|| {
        apply_staged_ledger_package(&conn, BOOK_ID, &opts_panic, &plan, staged, &hooks)
    }));
    assert!(result.is_err());
    assert_eq!(count(&conn, "details"), 0);
    assert_eq!(count(&conn, "import_batches"), 0);
    assert_eq!(count(&conn, "accounts"), 1);
    let placed_panic = root_panic
        .join("gen-test")
        .join("photos")
        .join(format!("book_{BOOK_ID}"))
        .join(format!("import_{sha}.png"));
    assert!(!placed_panic.exists());
    assert!(!staging_dir(&root_panic, 4).exists());
}

#[test]
fn legacy_photo_package_keeps_photo_prefix_and_reports_via_unified_api() {
    let dir = TempDir::new("legacy");
    let conn = seeded_db();
    let (g, c): (i64, i64) = conn
        .query_row(
            "SELECT g.id, c.id FROM type_groups g JOIN categories c ON c.group_id = g.id
             WHERE g.book_id = ?1 AND g.detail_type = ?2 ORDER BY g.id, c.id LIMIT 1",
            rusqlite::params![BOOK_ID, detail_type::EXPENSE],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .unwrap();
    let photo = png(b"legacy-photo");
    DetailRepo::new(&conn)
        .insert(&Detail {
            book_id: BOOK_ID,
            detail_type: detail_type::EXPENSE,
            time_ms: BASE_TIME,
            amount_cents: 2_000,
            group_id: Some(g),
            category_id: Some(c),
            account_id: Some(seed::DEFAULT_ACCOUNT_ID),
            remark: Some("历史包".into()),
            img_json: Some(r#"{"s":["book_1/legacy.png"]}"#.into()),
            ..Default::default()
        })
        .unwrap();
    let root = photo_root(dir.path(), "legacy-export");
    write_photo(&root, "book_1/legacy.png", &photo);
    let out = dir.path().join("legacy.zip");
    let legacy_opts = PhotoExportOptions {
        book_id: BOOK_ID,
        utc_offset_ms: TZ_CN,
        exported_at_ms: EXPORTED_AT,
        photo_root: root.clone(),
        out_path: out.clone(),
        available_bytes: i64::MAX,
    };
    let snapshot = build_photo_export_snapshot(&conn, legacy_opts).unwrap();
    run_photo_export(&snapshot, &PhotoExportHooks::default()).unwrap();
    assert!(zip_entry(&out, "export-manifest.json").starts_with(b"{"));

    let inspected = inspect_ledger_package(&out).unwrap();
    assert_eq!(inspected.package_format, "photo-package-v1");
    assert_eq!(
        inspected.ledger_format.as_deref(),
        Some("standard-ledger-v1")
    );
    assert_eq!(inspected.account_rows, 0);
    assert_eq!(inspected.ledger_rows, 1);
    assert_eq!(inspected.photos_included, 1);
    let pre = ledger_package_preflight(&conn, BOOK_ID, &out, NOW_MS, TZ_CN).unwrap();
    assert_eq!(pre.package_format, "photo-package-v1");
    assert!(!pre.has_accounts);
    assert!(pre.has_ledger);
    assert!(pre.ledger.is_some());
    assert!(pre.accounts.is_none());

    // 历史包错误保持 PHOTO_PKG_ERR 前缀。
    let manifest_bytes = zip_entry(&out, "export-manifest.json");
    let text = String::from_utf8(manifest_bytes).unwrap();
    let mutated = text.replace("\"photo-package-v1\"", "\"photo-package-v2\"");
    assert_ne!(mutated, text);
    let bad = dir.path().join("legacy-bad.zip");
    let mut entries = zip_entries(&out);
    for (name, data) in entries.iter_mut() {
        if name == "export-manifest.json" {
            *data = mutated.as_bytes().to_vec();
        }
    }
    write_zip(&bad, &entries);
    let bad_err = err_text(inspect_ledger_package(&bad));
    assert!(bad_err.contains("PHOTO_PKG_ERR:"), "{bad_err}");
    assert!(!bad_err.contains(LEDGER_PKG_ERR_PREFIX), "{bad_err}");

    // 统一入口可代理导入历史包。
    let fresh = seeded_db();
    let target_root = dir.path().join("legacy-target");
    fs::create_dir_all(&target_root).unwrap();
    let report = apply_new(&fresh, &out, &target_root, 1).unwrap();
    assert_eq!(report.ledger_report.as_ref().unwrap().imported, 1);
    assert_eq!(report.photos_linked, 1);
    assert_eq!(count(&fresh, "import_batches"), 1);
    let source: String = fresh
        .query_row("SELECT source FROM import_batches LIMIT 1", [], |row| {
            row.get(0)
        })
        .unwrap();
    assert_eq!(source, "photo_csv");
    // 统一入口对历史包错误仍透传 PHOTO_PKG_ERR。
    let target_root_bad = dir.path().join("legacy-target-bad");
    fs::create_dir_all(&target_root_bad).unwrap();
    assert_contains(
        apply_new(&fresh, &bad, &target_root_bad, 2),
        "PHOTO_PKG_ERR:",
    );
}
