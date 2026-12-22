//! App Rust 与转换 Skill 的 photo-package-v1 互导/往返回归（全部合成数据）。

#![allow(clippy::unwrap_used)]

use std::fs::{self, File};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Command, Output};
use std::sync::atomic::{AtomicUsize, Ordering};

use rstar_core::detail_type;
use rstar_storage::csvio::HEADER;
use rstar_storage::photo_export_package::{
    build_photo_export_snapshot, photo_export_probe, run_photo_export, scan_photo_export_snapshot,
    PhotoExportHooks, PhotoExportOptions, PhotoExportReport,
};
use rstar_storage::photo_package::{
    apply_staged_photo_package, inspect_photo_package, stage_photo_package, PhotoImportHooks,
    PhotoImportMode, PhotoImportOptions, PhotoImportReport,
};
use rstar_storage::repo::{Account, AccountRepo, Detail, DetailRepo, Member, MemberRepo};
use rstar_storage::{open_memory, seed, StorageError};
use rusqlite::Connection;
use sha2::{Digest, Sha256};
use zip::write::SimpleFileOptions;
use zip::{CompressionMethod, ZipWriter};

const BOOK_ID: i64 = 1;
const TZ_CN: i64 = 8 * 3_600_000;
const EXPORTED_AT: i64 = 1_766_300_000_000;
const BASE_TIME: i64 = 1_786_761_000_000;
const MAX_PHOTO_BYTES: usize = 8 * 1024 * 1024;
const MAX_MANIFEST_BYTES: usize = 1024 * 1024;

static SEQ: AtomicUsize = AtomicUsize::new(0);

struct TempDir {
    path: PathBuf,
}

impl TempDir {
    fn new(tag: &str) -> Self {
        let path = std::env::temp_dir().join(format!(
            "rstar-photo-interop-{tag}-{}-{}",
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

fn seeded_db() -> (Connection, i64, i64) {
    let conn = open_memory().unwrap();
    seed::seed_default_data(&conn).unwrap();
    seed::ensure_preset_currencies(&conn).unwrap();
    let account2 = AccountRepo::new(&conn)
        .insert(&Account {
            book_id: BOOK_ID,
            name: "互导账户".into(),
            kind: 1,
            ..Default::default()
        })
        .unwrap();
    let member = MemberRepo::new(&conn)
        .insert(&Member {
            book_id: BOOK_ID,
            name: "合成对方".into(),
            ..Default::default()
        })
        .unwrap();
    (conn, account2, member)
}

fn category_named(conn: &Connection, name: &str) -> (i64, i64) {
    conn.query_row(
        "SELECT g.id, c.id
         FROM type_groups g JOIN categories c ON c.group_id = g.id
         WHERE g.book_id = ?1 AND c.name = ?2
         ORDER BY g.id, c.id LIMIT 1",
        rusqlite::params![BOOK_ID, name],
        |row| Ok((row.get(0)?, row.get(1)?)),
    )
    .unwrap()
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

fn webp(tag: &[u8]) -> Vec<u8> {
    let mut out = b"RIFF".to_vec();
    out.extend_from_slice(&[0x20, 0x00, 0x00, 0x00]);
    out.extend_from_slice(b"WEBP");
    out.extend_from_slice(tag);
    out
}

fn sha256_hex(bytes: &[u8]) -> String {
    format!("{:x}", Sha256::digest(bytes))
}

fn source_photo_root(base: &Path) -> PathBuf {
    let root = base.join("source-rstar-photos");
    fs::create_dir_all(root.join("gen-test").join("photos")).unwrap();
    fs::write(root.join("CURRENT"), "gen-test").unwrap();
    root
}

fn write_source_photo(photo_root: &Path, key: &str, bytes: &[u8]) {
    let path = photo_root.join("gen-test").join("photos").join(key);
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

fn export_package(
    conn: &Connection,
    photo_root: &Path,
    out_path: &Path,
    exported_at_ms: i64,
) -> PhotoExportReport {
    let snapshot =
        build_photo_export_snapshot(conn, export_options(photo_root, out_path, exported_at_ms))
            .unwrap();
    run_photo_export(&snapshot, &PhotoExportHooks::default()).unwrap()
}

fn assert_error_contains<T: std::fmt::Debug>(result: Result<T, StorageError>, needle: &str) {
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

fn import_package(
    conn: &Connection,
    package: &Path,
    photo_root: &Path,
    session_id: i64,
) -> PhotoImportReport {
    fs::create_dir_all(photo_root).unwrap();
    let options = PhotoImportOptions {
        source_file_name: package
            .file_name()
            .unwrap_or_default()
            .to_string_lossy()
            .into_owned(),
        photo_root: photo_root.to_path_buf(),
        session_id,
        now_ms: BASE_TIME + 100_000,
        utc_offset_ms: TZ_CN,
        allow_duplicate: false,
        mode: PhotoImportMode::New,
        available_bytes: i64::MAX,
    };
    let staged = stage_photo_package(package, &options, &PhotoImportHooks::default()).unwrap();
    apply_staged_photo_package(
        conn,
        BOOK_ID,
        &options,
        staged,
        &PhotoImportHooks::default(),
    )
    .unwrap()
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

#[derive(Debug, Clone, PartialEq, Eq)]
struct PhotoRow {
    data_row: i64,
    order: i64,
    path: String,
    sha256: String,
}

fn package_photos(path: &Path) -> Vec<PhotoRow> {
    let raw = zip_entry(path, "photos.csv");
    let text = String::from_utf8(raw).unwrap();
    let mut lines = text.lines();
    assert_eq!(lines.next(), Some("数据行号,图片顺序,图片路径,SHA256"));
    lines
        .filter(|line| !line.is_empty())
        .map(|line| {
            let cells: Vec<&str> = line.split(',').collect();
            assert_eq!(cells.len(), 4, "unexpected photos.csv row: {line}");
            PhotoRow {
                data_row: cells[0].parse().unwrap(),
                order: cells[1].parse().unwrap(),
                path: cells[2].to_string(),
                sha256: cells[3].to_string(),
            }
        })
        .collect()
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

fn repo_root() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .ancestors()
        .nth(2)
        .unwrap()
        .to_path_buf()
}

fn python_launcher() -> (&'static str, &'static [&'static str]) {
    const NO_ARGS: &[&str] = &[];
    const PY3_ARGS: &[&str] = &["-3"];
    for (exe, prefix) in [("python3", NO_ARGS), ("python", NO_ARGS), ("py", PY3_ARGS)] {
        if let Ok(output) = Command::new(exe)
            .args(prefix)
            .args([
                "-c",
                "import sys; raise SystemExit(0 if sys.version_info >= (3, 8) else 1)",
            ])
            .output()
        {
            if output.status.success() {
                return (exe, prefix);
            }
        }
    }
    panic!("Python 3.8+ is required for Skill interop tests");
}

fn run_skill_script(script_rel: &str, args: &[String]) -> Output {
    let (exe, prefix) = python_launcher();
    let root = repo_root();
    Command::new(exe)
        .args(prefix)
        .arg(root.join(script_rel))
        .args(args)
        .current_dir(&root)
        .env("PYTHONIOENCODING", "utf-8")
        .env("PYTHONUTF8", "1")
        .output()
        .unwrap()
}

fn json_escape(text: &str) -> String {
    let mut out = String::new();
    for ch in text.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out
}

fn json_string(text: &str) -> String {
    format!("\"{}\"", json_escape(text))
}

fn json_string_array(items: &[String]) -> String {
    let parts: Vec<String> = items.iter().map(|item| json_string(item)).collect();
    format!("[{}]", parts.join(","))
}

fn write_strict_context_from_db(conn: &Connection, path: &Path) {
    let (base_code, base_name, base_decimals): (String, String, i64) = conn
        .query_row(
            "SELECT code, name, decimals FROM currencies WHERE id = 0",
            [],
            |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
        )
        .unwrap_or_else(|_| ("CNY".into(), "人民币".into(), 2));
    let base_code = base_code.trim().to_ascii_uppercase();
    let base_decimals = if base_decimals == 0 { 0 } else { 2 };
    let accounts: Vec<String> = {
        let mut stmt = conn
            .prepare("SELECT name FROM accounts WHERE book_id = ?1 AND deleted = 0 ORDER BY id")
            .unwrap();
        let rows = stmt
            .query_map([BOOK_ID], |row| row.get::<_, String>(0))
            .unwrap();
        rows.map(|row| row.unwrap()).collect()
    };
    let members: Vec<String> = {
        let mut stmt = conn
            .prepare("SELECT name FROM members WHERE book_id = ?1 AND deleted = 0 ORDER BY id")
            .unwrap();
        let rows = stmt
            .query_map([BOOK_ID], |row| row.get::<_, String>(0))
            .unwrap();
        rows.map(|row| row.unwrap()).collect()
    };
    let mut group_sections = Vec::new();
    for (dtype, type_name) in [(0, "支出"), (1, "收入"), (2, "转账"), (3, "借贷")] {
        let groups: Vec<(i64, String)> = {
            let mut stmt = conn
                .prepare(
                    "SELECT id, name FROM type_groups
                     WHERE book_id = ?1 AND deleted = 0 AND detail_type = ?2 ORDER BY id",
                )
                .unwrap();
            let rows = stmt
                .query_map(rusqlite::params![BOOK_ID, dtype], |row| {
                    Ok((row.get::<_, i64>(0)?, row.get::<_, String>(1)?))
                })
                .unwrap();
            rows.map(|row| row.unwrap()).collect()
        };
        if groups.is_empty() {
            continue;
        }
        let mut group_entries = Vec::new();
        for (group_id, group_name) in groups {
            let categories: Vec<String> = {
                let mut stmt = conn
                    .prepare(
                        "SELECT name FROM categories
                         WHERE group_id = ?1 AND deleted = 0 ORDER BY id",
                    )
                    .unwrap();
                let rows = stmt
                    .query_map([group_id], |row| row.get::<_, String>(0))
                    .unwrap();
                rows.map(|row| row.unwrap()).collect()
            };
            group_entries.push(format!(
                "{}:{}",
                json_string(&group_name),
                json_string_array(&categories)
            ));
        }
        group_sections.push(format!(
            "{}:{{{}}}",
            json_string(type_name),
            group_entries.join(",")
        ));
    }
    let text = format!(
        concat!(
            "{{\"schema\":\"rstar-book-context.v1\",",
            "\"base_currency\":{},\"currencies\":[{{",
            "\"code\":{},\"name\":{},\"decimals\":{},\"enabled\":true,",
            "\"deleted\":false,\"decimals_unknown\":false}}],",
            "\"accounts\":{},\"members\":{},\"groups\":{{{}}}}}\n"
        ),
        json_string(&base_code),
        json_string(&base_code),
        json_string(&base_name),
        base_decimals,
        json_string_array(&accounts),
        json_string_array(&members),
        group_sections.join(","),
    );
    fs::write(path, text).unwrap();
}

fn skill_validate(path: &Path, context: &Path) -> Output {
    run_skill_script(
        "skills/rstar-ledger-converter/scripts/validate_photo_package.py",
        &[
            path.to_string_lossy().into_owned(),
            "--ledger-context".into(),
            context.to_string_lossy().into_owned(),
        ],
    )
}

fn assert_skill_valid(path: &Path, context: &Path) {
    let output = skill_validate(path, context);
    assert!(
        output.status.success(),
        "Skill validator rejected {}: {}{}",
        path.display(),
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
}

fn assert_skill_rejects_invalid_manifest(path: &Path, context: &Path) {
    let output = skill_validate(path, context);
    let stdout = String::from_utf8_lossy(&output.stdout);
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(
        !output.status.success(),
        "forged manifest unexpectedly passed"
    );
    assert!(
        stdout.contains("PHOTO_PKG_ERR:invalid_export_manifest"),
        "unexpected Skill validator output: {stdout}{stderr}"
    );
}

fn skill_export(
    ledger: &Path,
    photos_dir: &Path,
    mapping: &Path,
    context: &Path,
    out: &Path,
    exported_at_ms: i64,
) -> Output {
    run_skill_script(
        "skills/rstar-ledger-converter/scripts/export_photo_package.py",
        &[
            "--ledger".into(),
            ledger.to_string_lossy().into_owned(),
            "--photos-dir".into(),
            photos_dir.to_string_lossy().into_owned(),
            "--mapping".into(),
            mapping.to_string_lossy().into_owned(),
            "--ledger-context".into(),
            context.to_string_lossy().into_owned(),
            "--out".into(),
            out.to_string_lossy().into_owned(),
            "--exported-at-ms".into(),
            exported_at_ms.to_string(),
        ],
    )
}

fn write_skill_ledger(path: &Path, rows: &[&[&str]]) {
    let mut text = format!("\u{feff}{HEADER}\r\n");
    for row in rows {
        assert_eq!(
            row.len(),
            18,
            "synthetic Skill ledger row must have 18 columns"
        );
        text.push_str(&row.join(","));
        text.push_str("\r\n");
    }
    fs::write(path, text).unwrap();
}

fn write_repeated_mapping(path: &Path, count: usize, rel_path: &str) {
    let mut text = String::with_capacity(32 + count * (rel_path.len() + 8));
    text.push_str("数据行号,图片路径,顺序\n");
    for _ in 0..count {
        text.push_str("1,");
        text.push_str(rel_path);
        text.push_str(",\n");
    }
    fs::write(path, text).unwrap();
}

fn assert_no_output_or_parts(out: &Path) {
    assert!(
        !out.exists(),
        "unexpected package left at {}",
        out.display()
    );
    let part = PathBuf::from(format!("{}.part", out.display()));
    assert!(
        !part.exists(),
        "unexpected .part left at {}",
        part.display()
    );
    if let Some(parent) = out.parent() {
        if let Ok(entries) = fs::read_dir(parent) {
            for entry in entries.flatten() {
                let name = entry.file_name();
                let name = name.to_string_lossy();
                assert!(
                    !name.starts_with(".photo-export-") && !name.ends_with(".part"),
                    "unexpected export residue: {name}"
                );
            }
        }
    }
}

#[test]
fn app_roundtrip_preserves_rows_photo_mapping_and_skips() {
    let temp = TempDir::new("roundtrip");
    let photo_root = source_photo_root(temp.path());
    let (conn, account2, member) = seeded_db();
    let context = temp.path().join("book-context.v1.json");
    write_strict_context_from_db(&conn, &context);
    let (exp_group, exp_cat) = category_named(&conn, "午餐");
    let (income_group, income_cat) = first_category(&conn, detail_type::INCOME);
    let (borrow_group, borrow_cat) = category_named(&conn, "借出");

    let a = jpeg(b"interop-a");
    let same = png(b"interop-same");
    let b = webp(b"interop-b");
    let sha_a = sha256_hex(&a);
    let sha_same = sha256_hex(&same);
    let sha_b = sha256_hex(&b);
    write_source_photo(&photo_root, "book_1/a.jpg", &a);
    write_source_photo(&photo_root, "book_1/same.png", &same);
    write_source_photo(&photo_root, "book_1/b.webp", &b);
    let mut huge = jpeg(b"interop-huge");
    huge.resize(MAX_PHOTO_BYTES + 1, 0);
    write_source_photo(&photo_root, "book_1/huge.jpg", &huge);
    write_source_photo(&photo_root, "book_1/anim.gif", b"GIF89a-not-supported");

    let repo = DetailRepo::new(&conn);
    let row1 = repo
        .insert(&Detail {
            book_id: BOOK_ID,
            detail_type: detail_type::EXPENSE,
            time_ms: BASE_TIME,
            amount_cents: 7_123,
            group_id: Some(exp_group),
            category_id: Some(exp_cat),
            account_id: Some(seed::DEFAULT_ACCOUNT_ID),
            remark: Some("合成互导一".into()),
            img_json: Some(
                r#"{"s":["book_1/missing.jpg","book_1/a.jpg","book_1/same.png"]}"#.into(),
            ),
            bx_state: 1,
            is_reimburse: true,
            not_include: true,
            budget_exclude: true,
            preferential_cents: 100,
            fee_cents: 50,
            last_update_ms: BASE_TIME,
            ..Default::default()
        })
        .unwrap();
    assert!(row1 > 0);
    repo.insert(&Detail {
        book_id: BOOK_ID,
        detail_type: detail_type::EXPENSE,
        time_ms: BASE_TIME + 1_000,
        amount_cents: 4_321,
        group_id: Some(exp_group),
        category_id: Some(exp_cat),
        account_id: Some(seed::DEFAULT_ACCOUNT_ID),
        remark: Some("合成互导二".into()),
        img_json: Some(
            r#"{"s":["book_1/same.png","book_1/b.webp","book_1/huge.jpg","book_1/anim.gif"]}"#
                .into(),
        ),
        bx_state: 2,
        is_reimburse: true,
        last_update_ms: BASE_TIME + 1_000,
        ..Default::default()
    })
    .unwrap();
    repo.insert(&Detail {
        book_id: BOOK_ID,
        detail_type: detail_type::EXPENSE,
        is_pre: true,
        paid: Some(false),
        time_ms: BASE_TIME + 2_000,
        amount_cents: 300_000,
        group_id: Some(exp_group),
        category_id: Some(exp_cat),
        account_id: Some(seed::DEFAULT_ACCOUNT_ID),
        remark: Some("合成预记".into()),
        last_update_ms: BASE_TIME + 2_000,
        ..Default::default()
    })
    .unwrap();
    repo.insert(&Detail {
        book_id: BOOK_ID,
        detail_type: detail_type::TRANSFER,
        time_ms: BASE_TIME + 3_000,
        amount_cents: 50_000,
        account_id: Some(seed::DEFAULT_ACCOUNT_ID),
        target_account_id: Some(account2),
        remark: Some("合成转账".into()),
        fee_cents: 200,
        last_update_ms: BASE_TIME + 3_000,
        ..Default::default()
    })
    .unwrap();
    let borrow_id = repo
        .insert(&Detail {
            book_id: BOOK_ID,
            detail_type: detail_type::BORROW,
            time_ms: BASE_TIME + 4_000,
            amount_cents: 20_000,
            account_id: Some(seed::DEFAULT_ACCOUNT_ID),
            group_id: Some(borrow_group),
            category_id: Some(borrow_cat),
            remark: Some("合成借贷".into()),
            last_update_ms: BASE_TIME + 4_000,
            ..Default::default()
        })
        .unwrap();
    MemberRepo::new(&conn)
        .set_detail_counterparty(borrow_id, Some(member))
        .unwrap();
    repo.insert(&Detail {
        book_id: BOOK_ID,
        detail_type: detail_type::INCOME,
        time_ms: BASE_TIME + 5_000,
        amount_cents: 12_000,
        group_id: Some(income_group),
        category_id: Some(income_cat),
        account_id: Some(seed::DEFAULT_ACCOUNT_ID),
        remark: Some("合成收入".into()),
        last_update_ms: BASE_TIME + 5_000,
        ..Default::default()
    })
    .unwrap();
    repo.insert(&Detail {
        book_id: BOOK_ID,
        detail_type: detail_type::EXPENSE,
        time_ms: BASE_TIME + 6_000,
        amount_cents: 100,
        group_id: Some(exp_group),
        category_id: Some(exp_cat),
        account_id: Some(seed::DEFAULT_ACCOUNT_ID),
        remark: Some("合成损坏".into()),
        img_json: Some(r#"{"s":["book_1/a.jpg""#.into()),
        last_update_ms: BASE_TIME + 6_000,
        ..Default::default()
    })
    .unwrap();
    repo.insert(&Detail {
        book_id: BOOK_ID,
        detail_type: detail_type::SYSTEM,
        time_ms: BASE_TIME + 7_000,
        amount_cents: 0,
        remark: Some("合成系统行".into()),
        img_json: Some(r#"{"s":["book_1/only-system.jpg"]}"#.into()),
        last_update_ms: BASE_TIME + 7_000,
        ..Default::default()
    })
    .unwrap();
    repo.insert(&Detail {
        book_id: BOOK_ID,
        detail_type: detail_type::EXPENSE,
        from_src: 5,
        time_ms: BASE_TIME + 8_000,
        amount_cents: 100,
        remark: Some("合成退款行".into()),
        img_json: Some(r#"{"s":["book_1/only-refund.jpg"]}"#.into()),
        last_update_ms: BASE_TIME + 8_000,
        deleted: true,
        ..Default::default()
    })
    .unwrap();
    repo.insert(&Detail {
        book_id: BOOK_ID,
        detail_type: detail_type::EXPENSE,
        time_ms: BASE_TIME + 9_000,
        amount_cents: 100,
        remark: Some("合成软删行".into()),
        deleted: true,
        img_json: Some(r#"{"s":["book_1/only-deleted.jpg"]}"#.into()),
        last_update_ms: BASE_TIME + 9_000,
        ..Default::default()
    })
    .unwrap();

    let first_path = temp.path().join("app-first.zip");
    let first = export_package(&conn, &photo_root, &first_path, EXPORTED_AT);
    assert_eq!(first.ledger_rows, 7);
    assert_eq!(first.photos_included, 4);
    assert_eq!(first.photos_skipped_missing, 1);
    assert_eq!(first.photos_skipped_unsupported, 2);
    assert_eq!(first.photos_skipped_invalid, 1);
    assert_eq!(
        first.photo_bytes,
        i64::try_from(a.len() + same.len() * 2 + b.len()).unwrap()
    );
    assert_eq!(first.missing_photos.len(), 1);
    assert_eq!(first.missing_photos[0].data_row, 1);
    assert_eq!(first.missing_photos[0].source_order, Some(1));
    assert_eq!(first.missing_photos[0].key, "book_1/missing.jpg");
    assert_eq!(first.missing_photos[0].reason, "missing_file");
    assert!(first.unsupported_photos.iter().any(|item| {
        item.data_row == 2
            && item.source_order == Some(3)
            && item.key == "book_1/huge.jpg"
            && item.reason == "photo_too_large"
    }));
    assert!(first.unsupported_photos.iter().any(|item| {
        item.data_row == 2
            && item.source_order == Some(4)
            && item.key == "book_1/anim.gif"
            && item.reason == "unsupported_format"
    }));
    assert_eq!(first.invalid_refs.len(), 1);
    assert_eq!(first.invalid_refs[0].data_row, 7);
    assert_eq!(first.invalid_refs[0].source_order, None);
    assert_eq!(first.invalid_refs[0].source_index, None);
    assert_eq!(first.invalid_refs[0].key, "");
    assert_eq!(first.invalid_refs[0].reason, "invalid_img_json");

    let first_photos = package_photos(&first_path);
    let expected_photos = vec![
        PhotoRow {
            data_row: 1,
            order: 1,
            path: format!("photos/r1/1_{sha_a}.jpg"),
            sha256: sha_a.clone(),
        },
        PhotoRow {
            data_row: 1,
            order: 2,
            path: format!("photos/r1/2_{sha_same}.png"),
            sha256: sha_same.clone(),
        },
        PhotoRow {
            data_row: 2,
            order: 1,
            path: format!("photos/r2/1_{sha_same}.png"),
            sha256: sha_same.clone(),
        },
        PhotoRow {
            data_row: 2,
            order: 2,
            path: format!("photos/r2/2_{sha_b}.webp"),
            sha256: sha_b.clone(),
        },
    ];
    assert_eq!(first_photos, expected_photos);
    let first_ledger = zip_entry(&first_path, "ledger.csv");
    let ledger_text = String::from_utf8(first_ledger.clone()).unwrap();
    let ledger_body = ledger_text.strip_prefix('\u{feff}').unwrap_or(&ledger_text);
    let mut ledger_lines = ledger_body.lines();
    assert_eq!(ledger_lines.next(), Some(HEADER));
    let data_lines: Vec<&str> = ledger_lines.filter(|line| !line.is_empty()).collect();
    assert_eq!(data_lines.len(), 7);
    let ledger_cells: Vec<Vec<&str>> = data_lines
        .iter()
        .map(|line| line.split(',').collect())
        .collect();
    for cells in &ledger_cells {
        assert_eq!(cells.len(), 18, "expected 18 ledger columns: {cells:?}");
    }
    let expense = &ledger_cells[0];
    assert_eq!(expense[0], "支出");
    assert_eq!(expense[2], "餐饮");
    assert_eq!(expense[3], "午餐");
    assert_eq!(expense[4], "71.23");
    assert_eq!(expense[5], "现金");
    assert_eq!(expense[7], "待报销");
    assert_eq!(expense[8], "是");
    assert_eq!(expense[9], "是");
    assert_eq!(expense[12], "合成互导一");
    assert_eq!(expense[13], "CNY");
    assert_eq!(expense[14], "1.00");
    assert_eq!(expense[15], "0.50");
    let transfer = &ledger_cells[3];
    assert_eq!(transfer[0], "转账");
    assert_eq!(transfer[2], "");
    assert_eq!(transfer[3], "");
    assert_eq!(transfer[4], "500.00");
    assert_eq!(transfer[5], "现金");
    assert_eq!(transfer[6], "互导账户");
    assert_eq!(transfer[12], "合成转账");
    assert_eq!(transfer[15], "2.00");
    let borrow = &ledger_cells[4];
    assert_eq!(borrow[0], "借贷");
    assert_eq!(borrow[2], "借贷");
    assert_eq!(borrow[3], "借出");
    assert_eq!(borrow[4], "200.00");
    assert_eq!(borrow[5], "现金");
    assert_eq!(borrow[11], "合成对方");
    assert_eq!(borrow[12], "合成借贷");
    for photo in &expected_photos {
        assert_eq!(
            sha256_hex(&zip_entry(&first_path, &photo.path)),
            photo.sha256
        );
    }
    assert!(!ledger_text.contains("合成系统行"));
    assert!(!ledger_text.contains("合成退款行"));
    assert!(!ledger_text.contains("合成软删行"));
    assert!(!ledger_text.contains("only-system"));
    assert!(!ledger_text.contains("only-refund"));
    assert!(!ledger_text.contains("only-deleted"));
    let manifest = String::from_utf8(zip_entry(&first_path, "export-manifest.json")).unwrap();
    assert!(manifest.contains(r#""source_order":1,"source_index":null"#));
    assert!(manifest.contains(r#""key":"book_1/missing.jpg","reason":"missing_file""#));
    assert!(manifest.contains(r#""source_order":null,"source_index":null"#));
    assert!(!manifest.contains("/sensitive/"));
    assert_skill_valid(&first_path, &context);
    let inspection = inspect_photo_package(&first_path).unwrap();
    assert_eq!(inspection.ledger_rows, 7);
    assert_eq!(inspection.total_photos, 4);

    let (target_conn, _target_account, _target_member) = seeded_db();
    let target_context = temp.path().join("book-context-target.v1.json");
    write_strict_context_from_db(&target_conn, &target_context);
    let target_photo_root = temp.path().join("target-rstar-photos");
    let report = import_package(&target_conn, &first_path, &target_photo_root, 1);
    assert_eq!(report.total, 7);
    assert_eq!(report.imported, 7);
    assert_eq!(report.skipped, 0);
    assert_eq!(report.photos_linked, 4);
    assert!(report.photos_written >= 1);
    assert!(report.batch_id > 0);

    let second_path = temp.path().join("app-second.zip");
    let second = export_package(&target_conn, &target_photo_root, &second_path, EXPORTED_AT);
    assert_eq!(second.ledger_rows, 7);
    assert_eq!(second.photos_included, 4);
    assert_eq!(second.photos_skipped_missing, 0);
    assert_eq!(second.photos_skipped_unsupported, 0);
    assert_eq!(second.photos_skipped_invalid, 0);
    assert_eq!(zip_entry(&second_path, "ledger.csv"), first_ledger);
    let second_photos = package_photos(&second_path);
    assert_eq!(second_photos, expected_photos);
    for photo in &second_photos {
        let bytes = zip_entry(&first_path, &photo.path);
        assert_eq!(sha256_hex(&bytes), photo.sha256);
        assert_eq!(bytes, zip_entry(&second_path, &photo.path));
    }
    assert_skill_valid(&second_path, &target_context);
}

#[test]
fn fixed_missing_first_and_corrupt_vectors_interoperate() {
    let temp = TempDir::new("fixed-vector");
    let photo_root = source_photo_root(temp.path());
    let (conn, _account2, _member) = seeded_db();
    let context = temp.path().join("book-context.v1.json");
    write_strict_context_from_db(&conn, &context);
    let (exp_group, exp_cat) = category_named(&conn, "午餐");
    let second = png(b"vector-second");
    let third = webp(b"vector-third");
    let sha_second = sha256_hex(&second);
    let sha_third = sha256_hex(&third);
    write_source_photo(&photo_root, "book_1/second.png", &second);
    write_source_photo(&photo_root, "book_1/third.webp", &third);
    let repo = DetailRepo::new(&conn);
    repo.insert(&Detail {
        book_id: BOOK_ID,
        detail_type: detail_type::EXPENSE,
        time_ms: BASE_TIME,
        amount_cents: 1_234,
        group_id: Some(exp_group),
        category_id: Some(exp_cat),
        account_id: Some(seed::DEFAULT_ACCOUNT_ID),
        remark: Some("合成三图缺首张".into()),
        img_json: Some(
            r#"{"s":["book_1/missing.png","book_1/second.png","book_1/third.webp"]}"#.into(),
        ),
        last_update_ms: BASE_TIME,
        ..Default::default()
    })
    .unwrap();
    repo.insert(&Detail {
        book_id: BOOK_ID,
        detail_type: detail_type::EXPENSE,
        time_ms: BASE_TIME + 1_000,
        amount_cents: 567,
        group_id: Some(exp_group),
        category_id: Some(exp_cat),
        account_id: Some(seed::DEFAULT_ACCOUNT_ID),
        remark: Some("合成整行损坏".into()),
        img_json: Some(r#"{"s":["book_1/second.png""#.into()),
        last_update_ms: BASE_TIME + 1_000,
        ..Default::default()
    })
    .unwrap();

    let app_path = temp.path().join("app-vector.zip");
    let app = export_package(&conn, &photo_root, &app_path, EXPORTED_AT);
    assert_eq!(app.photos_included, 2);
    assert_eq!(app.photos_skipped_missing, 1);
    assert_eq!(app.photos_skipped_invalid, 1);
    assert_eq!(app.missing_photos[0].source_order, Some(1));
    assert_eq!(app.invalid_refs[0].source_order, None);
    assert_eq!(app.invalid_refs[0].source_index, None);
    assert_eq!(app.invalid_refs[0].key, "");
    assert_eq!(app.invalid_refs[0].reason, "invalid_img_json");
    let app_photos = package_photos(&app_path);
    assert_eq!(
        app_photos
            .iter()
            .map(|photo| (photo.data_row, photo.order))
            .collect::<Vec<_>>(),
        vec![(1, 1), (1, 2)]
    );
    assert_eq!(app_photos[0].sha256, sha_second);
    assert_eq!(app_photos[1].sha256, sha_third);
    assert_skill_valid(&app_path, &context);
    let (app_target, _account, _member) = seeded_db();
    let app_target_report = import_package(
        &app_target,
        &app_path,
        &temp.path().join("app-target-rstar-photos"),
        1,
    );
    assert_eq!(app_target_report.imported, 2);
    assert_eq!(app_target_report.photos_linked, 2);

    let fixture = repo_root()
        .join("crates")
        .join("rstar-storage")
        .join("tests")
        .join("fixtures")
        .join("photo-package-skill-export-v1.zip");
    assert!(fixture.is_file());
    assert_skill_valid(&fixture, &context);
    let fixture_inspection = inspect_photo_package(&fixture).unwrap();
    assert_eq!(fixture_inspection.ledger_rows, 2);
    assert_eq!(fixture_inspection.total_photos, 2);
    let fixture_photos = package_photos(&fixture);
    assert_eq!(
        fixture_photos
            .iter()
            .map(|photo| (photo.data_row, photo.order))
            .collect::<Vec<_>>(),
        vec![(1, 1), (1, 2)]
    );
    let fixture_manifest = String::from_utf8(zip_entry(&fixture, "export-manifest.json")).unwrap();
    assert!(fixture_manifest.contains(r#""missing_count":1"#));
    assert!(fixture_manifest.contains(
        r#"{"data_row":1,"source_order":1,"source_index":null,"detail_id":null,"source_batch_id":null,"key":"missing.png","reason":"missing_file"}"#
    ));
    assert!(fixture_manifest.contains(
        r#"{"data_row":2,"source_order":null,"source_index":null,"detail_id":null,"source_batch_id":null,"key":"","reason":"invalid_img_json"}"#
    ));
    let (fixture_target, _account, _member) = seeded_db();
    let fixture_context = temp.path().join("book-context-fixture.v1.json");
    write_strict_context_from_db(&fixture_target, &fixture_context);
    let fixture_target_root = temp.path().join("fixture-target-rstar-photos");
    let fixture_report = import_package(&fixture_target, &fixture, &fixture_target_root, 2);
    assert_eq!(fixture_report.imported, 2);
    assert_eq!(fixture_report.photos_linked, 2);
    let fixture_reexport = temp.path().join("fixture-reexport.zip");
    let fixture_second = export_package(
        &fixture_target,
        &fixture_target_root,
        &fixture_reexport,
        EXPORTED_AT,
    );
    assert_eq!(fixture_second.ledger_rows, 2);
    assert_eq!(fixture_second.photos_included, 2);
    assert_eq!(fixture_second.photos_skipped_missing, 0);
    assert_eq!(fixture_second.photos_skipped_invalid, 0);
    assert_skill_valid(&fixture_reexport, &fixture_context);
}

fn single_row_refs(conn: &Connection, refs: &str) {
    let (exp_group, exp_cat) = category_named(conn, "午餐");
    DetailRepo::new(conn)
        .insert(&Detail {
            book_id: BOOK_ID,
            detail_type: detail_type::EXPENSE,
            time_ms: BASE_TIME,
            amount_cents: 100,
            group_id: Some(exp_group),
            category_id: Some(exp_cat),
            account_id: Some(seed::DEFAULT_ACCOUNT_ID),
            img_json: Some(refs.to_string()),
            last_update_ms: BASE_TIME,
            ..Default::default()
        })
        .unwrap();
}

fn short_missing_json(count: usize) -> String {
    let refs: Vec<String> = (0..count).map(|_| "\"book_1/m.png\"".to_string()).collect();
    format!(r#"{{"s":[{}]}}"#, refs.join(","))
}

fn mixed_missing_gif_json(missing: usize, unsupported: usize) -> String {
    let mut refs: Vec<&str> = Vec::with_capacity(missing + unsupported);
    refs.extend(std::iter::repeat_n("\"book_1/m.png\"", missing));
    refs.extend(std::iter::repeat_n("\"book_1/anim.gif\"", unsupported));
    format!(r#"{{"s":[{}]}}"#, refs.join(","))
}

fn long_missing_json(count: usize) -> (String, String) {
    let long_name = format!("{}.png", "m".repeat(185));
    let refs: Vec<String> = (0..count)
        .map(|_| format!(r#""book_1/{long_name}""#))
        .collect();
    (format!(r#"{{"s":[{}]}}"#, refs.join(",")), long_name)
}

fn forged_manifest(count: usize, key: &str) -> Vec<u8> {
    let items: Vec<String> = (0..count)
        .map(|_| {
            format!(
                r#"{{"data_row":1,"source_order":1,"source_index":null,"detail_id":null,"source_batch_id":null,"key":"book_1/{key}","reason":"missing_file"}}"#
            )
        })
        .collect();
    format!(
        r#"{{"format":"photo-package-v1","kind":"export","exported_at_ms":{EXPORTED_AT},"ledger_file":"ledger.csv","ledger_rows":1,"photos_included":0,"photo_bytes":0,"missing_count":{count},"unsupported_count":0,"missing_photos":[{}],"unsupported_photos":[],"invalid_refs":[]}}"#,
        items.join(",")
    )
    .into_bytes()
}

#[test]
fn limit_boundaries_match_between_app_and_skill() {
    let temp = TempDir::new("limits");
    let photo_root = source_photo_root(temp.path());
    let (conn, _account2, _member) = seeded_db();
    let context = temp.path().join("book-context.v1.json");
    write_strict_context_from_db(&conn, &context);
    single_row_refs(&conn, &short_missing_json(5_000));

    let probe_5000 = photo_export_probe(&conn, &photo_root, BOOK_ID, TZ_CN, EXPORTED_AT).unwrap();
    assert_eq!(probe_5000.missing_photos, 5_000);
    assert!(usize::try_from(probe_5000.manifest_bytes).unwrap() <= MAX_MANIFEST_BYTES);
    let app_5000 = temp.path().join("app-5000.zip");
    let report_5000 = export_package(&conn, &photo_root, &app_5000, EXPORTED_AT);
    assert_eq!(report_5000.photos_skipped_missing, 5_000);
    inspect_photo_package(&app_5000).unwrap();
    assert_skill_valid(&app_5000, &context);

    let skill_5000_dir = temp.path().join("skill-5000");
    fs::create_dir_all(&skill_5000_dir).unwrap();
    let ledger = skill_5000_dir.join("ledger.csv");
    let row = [
        "支出",
        "2026-08-15 10:30:00",
        "餐饮",
        "午餐",
        "12.34",
        "现金",
        "",
        "",
        "",
        "",
        "",
        "",
        "合成边界",
        "CNY",
        "",
        "",
        "",
        "",
    ];
    write_skill_ledger(&ledger, &[&row]);
    let empty_photos = skill_5000_dir.join("photos");
    fs::create_dir_all(&empty_photos).unwrap();
    let mapping_5000 = skill_5000_dir.join("mapping.csv");
    write_repeated_mapping(&mapping_5000, 5_000, "m.png");
    let skill_5000 = skill_5000_dir.join("skill-5000.zip");
    let output_5000 = skill_export(
        &ledger,
        &empty_photos,
        &mapping_5000,
        &context,
        &skill_5000,
        EXPORTED_AT,
    );
    assert!(
        output_5000.status.success(),
        "Skill 5000 export failed: {}{}",
        String::from_utf8_lossy(&output_5000.stdout),
        String::from_utf8_lossy(&output_5000.stderr)
    );
    assert!(skill_5000.is_file());
    let skill_inspection = inspect_photo_package(&skill_5000).unwrap();
    assert_eq!(skill_inspection.ledger_rows, 1);
    assert_eq!(skill_inspection.total_photos, 0);
    assert_skill_valid(&skill_5000, &context);

    conn.execute(
        "UPDATE details SET img_json = ?1 WHERE book_id = ?2",
        rusqlite::params![short_missing_json(5_001), BOOK_ID],
    )
    .unwrap();
    assert_error_contains(
        photo_export_probe(&conn, &photo_root, BOOK_ID, TZ_CN, EXPORTED_AT),
        "PHOTO_EXPORT_ERR:export_limit_exceeded",
    );
    let app_5001 = temp.path().join("app-5001.zip");
    let snapshot_5001 =
        build_photo_export_snapshot(&conn, export_options(&photo_root, &app_5001, EXPORTED_AT))
            .unwrap();
    assert_error_contains(
        scan_photo_export_snapshot(&snapshot_5001),
        "PHOTO_EXPORT_ERR:export_limit_exceeded",
    );
    assert_error_contains(
        run_photo_export(&snapshot_5001, &PhotoExportHooks::default()),
        "PHOTO_EXPORT_ERR:export_limit_exceeded",
    );
    assert_no_output_or_parts(&app_5001);

    let mapping_5001 = skill_5000_dir.join("mapping-5001.csv");
    write_repeated_mapping(&mapping_5001, 5_001, "m.png");
    let skill_5001 = skill_5000_dir.join("skill-5001.zip");
    let output_5001 = skill_export(
        &ledger,
        &empty_photos,
        &mapping_5001,
        &context,
        &skill_5001,
        EXPORTED_AT,
    );
    let text_5001 = format!(
        "{}{}",
        String::from_utf8_lossy(&output_5001.stdout),
        String::from_utf8_lossy(&output_5001.stderr)
    );
    assert!(!output_5001.status.success());
    assert!(text_5001.contains("export_limit_exceeded"));
    assert_no_output_or_parts(&skill_5001);

    let (long_json, long_name) = long_missing_json(3_600);
    conn.execute(
        "UPDATE details SET img_json = ?1 WHERE book_id = ?2",
        rusqlite::params![long_json, BOOK_ID],
    )
    .unwrap();
    assert_error_contains(
        photo_export_probe(&conn, &photo_root, BOOK_ID, TZ_CN, EXPORTED_AT),
        "PHOTO_EXPORT_ERR:export_limit_exceeded",
    );
    let app_manifest_limit = temp.path().join("app-manifest-limit.zip");
    let snapshot_manifest = build_photo_export_snapshot(
        &conn,
        export_options(&photo_root, &app_manifest_limit, EXPORTED_AT),
    )
    .unwrap();
    assert_error_contains(
        scan_photo_export_snapshot(&snapshot_manifest),
        "PHOTO_EXPORT_ERR:export_limit_exceeded",
    );
    assert_error_contains(
        run_photo_export(&snapshot_manifest, &PhotoExportHooks::default()),
        "PHOTO_EXPORT_ERR:export_limit_exceeded",
    );
    assert_no_output_or_parts(&app_manifest_limit);

    let mapping_long = skill_5000_dir.join("mapping-long.csv");
    write_repeated_mapping(&mapping_long, 3_600, &long_name);
    let skill_manifest_limit = skill_5000_dir.join("skill-manifest-limit.zip");
    let output_manifest = skill_export(
        &ledger,
        &empty_photos,
        &mapping_long,
        &context,
        &skill_manifest_limit,
        EXPORTED_AT,
    );
    let text_manifest = format!(
        "{}{}",
        String::from_utf8_lossy(&output_manifest.stdout),
        String::from_utf8_lossy(&output_manifest.stderr)
    );
    assert!(!output_manifest.status.success());
    assert!(text_manifest.contains("export_limit_exceeded"));
    assert_no_output_or_parts(&skill_manifest_limit);
}

#[test]
fn app_mixed_missing_and_unsupported_skip_boundary() {
    let temp = TempDir::new("mixed-limits");
    let photo_root = source_photo_root(temp.path());
    write_source_photo(&photo_root, "book_1/anim.gif", b"GIF89a-not-supported");
    let (conn, _account2, _member) = seeded_db();
    let context = temp.path().join("book-context.v1.json");
    write_strict_context_from_db(&conn, &context);
    single_row_refs(&conn, &mixed_missing_gif_json(2_500, 2_500));

    let probe_5000 = photo_export_probe(&conn, &photo_root, BOOK_ID, TZ_CN, EXPORTED_AT).unwrap();
    assert_eq!(probe_5000.missing_photos, 2_500);
    assert_eq!(probe_5000.unsupported_photos, 2_500);
    assert_eq!(probe_5000.invalid_refs, 0);
    assert_eq!(probe_5000.included_photos, 0);
    assert!(usize::try_from(probe_5000.manifest_bytes).unwrap() <= MAX_MANIFEST_BYTES);

    let app_5000 = temp.path().join("mixed-5000.zip");
    let report_5000 = export_package(&conn, &photo_root, &app_5000, EXPORTED_AT);
    assert_eq!(report_5000.photos_included, 0);
    assert_eq!(report_5000.photos_skipped_missing, 2_500);
    assert_eq!(report_5000.photos_skipped_unsupported, 2_500);
    assert_eq!(report_5000.photos_skipped_invalid, 0);
    assert_eq!(report_5000.missing_photos.len(), 2_500);
    assert_eq!(report_5000.unsupported_photos.len(), 2_500);
    inspect_photo_package(&app_5000).unwrap();
    assert_skill_valid(&app_5000, &context);

    conn.execute(
        "UPDATE details SET img_json = ?1 WHERE book_id = ?2",
        rusqlite::params![mixed_missing_gif_json(2_500, 2_501), BOOK_ID],
    )
    .unwrap();
    assert_error_contains(
        photo_export_probe(&conn, &photo_root, BOOK_ID, TZ_CN, EXPORTED_AT),
        "PHOTO_EXPORT_ERR:export_limit_exceeded",
    );
    let app_5001 = temp.path().join("mixed-5001.zip");
    let snapshot_5001 =
        build_photo_export_snapshot(&conn, export_options(&photo_root, &app_5001, EXPORTED_AT))
            .unwrap();
    assert_error_contains(
        scan_photo_export_snapshot(&snapshot_5001),
        "PHOTO_EXPORT_ERR:export_limit_exceeded",
    );
    assert_error_contains(
        run_photo_export(&snapshot_5001, &PhotoExportHooks::default()),
        "PHOTO_EXPORT_ERR:export_limit_exceeded",
    );
    assert_no_output_or_parts(&app_5001);
}

#[test]
fn forged_over_limit_manifests_are_rejected_by_app_and_skill() {
    let temp = TempDir::new("forged");
    let photo_root = source_photo_root(temp.path());
    let (conn, _account2, _member) = seeded_db();
    let context = temp.path().join("book-context.v1.json");
    write_strict_context_from_db(&conn, &context);
    single_row_refs(&conn, r#"{"s":[]}"#);
    let base_pkg = temp.path().join("base.zip");
    let report = export_package(&conn, &photo_root, &base_pkg, EXPORTED_AT);
    assert_eq!(report.ledger_rows, 1);
    assert_eq!(report.photos_included, 0);

    let long_key = format!("{}0000.png", "m".repeat(185));
    let manifest_over_1mib = forged_manifest(3_600, &long_key);
    assert!(manifest_over_1mib.len() > MAX_MANIFEST_BYTES);
    let forged_big = temp.path().join("forged-big-manifest.zip");
    rewrite_zip_entry(
        &base_pkg,
        &forged_big,
        "export-manifest.json",
        &manifest_over_1mib,
    );
    assert_error_contains(
        inspect_photo_package(&forged_big),
        "PHOTO_PKG_ERR:invalid_export_manifest",
    );
    let forged_root = temp.path().join("forged-photos");
    fs::create_dir_all(&forged_root).unwrap();
    let forged_options = PhotoImportOptions {
        source_file_name: "forged.zip".into(),
        photo_root: forged_root,
        session_id: 77,
        now_ms: BASE_TIME + 100_000,
        utc_offset_ms: TZ_CN,
        allow_duplicate: false,
        mode: PhotoImportMode::New,
        available_bytes: i64::MAX,
    };
    assert_error_contains(
        stage_photo_package(&forged_big, &forged_options, &PhotoImportHooks::default()).map(|_| ()),
        "PHOTO_PKG_ERR:invalid_export_manifest",
    );
    assert_skill_rejects_invalid_manifest(&forged_big, &context);

    let manifest_over_5000 = forged_manifest(5_001, "m.png");
    assert!(manifest_over_5000.len() <= MAX_MANIFEST_BYTES);
    let forged_many = temp.path().join("forged-many-manifest.zip");
    rewrite_zip_entry(
        &base_pkg,
        &forged_many,
        "export-manifest.json",
        &manifest_over_5000,
    );
    assert_error_contains(
        inspect_photo_package(&forged_many),
        "PHOTO_PKG_ERR:invalid_export_manifest",
    );
    assert_error_contains(
        stage_photo_package(&forged_many, &forged_options, &PhotoImportHooks::default())
            .map(|_| ()),
        "PHOTO_PKG_ERR:invalid_export_manifest",
    );
    assert_skill_rejects_invalid_manifest(&forged_many, &context);
}

#[test]
fn empty_ledger_does_not_produce_package_on_either_side() {
    let temp = TempDir::new("empty");
    let photo_root = source_photo_root(temp.path());
    let (conn, _account2, _member) = seeded_db();
    let probe = photo_export_probe(&conn, &photo_root, BOOK_ID, TZ_CN, EXPORTED_AT).unwrap();
    assert_eq!(probe.ledger_rows, 0);
    assert_eq!(probe.included_photos, 0);
    let app_out = temp.path().join("app-empty.zip");
    let snapshot =
        build_photo_export_snapshot(&conn, export_options(&photo_root, &app_out, EXPORTED_AT))
            .unwrap();
    let empty_error = match run_photo_export(&snapshot, &PhotoExportHooks::default()) {
        Ok(_) => panic!("empty ledger export must fail"),
        Err(error) => error.to_string(),
    };
    assert!(
        empty_error.contains("PHOTO_EXPORT_ERR:no_ledger_rows"),
        "unexpected error: {empty_error}"
    );
    assert!(
        empty_error.contains("无业务流水可导出"),
        "unexpected error: {empty_error}"
    );
    assert_no_output_or_parts(&app_out);

    let skill_dir = temp.path().join("skill-empty");
    fs::create_dir_all(&skill_dir).unwrap();
    let ledger = skill_dir.join("ledger.csv");
    write_skill_ledger(&ledger, &[]);
    let photos_dir = skill_dir.join("photos");
    fs::create_dir_all(&photos_dir).unwrap();
    let mapping = skill_dir.join("mapping.csv");
    fs::write(&mapping, "数据行号,图片路径,顺序\n").unwrap();
    let skill_out = skill_dir.join("skill-empty.zip");
    let context = skill_dir.join("book-context.v1.json");
    write_strict_context_from_db(&conn, &context);
    let output = skill_export(
        &ledger,
        &photos_dir,
        &mapping,
        &context,
        &skill_out,
        EXPORTED_AT,
    );
    let text = format!(
        "{}{}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
    assert!(!output.status.success());
    assert!(
        text.contains("没有可转换的账目"),
        "unexpected output: {text}"
    );
    assert_no_output_or_parts(&skill_out);
}
