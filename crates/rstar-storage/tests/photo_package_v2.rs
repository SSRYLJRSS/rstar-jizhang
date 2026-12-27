//! photo-package-v2 导出/导入/替换/补图/拒绝与预检回归（全部合成数据）。

#![allow(clippy::unwrap_used, clippy::expect_used)]

use std::fs::{self, File};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};

use rstar_core::{detail_type, source};
use rstar_storage::csvio::{import_book_from_path_with, HEADER};
use rstar_storage::photo_export_package::{
    build_photo_export_snapshot, photo_export_probe, run_photo_export, scan_photo_export_snapshot,
    PhotoExportHooks, PhotoExportOptions,
};
use rstar_storage::photo_package::{
    apply_staged_photo_package, inspect_photo_package, preinspect_photo_package,
    probe_photo_package, probe_preinspection_summary, stage_photo_package, PhotoImportHooks,
    PhotoImportMode, PhotoImportOptions,
};
use rstar_storage::repo::{Detail, DetailRepo};
use rstar_storage::{open_memory, seed, StorageError};
use rusqlite::Connection;
use sha2::{Digest, Sha256};
use zip::write::SimpleFileOptions;
use zip::{CompressionMethod, ZipWriter};

const BOOK_ID: i64 = 1;
const TZ_CN: i64 = 8 * 3_600_000;
const EXPORTED_AT: i64 = 1_766_300_000_000;
const BASE_TIME: i64 = 1_786_761_000_000;

static SEQ: AtomicUsize = AtomicUsize::new(0);

type DbDetailRow = (i64, i32, i32, Option<String>, Option<i64>, Option<i64>);

struct TempDir {
    path: PathBuf,
}

impl TempDir {
    fn new(tag: &str) -> Self {
        let path = std::env::temp_dir().join(format!(
            "rstar-photo-v2-{tag}-{}-{}",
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

fn first_category(conn: &Connection, dtype: i32) -> (i64, i64) {
    conn.query_row(
        "SELECT g.id, c.id
         FROM type_groups g JOIN categories c ON c.group_id = g.id
         WHERE g.book_id = ?1 AND g.detail_type = ?2
         ORDER BY g.id, c.id LIMIT 1",
        rusqlite::params![BOOK_ID, dtype],
        |row| Ok((row.get(0)?, row.get(1)?)),
    )
    .unwrap()
}

fn jpeg(tag: &[u8]) -> Vec<u8> {
    let mut out = vec![0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10];
    out.extend_from_slice(b"JFIF\0\x01");
    out.extend_from_slice(tag);
    out
}

fn png(tag: &[u8]) -> Vec<u8> {
    let mut out = vec![0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];
    out.extend_from_slice(tag);
    out
}

fn sha256_hex(bytes: &[u8]) -> String {
    format!("{:x}", Sha256::digest(bytes))
}

fn photo_root(base: &Path) -> PathBuf {
    let root = base.join("rstar-photos");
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

fn export_options(photo_root: &Path, out_path: &Path, exported_at_ms: i64) -> PhotoExportOptions {
    PhotoExportOptions {
        book_id: BOOK_ID,
        utc_offset_ms: TZ_CN,
        exported_at_ms,
        photo_root: photo_root.to_path_buf(),
        out_path: out_path.to_path_buf(),
        available_bytes: i64::MAX,
    }
}

fn import_options(
    package: &Path,
    photo_root: &Path,
    mode: PhotoImportMode,
    session_id: i64,
) -> PhotoImportOptions {
    fs::create_dir_all(photo_root).unwrap();
    PhotoImportOptions {
        source_file_name: package
            .file_name()
            .unwrap_or_default()
            .to_string_lossy()
            .into_owned(),
        photo_root: photo_root.to_path_buf(),
        session_id,
        now_ms: BASE_TIME + 500_000,
        utc_offset_ms: TZ_CN,
        allow_duplicate: false,
        mode,
        available_bytes: i64::MAX,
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

fn rewrite_zip_entry(src: &Path, dst: &Path, replace_name: &str, replacement: &[u8]) {
    let mut writer = ZipWriter::new(File::create(dst).unwrap());
    for (name, data) in zip_entries(src) {
        let data = if name == replace_name {
            replacement.to_vec()
        } else {
            data
        };
        writer
            .start_file(
                name,
                SimpleFileOptions::default().compression_method(CompressionMethod::Deflated),
            )
            .unwrap();
        writer.write_all(&data).unwrap();
    }
    writer.finish().unwrap();
}

fn assert_err_contains<T>(result: Result<T, StorageError>, needle: &str) {
    let error = match result {
        Ok(_) => panic!("expected storage error containing {needle:?}"),
        Err(error) => error,
    };
    let message = error.to_string();
    assert!(
        message.contains(needle),
        "expected error containing {needle:?}, got {message:?}"
    );
}

struct V2Fixture {
    pkg: PathBuf,
    p1: Vec<u8>,
    p2: Vec<u8>,
}

/// 构造含 3 条 v2 行的账本：普通(行1，挂 p1) / 退款子单(行2，img_json 必须被忽略) / 普通(行3，挂 p2)。
fn seed_v2_source(dir: &TempDir) -> V2Fixture {
    let conn = seeded_db();
    let (g, c) = first_category(&conn, detail_type::EXPENSE);
    let repo = DetailRepo::new(&conn);
    let parent_id = repo
        .insert(&Detail {
            book_id: BOOK_ID,
            detail_type: detail_type::EXPENSE,
            from_src: 0,
            time_ms: BASE_TIME,
            amount_cents: 10_000,
            group_id: Some(g),
            category_id: Some(c),
            account_id: Some(seed::DEFAULT_ACCOUNT_ID),
            remark: Some("合成父单".into()),
            img_json: Some(r#"{"s":["book_1/p1.jpg"]}"#.into()),
            refund_amount_cents: Some(1_000),
            ..Default::default()
        })
        .unwrap();
    repo.insert(&Detail {
        book_id: BOOK_ID,
        detail_type: detail_type::SYSTEM,
        from_src: source::REFUND,
        time_ms: BASE_TIME + 1_000,
        amount_cents: 1_000,
        account_id: Some(seed::DEFAULT_ACCOUNT_ID),
        refund_parent_id: Some(parent_id),
        img_json: Some(r#"{"s":["book_1/refund-must-ignore.jpg"]}"#.into()),
        ..Default::default()
    })
    .unwrap();
    repo.insert(&Detail {
        book_id: BOOK_ID,
        detail_type: detail_type::EXPENSE,
        from_src: 0,
        time_ms: BASE_TIME + 2_000,
        amount_cents: 2_000,
        group_id: Some(g),
        category_id: Some(c),
        account_id: Some(seed::DEFAULT_ACCOUNT_ID),
        remark: Some("合成第二单".into()),
        img_json: Some(r#"{"s":["book_1/p2.png"]}"#.into()),
        fee_included: true,
        ..Default::default()
    })
    .unwrap();
    let p1 = jpeg(b"v2-photo-one");
    let p2 = png(b"v2-photo-two");
    let source_root = photo_root(dir.path());
    write_photo(&source_root, "book_1/p1.jpg", &p1);
    write_photo(&source_root, "book_1/p2.png", &p2);
    let pkg = dir.path().join("v2-export.zip");
    let snapshot =
        build_photo_export_snapshot(&conn, export_options(&source_root, &pkg, EXPORTED_AT))
            .unwrap();
    run_photo_export(&snapshot, &PhotoExportHooks::default()).unwrap();
    V2Fixture { pkg, p1, p2 }
}

#[test]
fn v2_export_roundtrip_manifest_rows_and_refund_photo_ignored() {
    let dir = TempDir::new("roundtrip");
    let fixture = seed_v2_source(&dir);
    let entries = zip_entries(&fixture.pkg);
    let ledger = zip_entry(&fixture.pkg, "ledger.csv");
    assert!(ledger.starts_with(b"\xef\xbb\xbf#rstar-standard-ledger-v2\r\n"));
    let ledger_text = String::from_utf8(ledger.clone()).unwrap();
    assert!(ledger_text.contains(",行角色,行键,父行键,"));
    let manifest_text = String::from_utf8(zip_entry(&fixture.pkg, "export-manifest.json")).unwrap();
    assert!(manifest_text.contains("\"format\":\"photo-package-v2\""));
    assert!(manifest_text.contains("\"ledger_rows\":3"));
    assert!(manifest_text.contains("\"photos_included\":2"));
    let photos_csv = String::from_utf8(zip_entry(&fixture.pkg, "photos.csv")).unwrap();
    let rows: Vec<&str> = photos_csv.lines().skip(1).collect();
    assert_eq!(rows.len(), 2);
    assert!(rows[0].starts_with(&format!("1,1,photos/r1/1_{}.jpg,", sha256_hex(&fixture.p1))));
    assert!(rows[1].starts_with(&format!("3,1,photos/r3/1_{}.png,", sha256_hex(&fixture.p2))));
    assert!(!photos_csv.contains("refund-must-ignore"));
    assert!(!manifest_text.contains("refund-must-ignore"));
    assert!(entries
        .iter()
        .any(|(name, data)| name.starts_with("photos/r1/") && data == &fixture.p1));
    assert!(entries
        .iter()
        .any(|(name, data)| name.starts_with("photos/r3/") && data == &fixture.p2));

    let fresh = seeded_db();
    let target_root = dir.path().join("target-photos");
    let opts = import_options(&fixture.pkg, &target_root, PhotoImportMode::New, 1);
    let staged = stage_photo_package(&fixture.pkg, &opts, &PhotoImportHooks::default()).unwrap();
    let report =
        apply_staged_photo_package(&fresh, BOOK_ID, &opts, staged, &PhotoImportHooks::default())
            .unwrap();
    assert_eq!((report.total, report.imported, report.skipped), (3, 3, 0));
    assert_eq!(report.photos_linked, 2);
    assert_eq!(report.photos_written, 2);
    assert!(report.batch_id > 0);

    let rows_db: Vec<DbDetailRow> = {
        let mut stmt = fresh
            .prepare(
                "SELECT id, detail_type, from_src, img_json, import_batch_id, refund_parent_id
                 FROM details WHERE book_id = ?1 ORDER BY time_ms ASC, id ASC",
            )
            .unwrap();
        stmt.query_map([BOOK_ID], |row| {
            Ok((
                row.get(0)?,
                row.get(1)?,
                row.get(2)?,
                row.get(3)?,
                row.get(4)?,
                row.get(5)?,
            ))
        })
        .unwrap()
        .map(|row| row.unwrap())
        .collect()
    };
    assert_eq!(rows_db.len(), 3);
    assert_eq!(rows_db[0].1, detail_type::EXPENSE);
    assert_eq!(rows_db[0].2, 4);
    assert!(rows_db[0]
        .3
        .as_deref()
        .is_some_and(|json| json.contains(&sha256_hex(&fixture.p1))));
    assert_eq!(rows_db[1].1, detail_type::SYSTEM);
    assert_eq!(rows_db[1].2, 5);
    assert_eq!(rows_db[1].3, None);
    assert_eq!(rows_db[1].5, Some(rows_db[0].0));
    assert_eq!(rows_db[2].1, detail_type::EXPENSE);
    assert_eq!(rows_db[2].2, 4);
    assert!(rows_db[2]
        .3
        .as_deref()
        .is_some_and(|json| json.contains(&sha256_hex(&fixture.p2))));
    assert!(rows_db.iter().all(|row| row.4 == Some(report.batch_id)));
    let source: String = fresh
        .query_row(
            "SELECT source FROM import_batches WHERE id = ?1",
            [report.batch_id],
            |row| row.get(0),
        )
        .unwrap();
    assert_eq!(source, "photo_csv");
}

#[test]
fn v2_rejects_refund_photo_mapping_and_bad_manifest_or_version_with_zero_writes() {
    let dir = TempDir::new("reject");
    let fixture = seed_v2_source(&dir);
    // 仅保留退款行2映射（使用包内已有照片路径，确保报错是行号而非路径/缺图）。
    let sha2 = sha256_hex(&fixture.p2);
    let mut entries: Vec<(String, Vec<u8>)> = zip_entries(&fixture.pkg)
        .into_iter()
        .filter(|(name, _)| !name.starts_with("photos/r1/"))
        .collect();
    for (name, data) in entries.iter_mut() {
        if name == "photos.csv" {
            *data =
                format!("数据行号,图片顺序,图片路径,SHA256\n2,1,photos/r3/1_{sha2}.png,{sha2}\n")
                    .into_bytes();
        }
    }
    let bad_map = dir.path().join("bad-map.zip");
    write_zip(&bad_map, &entries);
    let conn = seeded_db();
    let target_root = dir.path().join("reject-photos");
    let opts = import_options(&bad_map, &target_root, PhotoImportMode::New, 1);
    assert_err_contains(
        stage_photo_package(&bad_map, &opts, &PhotoImportHooks::default()),
        "PHOTO_PKG_ERR:photo_row_not_allowed",
    );
    assert_eq!(
        conn.query_row("SELECT COUNT(*) FROM details", [], |r| r.get::<_, i64>(0))
            .unwrap(),
        0
    );

    // manifest format 不匹配。
    let manifest = String::from_utf8(zip_entry(&fixture.pkg, "export-manifest.json")).unwrap();
    let bad_manifest = dir.path().join("bad-manifest.zip");
    rewrite_zip_entry(
        &fixture.pkg,
        &bad_manifest,
        "export-manifest.json",
        manifest
            .replace("\"photo-package-v2\"", "\"photo-package-v1\"")
            .as_bytes(),
    );
    let opts = import_options(&bad_manifest, &target_root, PhotoImportMode::New, 2);
    assert_err_contains(
        stage_photo_package(&bad_manifest, &opts, &PhotoImportHooks::default()),
        "PHOTO_PKG_ERR:invalid_export_manifest",
    );

    // manifest 跳过项 data_row 指向退款行。
    let bad_skip = manifest
        .replace(
            "\"missing_count\":0,\"unsupported_count\":0,\"missing_photos\":[]",
            "\"missing_count\":1,\"unsupported_count\":0,\"missing_photos\":[{\"data_row\":2,\"source_order\":1,\"source_index\":null,\"detail_id\":1,\"source_batch_id\":0,\"key\":\"book_1/x.jpg\",\"reason\":\"missing_file\"}]",
        );
    assert!(bad_skip.contains("\"missing_count\":1"));
    let bad_skip_path = dir.path().join("bad-skip.zip");
    rewrite_zip_entry(
        &fixture.pkg,
        &bad_skip_path,
        "export-manifest.json",
        bad_skip.as_bytes(),
    );
    let opts = import_options(&bad_skip_path, &target_root, PhotoImportMode::New, 3);
    assert_err_contains(
        stage_photo_package(&bad_skip_path, &opts, &PhotoImportHooks::default()),
        "PHOTO_PKG_ERR:photo_row_not_allowed",
    );

    // 未知更新版本标记。
    let ledger = String::from_utf8(zip_entry(&fixture.pkg, "ledger.csv")).unwrap();
    let unknown = dir.path().join("unknown-version.zip");
    rewrite_zip_entry(
        &fixture.pkg,
        &unknown,
        "ledger.csv",
        ledger
            .replace("#rstar-standard-ledger-v2", "#rstar-standard-ledger-v3")
            .as_bytes(),
    );
    let opts = import_options(&unknown, &target_root, PhotoImportMode::New, 4);
    assert_err_contains(
        stage_photo_package(&unknown, &opts, &PhotoImportHooks::default()),
        "CSV_ERR:standard_ledger_version_unsupported",
    );
    assert_eq!(
        conn.query_row("SELECT COUNT(*) FROM details", [], |r| r.get::<_, i64>(0))
            .unwrap(),
        0
    );
    assert_eq!(
        conn.query_row("SELECT COUNT(*) FROM import_batches", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        0
    );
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

#[test]
fn v2_supplement_maps_ordinary_rows_and_ignores_refund_rows() {
    let dir = TempDir::new("supplement");
    let fixture = seed_v2_source(&dir);
    // 导出包内 ledger 字节与标准 v2 CSV 导入完全一致。
    let ledger_bytes = zip_entry(&fixture.pkg, "ledger.csv");
    let ledger_path = dir.path().join("ledger-for-import.csv");
    fs::write(&ledger_path, &ledger_bytes).unwrap();

    let conn = seeded_db();
    let report =
        import_book_from_path_with(&conn, BOOK_ID, TZ_CN, &ledger_path, BASE_TIME, false).unwrap();
    assert_eq!(report.imported, 3);
    let batch_id = report.batch_id;
    assert_eq!(
        conn.query_row(
            "SELECT COUNT(*) FROM details WHERE import_batch_id = ?1",
            [batch_id],
            |r| r.get::<_, i64>(0)
        )
        .unwrap(),
        3
    );

    // 预检：目标批次无图。
    let probe = probe_photo_package(&conn, BOOK_ID, &fixture.pkg).unwrap();
    assert_eq!(probe.supplement_target_batch_id, batch_id);
    assert_eq!(probe.conflict_rows, 0);
    let pre = preinspect_photo_package(&fixture.pkg).unwrap();
    let pre_probe = probe_preinspection_summary(&conn, BOOK_ID, &pre).unwrap();
    assert_eq!(pre_probe.supplement_target_batch_id, batch_id);
    assert_eq!(pre_probe.conflict_rows, 0);

    let target_root = dir.path().join("supplement-photos");
    let opts = import_options(
        &fixture.pkg,
        &target_root,
        PhotoImportMode::SupplementExisting,
        1,
    );
    let staged = stage_photo_package(&fixture.pkg, &opts, &PhotoImportHooks::default()).unwrap();
    let supplement =
        apply_staged_photo_package(&conn, BOOK_ID, &opts, staged, &PhotoImportHooks::default())
            .unwrap();
    assert_eq!(supplement.mode, PhotoImportMode::SupplementExisting);
    assert_eq!(supplement.affected_rows, 2);
    assert_eq!(supplement.supplemented_batch_id, batch_id);
    assert!(supplement.supplement_id > 0);
    assert_eq!(
        conn.query_row("SELECT COUNT(*) FROM details", [], |r| r.get::<_, i64>(0))
            .unwrap(),
        3
    );
    assert_eq!(
        conn.query_row("SELECT COUNT(*) FROM import_batches", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        1
    );
    let images: Vec<(i32, Option<String>)> = {
        let mut stmt = conn
            .prepare("SELECT from_src, img_json FROM details ORDER BY id ASC")
            .unwrap();
        stmt.query_map([], |row| Ok((row.get(0)?, row.get(1)?)))
            .unwrap()
            .map(|r| r.unwrap())
            .collect()
    };
    assert_eq!(images.len(), 3);
    assert_eq!(images[0].0, 4);
    assert!(images[0]
        .1
        .as_deref()
        .is_some_and(|json| json.contains(&sha256_hex(&fixture.p1))));
    assert_eq!(images[1].0, 4);
    assert!(images[1]
        .1
        .as_deref()
        .is_some_and(|json| json.contains(&sha256_hex(&fixture.p2))));
    assert_eq!(images[2].0, 5);
    assert_eq!(images[2].1, None);

    // 补图后冲突预检按 v2 数据行号报告（1、3），不含退款行 2。
    let probe_after = probe_photo_package(&conn, BOOK_ID, &fixture.pkg).unwrap();
    assert_eq!(probe_after.conflict_rows, 2);
    let reported: Vec<i64> = probe_after
        .conflict_items
        .iter()
        .map(|item| item.data_row)
        .collect();
    assert_eq!(reported, vec![1, 3]);
    let pre_probe_after = probe_preinspection_summary(&conn, BOOK_ID, &pre).unwrap();
    let pre_reported: Vec<i64> = pre_probe_after
        .conflict_items
        .iter()
        .map(|item| item.data_row)
        .collect();
    assert_eq!(pre_reported, vec![1, 3]);

    // 再补图被冲突拒绝且零变更。
    let opts2 = import_options(
        &fixture.pkg,
        &target_root,
        PhotoImportMode::SupplementExisting,
        2,
    );
    let staged2 = stage_photo_package(&fixture.pkg, &opts2, &PhotoImportHooks::default()).unwrap();
    assert_err_contains(
        apply_staged_photo_package(
            &conn,
            BOOK_ID,
            &opts2,
            staged2,
            &PhotoImportHooks::default(),
        ),
        "PHOTO_PKG_ERR:supplement_target_has_photos",
    );
}

#[test]
fn v2_inspect_reports_version_and_empty_export_behavior() {
    let dir = TempDir::new("probe");
    let fixture = seed_v2_source(&dir);
    let inspected = inspect_photo_package(&fixture.pkg).unwrap();
    assert_eq!(
        inspected.ledger_version,
        rstar_storage::tabular_v2::LedgerVersion::V2
    );
    let pre = preinspect_photo_package(&fixture.pkg).unwrap();
    assert_eq!(
        pre.ledger_version,
        rstar_storage::tabular_v2::LedgerVersion::V2
    );

    let empty_conn = seeded_db();
    let empty_root = dir.path().join("probe-photos");
    let snapshot = build_photo_export_snapshot(
        &empty_conn,
        export_options(&empty_root, &dir.path().join("out.zip"), EXPORTED_AT),
    )
    .unwrap();
    assert_eq!(snapshot.format_version, "v1");
    let probe = photo_export_probe(&empty_conn, &empty_root, BOOK_ID, TZ_CN, EXPORTED_AT).unwrap();
    assert_eq!(probe.ledger_rows, 0);
    assert_eq!(probe.exported_at_ms, EXPORTED_AT);
    assert_err_contains(
        run_photo_export(&snapshot, &PhotoExportHooks::default()),
        "PHOTO_EXPORT_ERR:no_ledger_rows",
    );
}

#[test]
fn v1_export_remains_v1_and_manifest_unchanged() {
    let dir = TempDir::new("v1");
    let conn = seeded_db();
    let (g, c) = first_category(&conn, detail_type::EXPENSE);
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
    let root = photo_root(dir.path());
    write_photo(&root, "book_1/a.jpg", &jpeg(b"v1-photo"));
    let out = dir.path().join("v1.zip");
    let snapshot =
        build_photo_export_snapshot(&conn, export_options(&root, &out, EXPORTED_AT)).unwrap();
    assert_eq!(snapshot.format_version, "v1");
    assert_eq!(snapshot.rows[0].cells.len(), 18);
    let scan = scan_photo_export_snapshot(&snapshot).unwrap();
    assert_eq!(scan.ledger_rows, 1);
    let ledger = {
        run_photo_export(&snapshot, &PhotoExportHooks::default()).unwrap();
        String::from_utf8(zip_entry(&out, "ledger.csv")).unwrap()
    };
    assert!(ledger.starts_with(&format!("\u{feff}{HEADER}\r\n")));
    let manifest = String::from_utf8(zip_entry(&out, "export-manifest.json")).unwrap();
    assert!(manifest.contains("\"format\":\"photo-package-v1\""));
    let inspected = inspect_photo_package(&out).unwrap();
    assert_eq!(inspected.ledger_rows, 1);
}
