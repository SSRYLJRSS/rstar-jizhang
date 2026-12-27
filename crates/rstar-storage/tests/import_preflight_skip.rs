//! 导入只读预检与确认跳过提交回归（ADR-0096，Q4-only 基线）。

#![allow(clippy::unwrap_used, clippy::expect_used)]

use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};

use rstar_core::source;
use rstar_storage::csvio::{
    import_book_from_path_with, import_book_from_str_with, undo_import_batch, HEADER,
};
use rstar_storage::import_preflight::{
    import_commit_skipping_path, import_preflight_path, ImportPreflight, ImportRowGroup,
};
use rstar_storage::tabular_v2::{STANDARD_V2_HEADER_LINE, STANDARD_V2_MARKER};
use rstar_storage::{open_memory, seed, StorageError};
use rusqlite::Connection;
use zip::write::SimpleFileOptions;
use zip::{CompressionMethod, ZipWriter};

const BOOK: i64 = 1;
const TZ_CN: i64 = 8 * 3_600_000;
const NOW_MS: i64 = 1_786_761_000_000;

static SEQ: AtomicUsize = AtomicUsize::new(0);

fn temp_dir(tag: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!(
        "rstar-preflight-it-{tag}-{}-{}",
        std::process::id(),
        SEQ.fetch_add(1, Ordering::Relaxed)
    ));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

fn seeded() -> Connection {
    let conn = open_memory().unwrap();
    seed::seed_default_data(&conn).unwrap();
    seed::ensure_preset_currencies(&conn).unwrap();
    conn
}

fn write_file(dir: &Path, name: &str, bytes: &[u8]) -> PathBuf {
    let path = dir.join(name);
    std::fs::write(&path, bytes).unwrap();
    path
}

fn err_text<T: std::fmt::Debug>(result: Result<T, StorageError>) -> String {
    result.expect_err("expected error").to_string()
}

fn assert_err_contains<T: std::fmt::Debug>(result: Result<T, StorageError>, needle: &str) {
    let text = err_text(result);
    assert!(text.contains(needle), "expected `{needle}`, got `{text}`");
}

fn assert_conserved(pre: &ImportPreflight) {
    assert_eq!(
        pre.total,
        pre.valid_rows + pre.needs_mapping_rows + pre.invalid_rows,
        "counts must conserve: {pre:?}"
    );
    assert!(pre.issues.len() <= 200);
}

fn v1_row(date: &str, amount: &str, account: &str, remark: &str) -> Vec<String> {
    [
        "支出", date, "餐饮", "早餐", amount, account, "", "", "", "", "", "", remark, "CNY", "",
        "", "", "",
    ]
    .into_iter()
    .map(str::to_string)
    .collect()
}

fn csv_text(rows: &[Vec<String>]) -> String {
    let mut out = format!("{HEADER}\r\n");
    for row in rows {
        assert_eq!(row.len(), 18);
        out.push_str(&row.join(","));
        out.push_str("\r\n");
    }
    out
}

fn row_key(n: u64) -> String {
    format!("h2:{n:064x}")
}

fn combo_key(n: u64) -> String {
    format!("c2:{n:064x}")
}

fn v2_row(n: u64) -> [String; 29] {
    let mut r: [String; 29] = std::array::from_fn(|_| String::new());
    r[0] = "支出".to_string();
    r[1] = "2026-11-01 08:00:00".to_string();
    r[2] = "餐饮".to_string();
    r[3] = "早餐".to_string();
    r[4] = "10.00".to_string();
    r[5] = "现金".to_string();
    r[18] = "普通".to_string();
    r[19] = row_key(n);
    r
}

fn v2_csv(rows: &[[String; 29]]) -> String {
    let mut s = format!("{STANDARD_V2_MARKER}\r\n{STANDARD_V2_HEADER_LINE}\r\n");
    for r in rows {
        assert_eq!(r.len(), 29);
        s.push_str(&r.join(","));
        s.push_str("\r\n");
    }
    s
}

fn count(conn: &Connection, table: &str) -> i64 {
    conn.query_row(&format!("SELECT COUNT(*) FROM {table}"), [], |r| r.get(0))
        .unwrap()
}

fn balance(conn: &Connection, account_id: i64) -> i64 {
    conn.query_row(
        "SELECT balance_cents FROM accounts WHERE id = ?1",
        [account_id],
        |r| r.get(0),
    )
    .unwrap()
}

fn book_name(conn: &Connection) -> String {
    conn.query_row("SELECT name FROM books WHERE id = ?1", [BOOK], |r| r.get(0))
        .unwrap()
}

fn build_xlsx_bytes(rows: &[Vec<String>]) -> Vec<u8> {
    fn col_name(mut n: usize) -> String {
        let mut s = String::new();
        n += 1;
        while n > 0 {
            let rem = (n - 1) % 26;
            s.insert(0, (b'A' + rem as u8) as char);
            n = (n - 1) / 26;
        }
        s
    }
    fn esc(v: &str) -> String {
        v.replace('&', "&amp;")
            .replace('<', "&lt;")
            .replace('>', "&gt;")
            .replace('"', "&quot;")
            .replace('\'', "&apos;")
    }
    let mut sheet = String::from(
        r#"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>"#,
    );
    for (ri, row) in rows.iter().enumerate() {
        let rn = ri + 1;
        sheet.push_str(&format!(r#"<row r="{rn}">"#));
        for (ci, value) in row.iter().enumerate() {
            if !value.is_empty() {
                sheet.push_str(&format!(
                    r#"<c r="{}{rn}" t="inlineStr"><is><t xml:space="preserve">{}</t></is></c>"#,
                    col_name(ci),
                    esc(value)
                ));
            }
        }
        sheet.push_str("</row>");
    }
    sheet.push_str("</sheetData></worksheet>");
    let workbook = r#"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="账单" sheetId="1" r:id="rId1"/></sheets></workbook>"#;
    let workbook_rels = r#"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/></Relationships>"#;
    let content_types = r#"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/><Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/></Types>"#;
    let root_rels = r#"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/></Relationships>"#;
    let mut buf = Vec::new();
    {
        let mut w = ZipWriter::new(std::io::Cursor::new(&mut buf));
        let opts = SimpleFileOptions::default().compression_method(CompressionMethod::Deflated);
        for (name, data) in [
            ("[Content_Types].xml", content_types.as_bytes()),
            ("_rels/.rels", root_rels.as_bytes()),
            ("xl/workbook.xml", workbook.as_bytes()),
            ("xl/_rels/workbook.xml.rels", workbook_rels.as_bytes()),
            ("xl/worksheets/sheet1.xml", sheet.as_bytes()),
        ] {
            w.start_file(name, opts).unwrap();
            w.write_all(data).unwrap();
        }
        w.finish().unwrap();
    }
    buf
}

fn data_lines_v1(n: usize) -> Vec<i64> {
    (0..n).map(|i| (i + 2) as i64).collect()
}

fn data_lines_v2(n: usize) -> Vec<i64> {
    (0..n).map(|i| (i + 3) as i64).collect()
}

#[test]
fn preflight_read_only_conserves_counts_and_reports_duplicate_batch() {
    let dir = temp_dir("ro");
    let conn = seeded();
    let mixed = csv_text(&[
        v1_row("2026-11-01 08:00:00", "10.00", "现金", ""),
        v1_row("坏日期", "10.00", "现金", ""),
        v1_row("2026-11-03 08:00:00", "30.00", "现金", ""),
    ]);
    let mixed_path = write_file(&dir, "mixed.csv", mixed.as_bytes());
    let before_configs = count(&conn, "configs");
    let before_details = count(&conn, "details");
    let before_batches = count(&conn, "import_batches");

    let pre = import_preflight_path(&conn, BOOK, &mixed_path, NOW_MS, TZ_CN).unwrap();
    assert_eq!(pre.book_id, BOOK);
    assert_eq!(pre.book_name, book_name(&conn));
    assert_eq!(pre.format_version, "v1");
    assert_eq!(pre.source_sha256.len(), 64);
    assert_eq!(
        (
            pre.total,
            pre.valid_rows,
            pre.needs_mapping_rows,
            pre.invalid_rows
        ),
        (3, 2, 0, 1)
    );
    assert_conserved(&pre);
    assert_eq!(pre.issues.len(), 1);
    assert_eq!(pre.issues[0].line, 3);
    assert_eq!(pre.issues[0].code, "date_invalid");
    assert!(!pre.issues_truncated);
    assert_eq!(pre.duplicate_batch_id, 0);
    assert!(pre.groups.is_empty());
    assert_eq!(count(&conn, "configs"), before_configs);
    assert_eq!(count(&conn, "details"), before_details);
    assert_eq!(count(&conn, "import_batches"), before_batches);

    // 已有存活批次时只读预检返回 duplicate_batch_id，不拦截也不新建。
    let clean = csv_text(&[v1_row("2026-11-01 08:00:00", "10.00", "现金", "")]);
    let clean_path = write_file(&dir, "clean.csv", clean.as_bytes());
    let report =
        import_book_from_path_with(&conn, BOOK, TZ_CN, &clean_path, NOW_MS, false).unwrap();
    assert!(report.batch_id > 0);
    let batches_after_import = count(&conn, "import_batches");
    let details_after_import = count(&conn, "details");
    let dup_pre = import_preflight_path(&conn, BOOK, &clean_path, NOW_MS, TZ_CN).unwrap();
    assert_eq!(dup_pre.duplicate_batch_id, report.batch_id);
    assert_eq!(
        (dup_pre.total, dup_pre.valid_rows, dup_pre.invalid_rows),
        (1, 1, 0)
    );
    assert_eq!(count(&conn, "import_batches"), batches_after_import);
    assert_eq!(count(&conn, "details"), details_after_import);
    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn v1_skip_bad_row_success_counts_batch_balance_and_privacy() {
    let dir = temp_dir("v1ok");
    let conn = seeded();
    let account = seed::DEFAULT_ACCOUNT_ID;
    let baseline_balance = balance(&conn, account);
    let sensitive = "秘密订单号XYZ123";
    let text = csv_text(&[
        v1_row("2026-11-01 08:00:00", "10.00", "现金", sensitive),
        v1_row("坏日期", "10.00", "现金", sensitive),
        v1_row("2026-11-03 08:00:00", "30.00", "现金", ""),
    ]);
    let path = write_file(&dir, "skip.csv", text.as_bytes());
    let pre = import_preflight_path(&conn, BOOK, &path, NOW_MS, TZ_CN).unwrap();
    assert_eq!(
        (
            pre.total,
            pre.valid_rows,
            pre.needs_mapping_rows,
            pre.invalid_rows
        ),
        (3, 2, 0, 1)
    );
    let report = import_commit_skipping_path(
        &conn,
        BOOK,
        &path,
        NOW_MS,
        TZ_CN,
        false,
        &pre.source_sha256,
        &[3],
    )
    .unwrap();
    assert_eq!((report.total, report.imported, report.skipped), (3, 2, 1));
    assert_eq!(report.imported, report.total - report.skipped);
    assert!(report.batch_id > 0);
    assert_eq!(report.issues.len(), 1);
    assert_eq!(report.issues[0].line, 3);
    assert_eq!(report.issues[0].code, "date_invalid");
    let issue_text = format!("{:?}", report.issues);
    assert!(!issue_text.contains(sensitive));
    assert!(!issue_text.contains(&dir.display().to_string()));
    assert_eq!(count(&conn, "details"), 2);
    assert_eq!(
        conn.query_row(
            "SELECT total, imported, skipped, status, deleted FROM import_batches WHERE id = ?1",
            [report.batch_id],
            |r| Ok((
                r.get::<_, i64>(0)?,
                r.get::<_, i64>(1)?,
                r.get::<_, i64>(2)?,
                r.get::<_, i64>(3)?,
                r.get::<_, i64>(4)?,
            ))
        )
        .unwrap(),
        (3, 2, 1, 1, 0)
    );
    assert_eq!(balance(&conn, account), baseline_balance - 1000 - 3000);
    let bad_rows: i64 = conn
        .query_row(
            "SELECT COUNT(*) FROM details WHERE remark = ?1",
            [sensitive],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(
        bad_rows, 1,
        "only the valid sensitive-remark row is written"
    );

    // 重复指纹：同文件再次提交默认 duplicate 拦截；显式允许后可再次确认跳过。
    let dup_pre = import_preflight_path(&conn, BOOK, &path, NOW_MS, TZ_CN).unwrap();
    assert_eq!(dup_pre.duplicate_batch_id, report.batch_id);
    assert_err_contains(
        import_commit_skipping_path(
            &conn,
            BOOK,
            &path,
            NOW_MS,
            TZ_CN,
            false,
            &dup_pre.source_sha256,
            &[3],
        ),
        "CSV_ERR:duplicate:",
    );
    assert_eq!(count(&conn, "details"), 2);
    let again = import_commit_skipping_path(
        &conn,
        BOOK,
        &path,
        NOW_MS,
        TZ_CN,
        true,
        &dup_pre.source_sha256,
        &[3],
    )
    .unwrap();
    assert!(again.batch_id > report.batch_id);
    assert_eq!((again.total, again.imported, again.skipped), (3, 2, 1));
    assert_eq!(count(&conn, "details"), 4);
    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn xlsx_preflight_and_mixed_missing_plus_bad_date_row_is_q4_skippable() {
    let dir = temp_dir("xlsx");
    let conn = seeded();
    let rows = vec![
        HEADER
            .split(',')
            .map(str::to_string)
            .collect::<Vec<String>>(),
        v1_row("2026-11-01 08:00:00", "10.00", "现金", ""),
        v1_row("坏日期", "10.00", "幽灵账户", "敏感备注"),
        v1_row("2026-11-03 08:00:00", "30.00", "现金", ""),
    ];
    let bytes = build_xlsx_bytes(&rows);
    let path = write_file(&dir, "mixed.xlsx", &bytes);
    let pre = import_preflight_path(&conn, BOOK, &path, NOW_MS, TZ_CN).unwrap();
    assert_eq!(pre.format_version, "v1");
    assert_eq!(
        (
            pre.total,
            pre.valid_rows,
            pre.needs_mapping_rows,
            pre.invalid_rows
        ),
        (3, 2, 0, 1)
    );
    assert_conserved(&pre);
    assert_eq!(pre.issues.len(), 1);
    assert_eq!(pre.issues[0].line, 3);
    assert_eq!(pre.issues[0].code, "date_invalid");
    assert!(!format!("{:?}", pre.issues).contains("敏感备注"));
    let report = import_commit_skipping_path(
        &conn,
        BOOK,
        &path,
        NOW_MS,
        TZ_CN,
        false,
        &pre.source_sha256,
        &[3],
    )
    .unwrap();
    assert_eq!((report.total, report.imported, report.skipped), (3, 2, 1));
    assert_eq!(report.issues[0].code, "date_invalid");
    assert_eq!(count(&conn, "details"), 2);
    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn q4_only_missing_item_is_invalid_but_not_skippable() {
    let dir = temp_dir("missing");
    let conn = seeded();
    let text = csv_text(&[
        v1_row("2026-11-01 08:00:00", "10.00", "现金", ""),
        v1_row("2026-11-02 08:00:00", "20.00", "幽灵账户", ""),
    ]);
    let path = write_file(&dir, "missing.csv", text.as_bytes());
    let pre = import_preflight_path(&conn, BOOK, &path, NOW_MS, TZ_CN).unwrap();
    assert_eq!(
        (
            pre.total,
            pre.valid_rows,
            pre.needs_mapping_rows,
            pre.invalid_rows
        ),
        (2, 1, 0, 1)
    );
    assert_conserved(&pre);
    assert_eq!(pre.issues.len(), 1);
    assert_eq!(pre.issues[0].line, 3);
    assert_eq!(pre.issues[0].code, "account_not_found");

    assert_err_contains(
        import_commit_skipping_path(
            &conn,
            BOOK,
            &path,
            NOW_MS,
            TZ_CN,
            false,
            &pre.source_sha256,
            &[3],
        ),
        "CSV_ERR:skip_line_not_invalid:",
    );
    assert_eq!(count(&conn, "details"), 0);
    assert_eq!(count(&conn, "import_batches"), 0);

    // 未列入跳过列表的缺项坏行按拒绝报告返回（零写入）。
    let rejected = import_commit_skipping_path(
        &conn,
        BOOK,
        &path,
        NOW_MS,
        TZ_CN,
        false,
        &pre.source_sha256,
        &[],
    )
    .unwrap();
    assert_eq!(
        (rejected.imported, rejected.skipped, rejected.batch_id),
        (0, 1, 0)
    );
    assert_eq!(rejected.issues.len(), 1);
    assert_eq!(rejected.issues[0].code, "account_not_found");
    assert_eq!(count(&conn, "details"), 0);
    assert_eq!(count(&conn, "import_batches"), 0);
    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn v2_structural_errors_reject_whole_file_even_with_skip_selection() {
    let dir = temp_dir("struct");
    let conn = seeded();

    // 退款父单同时填组合组键 -> v2_combo_invalid。
    let mut parent = v2_row(1);
    parent[21] = combo_key(9);
    parent[22] = "不该重叠".to_string();
    let mut child = v2_row(2);
    child[18] = "退款子单".to_string();
    child[2].clear();
    child[3].clear();
    child[20] = row_key(1);
    child[4] = "5.00".to_string();
    let combo_csv = v2_csv(&[parent.clone(), child.clone()]);
    let combo_path = write_file(&dir, "combo_invalid.csv", combo_csv.as_bytes());
    assert_err_contains(
        import_preflight_path(&conn, BOOK, &combo_path, NOW_MS, TZ_CN),
        "CSV_ERR:v2_combo_invalid:",
    );
    let pre_err = import_preflight_path(&conn, BOOK, &combo_path, NOW_MS, TZ_CN)
        .err()
        .unwrap();
    let sha = {
        // 结构错误无预检报告：用真实源 SHA 调用提交，验证结构码先于跳过选择。
        let digest = rstar_storage::tabular_import::sha256_hex(combo_csv.as_bytes());
        let _ = pre_err;
        digest
    };
    assert_err_contains(
        import_commit_skipping_path(
            &conn,
            BOOK,
            &combo_path,
            NOW_MS,
            TZ_CN,
            false,
            &sha,
            &[3, 4],
        ),
        "CSV_ERR:v2_combo_invalid:",
    );
    assert_eq!(count(&conn, "details"), 0);
    assert_eq!(count(&conn, "import_batches"), 0);

    // 行键重复 + skip -> v2_row_key_duplicate 整单拒。
    let a = v2_row(7);
    let mut b = v2_row(7);
    b[1] = "2026-11-02 08:00:00".to_string();
    let dup_csv = v2_csv(&[a, b]);
    let dup_path = write_file(&dir, "dup_row_key.csv", dup_csv.as_bytes());
    let dup_sha = rstar_storage::tabular_import::sha256_hex(dup_csv.as_bytes());
    assert_err_contains(
        import_preflight_path(&conn, BOOK, &dup_path, NOW_MS, TZ_CN),
        "CSV_ERR:v2_row_key_duplicate:",
    );
    assert_err_contains(
        import_commit_skipping_path(&conn, BOOK, &dup_path, NOW_MS, TZ_CN, false, &dup_sha, &[3]),
        "CSV_ERR:v2_row_key_duplicate:",
    );
    assert_eq!(count(&conn, "details"), 0);
    assert_eq!(count(&conn, "import_batches"), 0);
    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn v2_refund_parent_bad_child_valid_requires_whole_group() {
    let dir = temp_dir("parentbad");
    let conn = seeded();
    let account = seed::DEFAULT_ACCOUNT_ID;
    let before_balance = balance(&conn, account);
    let mut parent = v2_row(10);
    parent[1] = "坏日期".to_string();
    parent[12] = "敏感父单备注".to_string();
    let mut child = v2_row(11);
    child[18] = "退款子单".to_string();
    child[2].clear();
    child[3].clear();
    child[20] = row_key(10);
    child[4] = "3.00".to_string();
    let mut normal = v2_row(12);
    normal[1] = "2026-11-05 08:00:00".to_string();
    normal[4] = "20.00".to_string();
    let text = v2_csv(&[parent, child, normal]);
    let path = write_file(&dir, "refund.csv", text.as_bytes());

    let pre = import_preflight_path(&conn, BOOK, &path, NOW_MS, TZ_CN).unwrap();
    assert_eq!(pre.format_version, "v2");
    assert_eq!(
        (
            pre.total,
            pre.valid_rows,
            pre.needs_mapping_rows,
            pre.invalid_rows
        ),
        (3, 1, 0, 2)
    );
    assert_conserved(&pre);
    assert_eq!(
        pre.groups,
        vec![ImportRowGroup {
            kind: "refund".to_string(),
            lines: vec![3, 4],
            parent_line: 3,
            has_invalid_line: true,
        }]
    );
    assert_eq!(pre.issues.len(), 1);
    assert_eq!(pre.issues[0].line, 3);
    assert_eq!(pre.issues[0].code, "date_invalid");
    assert!(!format!("{:?}", pre.issues).contains("敏感父单备注"));

    assert_err_contains(
        import_commit_skipping_path(
            &conn,
            BOOK,
            &path,
            NOW_MS,
            TZ_CN,
            false,
            &pre.source_sha256,
            &[3],
        ),
        "CSV_ERR:skip_group_incomplete:",
    );
    assert_eq!(count(&conn, "details"), 0);

    let report = import_commit_skipping_path(
        &conn,
        BOOK,
        &path,
        NOW_MS,
        TZ_CN,
        false,
        &pre.source_sha256,
        &[3, 4],
    )
    .unwrap();
    assert_eq!((report.total, report.imported, report.skipped), (3, 1, 2));
    assert_eq!(report.imported, report.total - report.skipped);
    assert_eq!(
        report
            .issues
            .iter()
            .map(|i| (i.line, i.code.as_str()))
            .collect::<Vec<_>>(),
        vec![(3, "date_invalid"), (4, "skip_group_member")]
    );
    assert_eq!(count(&conn, "details"), 1);
    assert_eq!(balance(&conn, account), before_balance - 2000);
    let batch: (i64, i64, i64) = conn
        .query_row(
            "SELECT total, imported, skipped FROM import_batches WHERE id = ?1",
            [report.batch_id],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .unwrap();
    assert_eq!(batch, (3, 1, 2));
    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn v2_refund_child_bad_parent_valid_skips_parent_as_group_member() {
    let dir = temp_dir("childbad");
    let conn = seeded();
    let account = seed::DEFAULT_ACCOUNT_ID;
    let before_balance = balance(&conn, account);
    let mut parent = v2_row(20);
    parent[4] = "50.00".to_string();
    let mut child = v2_row(21);
    child[18] = "退款子单".to_string();
    child[2].clear();
    child[3].clear();
    child[20] = row_key(20);
    child[1] = "坏日期".to_string();
    child[4] = "5.00".to_string();
    let mut normal = v2_row(22);
    normal[1] = "2026-11-06 08:00:00".to_string();
    normal[4] = "7.00".to_string();
    let text = v2_csv(&[parent, child, normal]);
    let path = write_file(&dir, "child_bad.csv", text.as_bytes());
    let pre = import_preflight_path(&conn, BOOK, &path, NOW_MS, TZ_CN).unwrap();
    assert_eq!(
        (
            pre.total,
            pre.valid_rows,
            pre.needs_mapping_rows,
            pre.invalid_rows
        ),
        (3, 1, 0, 2)
    );
    assert_eq!(pre.groups[0].kind, "refund");
    assert_eq!(pre.groups[0].lines, vec![3, 4]);
    assert!(pre.groups[0].has_invalid_line);
    assert_eq!(pre.issues.len(), 1);
    assert_eq!(
        (pre.issues[0].line, pre.issues[0].code.as_str()),
        (4, "invalid_date")
    );

    assert_err_contains(
        import_commit_skipping_path(
            &conn,
            BOOK,
            &path,
            NOW_MS,
            TZ_CN,
            false,
            &pre.source_sha256,
            &[3],
        ),
        "CSV_ERR:skip_group_incomplete:",
    );
    let report = import_commit_skipping_path(
        &conn,
        BOOK,
        &path,
        NOW_MS,
        TZ_CN,
        false,
        &pre.source_sha256,
        &[3, 4],
    )
    .unwrap();
    assert_eq!((report.total, report.imported, report.skipped), (3, 1, 2));
    assert_eq!(
        report
            .issues
            .iter()
            .map(|i| (i.line, i.code.as_str()))
            .collect::<Vec<_>>(),
        vec![(3, "skip_group_member"), (4, "invalid_date")]
    );
    assert_eq!(count(&conn, "details"), 1);
    assert_eq!(balance(&conn, account), before_balance - 700);
    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn v2_combo_group_member_bad_requires_whole_group_and_skips_all_members() {
    let dir = temp_dir("combo");
    let conn = seeded();
    let key = combo_key(77);
    let mut a = v2_row(30);
    a[21] = key.clone();
    a[22] = "聚餐".to_string();
    a[1] = "坏日期".to_string();
    let mut b = v2_row(31);
    b[21] = key.clone();
    b[22] = "聚餐".to_string();
    let mut c = v2_row(32);
    c[21] = key.clone();
    c[22] = "聚餐".to_string();
    let mut normal = v2_row(33);
    normal[1] = "2026-11-08 08:00:00".to_string();
    normal[4] = "12.00".to_string();
    let text = v2_csv(&[a, b, c, normal]);
    let path = write_file(&dir, "combo_bad.csv", text.as_bytes());
    let pre = import_preflight_path(&conn, BOOK, &path, NOW_MS, TZ_CN).unwrap();
    assert_eq!(
        (
            pre.total,
            pre.valid_rows,
            pre.needs_mapping_rows,
            pre.invalid_rows
        ),
        (4, 1, 0, 3)
    );
    assert_conserved(&pre);
    assert_eq!(
        pre.groups,
        vec![ImportRowGroup {
            kind: "combo".to_string(),
            lines: vec![3, 4, 5],
            parent_line: 0,
            has_invalid_line: true,
        }]
    );
    assert_eq!(pre.issues.len(), 1);
    assert_eq!(
        (pre.issues[0].line, pre.issues[0].code.as_str()),
        (3, "date_invalid")
    );

    assert_err_contains(
        import_commit_skipping_path(
            &conn,
            BOOK,
            &path,
            NOW_MS,
            TZ_CN,
            false,
            &pre.source_sha256,
            &[3, 4],
        ),
        "CSV_ERR:skip_group_incomplete:",
    );
    let report = import_commit_skipping_path(
        &conn,
        BOOK,
        &path,
        NOW_MS,
        TZ_CN,
        false,
        &pre.source_sha256,
        &[3, 4, 5],
    )
    .unwrap();
    assert_eq!((report.total, report.imported, report.skipped), (4, 1, 3));
    assert_eq!(
        report
            .issues
            .iter()
            .map(|i| (i.line, i.code.as_str()))
            .collect::<Vec<_>>(),
        vec![
            (3, "date_invalid"),
            (4, "skip_group_member"),
            (5, "skip_group_member")
        ]
    );
    assert_eq!(count(&conn, "details"), 1);
    let combo_left: i64 = conn
        .query_row(
            "SELECT COUNT(*) FROM details WHERE combo_name IS NOT NULL",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(combo_left, 0);
    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn v2_group_a_bad_date_b_missing_account_is_forced_group_and_all_group_file_no_valid_rows() {
    let dir = temp_dir("ab");
    let conn = seeded();

    let make_group = |normal_amount: Option<&str>| {
        let mut parent = v2_row(40);
        parent[1] = "坏日期".to_string();
        parent[4] = "40.00".to_string();
        let mut child = v2_row(41);
        child[18] = "退款子单".to_string();
        child[2].clear();
        child[3].clear();
        child[20] = row_key(40);
        child[5] = "幽灵账户".to_string();
        child[4] = "5.00".to_string();
        let mut rows = vec![parent, child];
        if let Some(amount) = normal_amount {
            let mut normal = v2_row(42);
            normal[1] = "2026-11-09 08:00:00".to_string();
            normal[4] = amount.to_string();
            rows.push(normal);
        }
        v2_csv(&rows)
    };

    // 全文件仅该组：A 坏日期 + B 缺账户，全部计入 invalid_rows；预检 issues 仅 Q4 坏行 A。
    let only_group = make_group(None);
    let only_path = write_file(&dir, "ab_only.csv", only_group.as_bytes());
    let pre_only = import_preflight_path(&conn, BOOK, &only_path, NOW_MS, TZ_CN).unwrap();
    assert_eq!(
        (
            pre_only.total,
            pre_only.valid_rows,
            pre_only.needs_mapping_rows,
            pre_only.invalid_rows
        ),
        (2, 0, 0, 2)
    );
    assert_conserved(&pre_only);
    assert_eq!(pre_only.groups[0].lines, vec![3, 4]);
    assert!(pre_only.groups[0].has_invalid_line);
    assert_eq!(
        pre_only
            .issues
            .iter()
            .map(|i| (i.line, i.code.as_str()))
            .collect::<Vec<_>>(),
        vec![(3, "date_invalid")]
    );
    assert_err_contains(
        import_commit_skipping_path(
            &conn,
            BOOK,
            &only_path,
            NOW_MS,
            TZ_CN,
            false,
            &pre_only.source_sha256,
            &[3],
        ),
        "CSV_ERR:skip_group_incomplete:",
    );
    assert_err_contains(
        import_commit_skipping_path(
            &conn,
            BOOK,
            &only_path,
            NOW_MS,
            TZ_CN,
            false,
            &pre_only.source_sha256,
            &[3, 4],
        ),
        "CSV_ERR:no_valid_rows:",
    );
    assert_eq!(count(&conn, "details"), 0);
    assert_eq!(count(&conn, "import_batches"), 0);
    assert_eq!(count(&conn, "configs"), 0);

    // 另有有效行：整组跳过成功，B 不要求 resolution/不触发建项，报告 skip_group_member。
    let with_normal = make_group(Some("25.00"));
    let path = write_file(&dir, "ab_normal.csv", with_normal.as_bytes());
    let pre = import_preflight_path(&conn, BOOK, &path, NOW_MS, TZ_CN).unwrap();
    assert_eq!(
        (
            pre.total,
            pre.valid_rows,
            pre.needs_mapping_rows,
            pre.invalid_rows
        ),
        (3, 1, 0, 2)
    );
    assert_conserved(&pre);
    let report = import_commit_skipping_path(
        &conn,
        BOOK,
        &path,
        NOW_MS,
        TZ_CN,
        false,
        &pre.source_sha256,
        &[3, 4],
    )
    .unwrap();
    assert_eq!((report.total, report.imported, report.skipped), (3, 1, 2));
    assert_eq!(report.imported, report.total - report.skipped);
    assert_eq!(
        report
            .issues
            .iter()
            .map(|i| (i.line, i.code.as_str()))
            .collect::<Vec<_>>(),
        vec![(3, "date_invalid"), (4, "skip_group_member")]
    );
    assert_eq!(count(&conn, "details"), 1);
    assert_eq!(count(&conn, "import_batches"), 1);
    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn v2_bad_combo_skips_only_combo_while_refund_writes_and_vice_versa() {
    let dir = temp_dir("indep");
    let conn = seeded();

    // 退款组正常，组合组含坏成员 -> 只跳组合组，退款组正常落库。
    let mut parent = v2_row(50);
    parent[4] = "60.00".to_string();
    let mut child = v2_row(51);
    child[18] = "退款子单".to_string();
    child[2].clear();
    child[3].clear();
    child[20] = row_key(50);
    child[4] = "10.00".to_string();
    let combo = combo_key(88);
    let mut m1 = v2_row(52);
    m1[21] = combo.clone();
    m1[22] = "组合A".to_string();
    m1[1] = "坏日期".to_string();
    let mut m2 = v2_row(53);
    m2[21] = combo;
    m2[22] = "组合A".to_string();
    let text1 = v2_csv(&[parent, child, m1, m2]);
    let path1 = write_file(&dir, "combo_bad_refund_ok.csv", text1.as_bytes());
    let pre1 = import_preflight_path(&conn, BOOK, &path1, NOW_MS, TZ_CN).unwrap();
    assert_eq!((pre1.total, pre1.valid_rows, pre1.invalid_rows), (4, 2, 2));
    assert_conserved(&pre1);
    let report1 = import_commit_skipping_path(
        &conn,
        BOOK,
        &path1,
        NOW_MS,
        TZ_CN,
        false,
        &pre1.source_sha256,
        &[5, 6],
    )
    .unwrap();
    assert_eq!(
        (report1.total, report1.imported, report1.skipped),
        (4, 2, 2)
    );
    assert_eq!(
        report1
            .issues
            .iter()
            .map(|i| (i.line, i.code.as_str()))
            .collect::<Vec<_>>(),
        vec![(5, "date_invalid"), (6, "skip_group_member")]
    );
    let sources: Vec<(i32, i64)> = {
        let mut stmt = conn
            .prepare("SELECT from_src, COALESCE(refund_amount_cents, 0) FROM details ORDER BY id")
            .unwrap();
        let rows = stmt
            .query_map([], |r| Ok((r.get::<_, i32>(0)?, r.get::<_, i64>(1)?)))
            .unwrap();
        rows.map(|r| r.unwrap()).collect()
    };
    assert_eq!(sources.len(), 2);
    assert_eq!(sources[0].0, source::IMPORT);
    assert_eq!(sources[0].1, 1000);
    assert_eq!(sources[1].0, source::REFUND);
    let combo_left: i64 = conn
        .query_row(
            "SELECT COUNT(*) FROM details WHERE combo_name IS NOT NULL",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(combo_left, 0);

    // 组合组正常，退款组含坏成员 -> 只跳退款组，组合组正常落库。
    let mut c1 = v2_row(60);
    c1[21] = combo_key(99);
    c1[22] = "组合B".to_string();
    let mut c2 = v2_row(61);
    c2[21] = combo_key(99);
    c2[22] = "组合B".to_string();
    let mut rp = v2_row(62);
    rp[4] = "80.00".to_string();
    let mut rc = v2_row(63);
    rc[18] = "退款子单".to_string();
    rc[2].clear();
    rc[3].clear();
    rc[20] = row_key(62);
    rc[4] = "8.00".to_string();
    rc[1] = "坏日期".to_string();
    let text2 = v2_csv(&[c1, c2, rp, rc]);
    let path2 = write_file(&dir, "refund_bad_combo_ok.csv", text2.as_bytes());
    let pre2 = import_preflight_path(&conn, BOOK, &path2, NOW_MS, TZ_CN).unwrap();
    assert_eq!((pre2.total, pre2.valid_rows, pre2.invalid_rows), (4, 2, 2));
    let report2 = import_commit_skipping_path(
        &conn,
        BOOK,
        &path2,
        NOW_MS,
        TZ_CN,
        false,
        &pre2.source_sha256,
        &[5, 6],
    )
    .unwrap();
    assert_eq!(
        (report2.total, report2.imported, report2.skipped),
        (4, 2, 2)
    );
    assert_eq!(
        report2
            .issues
            .iter()
            .map(|i| (i.line, i.code.as_str()))
            .collect::<Vec<_>>(),
        vec![(5, "skip_group_member"), (6, "invalid_date")]
    );
    let combo_rows: Vec<(i64, String)> = {
        let mut stmt = conn
            .prepare(
                "SELECT COALESCE(combo_group_id, 0), COALESCE(combo_name, '') FROM details
                 WHERE import_batch_id = ?1 ORDER BY id",
            )
            .unwrap();
        let rows = stmt
            .query_map([report2.batch_id], |r| {
                Ok((r.get::<_, i64>(0)?, r.get::<_, String>(1)?))
            })
            .unwrap();
        rows.map(|r| r.unwrap()).collect()
    };
    assert_eq!(combo_rows.len(), 2);
    assert!(combo_rows[0].0 > 0);
    assert_eq!(combo_rows[0].0, combo_rows[1].0);
    assert_eq!(combo_rows[0].1, "组合B");
    assert_eq!(combo_rows[1].1, "组合B");
    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn v2_valid_group_cannot_be_skipped_and_empty_skip_imports_normally() {
    let dir = temp_dir("validgroup");
    let conn = seeded();
    let mut parent = v2_row(70);
    parent[4] = "30.00".to_string();
    let mut child = v2_row(71);
    child[18] = "退款差额".to_string();
    child[2].clear();
    child[3].clear();
    child[20] = row_key(70);
    child[4] = "2.00".to_string();
    let text = v2_csv(&[parent, child]);
    let path = write_file(&dir, "valid_refund.csv", text.as_bytes());
    let pre = import_preflight_path(&conn, BOOK, &path, NOW_MS, TZ_CN).unwrap();
    assert_eq!((pre.total, pre.valid_rows, pre.invalid_rows), (2, 2, 0));
    assert_eq!(
        pre.groups,
        vec![ImportRowGroup {
            kind: "refund".to_string(),
            lines: vec![3, 4],
            parent_line: 3,
            has_invalid_line: false,
        }]
    );
    assert_err_contains(
        import_commit_skipping_path(
            &conn,
            BOOK,
            &path,
            NOW_MS,
            TZ_CN,
            false,
            &pre.source_sha256,
            &[3, 4],
        ),
        "CSV_ERR:skip_line_not_invalid:",
    );
    assert_eq!(count(&conn, "details"), 0);
    let report = import_commit_skipping_path(
        &conn,
        BOOK,
        &path,
        NOW_MS,
        TZ_CN,
        false,
        &pre.source_sha256,
        &[],
    )
    .unwrap();
    assert_eq!((report.total, report.imported, report.skipped), (2, 2, 0));
    assert!(report.batch_id > 0);
    assert!(report.issues.is_empty());
    assert_eq!(count(&conn, "details"), 2);
    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn too_many_invalid_rows_and_group_truncated_reject_confirmation() {
    let dir = temp_dir("toomany");
    let conn = seeded();

    // 201 行坏日期（纯 Q4 坏行）。
    let bad_rows: Vec<Vec<String>> = (0..201)
        .map(|_| v1_row("坏日期", "10.00", "现金", ""))
        .collect();
    let bad_text = csv_text(&bad_rows);
    let bad_path = write_file(&dir, "201bad.csv", bad_text.as_bytes());
    let pre = import_preflight_path(&conn, BOOK, &bad_path, NOW_MS, TZ_CN).unwrap();
    assert_eq!((pre.total, pre.valid_rows, pre.invalid_rows), (201, 0, 201));
    assert_conserved(&pre);
    assert_eq!(pre.issues.len(), 200);
    assert!(pre.issues_truncated);
    let skipped = data_lines_v1(201);
    assert_err_contains(
        import_commit_skipping_path(
            &conn,
            BOOK,
            &bad_path,
            NOW_MS,
            TZ_CN,
            false,
            &pre.source_sha256,
            &skipped,
        ),
        "CSV_ERR:too_many_invalid_rows:",
    );
    assert_eq!(count(&conn, "details"), 0);
    assert_eq!(count(&conn, "import_batches"), 0);

    // 组合组 201 成员仅 1 条坏行：issues.len()=1 但 issues_truncated=true，仍拒确认。
    let key = combo_key(100);
    let mut rows = Vec::new();
    for i in 0..201u64 {
        let mut r = v2_row(1000 + i);
        r[21] = key.clone();
        r[22] = "大组".to_string();
        if i == 0 {
            r[1] = "坏日期".to_string();
        }
        rows.push(r);
    }
    let group_text = v2_csv(&rows);
    let group_path = write_file(&dir, "group201.csv", group_text.as_bytes());
    let gpre = import_preflight_path(&conn, BOOK, &group_path, NOW_MS, TZ_CN).unwrap();
    assert_eq!(
        (gpre.total, gpre.valid_rows, gpre.invalid_rows),
        (201, 0, 201)
    );
    assert_conserved(&gpre);
    assert_eq!(gpre.issues.len(), 1);
    assert!(gpre.issues_truncated);
    assert_eq!(gpre.groups.len(), 1);
    assert_eq!(gpre.groups[0].lines.len(), 201);
    assert!(gpre.groups[0].has_invalid_line);
    let group_skipped = data_lines_v2(201);
    assert_err_contains(
        import_commit_skipping_path(
            &conn,
            BOOK,
            &group_path,
            NOW_MS,
            TZ_CN,
            false,
            &gpre.source_sha256,
            &group_skipped,
        ),
        "CSV_ERR:too_many_invalid_rows:",
    );
    assert_eq!(count(&conn, "details"), 0);
    assert_eq!(count(&conn, "import_batches"), 0);
    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn no_valid_rows_and_legacy_interface_regression() {
    let dir = temp_dir("novalid");
    let conn = seeded();
    let text = csv_text(&[
        v1_row("坏日期1", "10.00", "现金", ""),
        v1_row("坏日期2", "20.00", "现金", ""),
    ]);
    let path = write_file(&dir, "allbad.csv", text.as_bytes());
    let pre = import_preflight_path(&conn, BOOK, &path, NOW_MS, TZ_CN).unwrap();
    assert_eq!((pre.total, pre.valid_rows, pre.invalid_rows), (2, 0, 2));
    assert_err_contains(
        import_commit_skipping_path(
            &conn,
            BOOK,
            &path,
            NOW_MS,
            TZ_CN,
            false,
            &pre.source_sha256,
            &[2, 3],
        ),
        "CSV_ERR:no_valid_rows:",
    );
    assert_eq!(count(&conn, "details"), 0);
    assert_eq!(count(&conn, "import_batches"), 0);
    assert_eq!(count(&conn, "configs"), 0);

    // 旧导入入口仍整单原子拒绝，错误报告字段不变。
    let legacy =
        import_book_from_str_with(&conn, BOOK, TZ_CN, &text, "allbad.csv", NOW_MS, false).unwrap();
    assert_eq!(
        (
            legacy.total,
            legacy.imported,
            legacy.skipped,
            legacy.batch_id
        ),
        (2, 0, 2, 0)
    );
    assert_eq!(legacy.issues.len(), 2);
    assert_eq!(count(&conn, "details"), 0);
    assert_eq!(count(&conn, "import_batches"), 0);
    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn skip_validation_errors_selection_stale_and_parent_single_skip() {
    let dir = temp_dir("selection");
    let conn = seeded();
    let mut parent = v2_row(80);
    parent[4] = "50.00".to_string();
    let mut child = v2_row(81);
    child[18] = "退款子单".to_string();
    child[2].clear();
    child[3].clear();
    child[20] = row_key(80);
    child[4] = "5.00".to_string();
    child[1] = "坏日期".to_string();
    let mut normal = v2_row(82);
    normal[1] = "2026-11-10 08:00:00".to_string();
    normal[4] = "9.00".to_string();
    let text = v2_csv(&[parent, child, normal]);
    let path = write_file(&dir, "selection.csv", text.as_bytes());
    let pre = import_preflight_path(&conn, BOOK, &path, NOW_MS, TZ_CN).unwrap();
    assert_eq!((pre.total, pre.valid_rows, pre.invalid_rows), (3, 1, 2));

    // 重复/乱序/越界行列。
    assert_err_contains(
        import_commit_skipping_path(
            &conn,
            BOOK,
            &path,
            NOW_MS,
            TZ_CN,
            false,
            &pre.source_sha256,
            &[4, 4],
        ),
        "CSV_ERR:skip_selection_invalid:",
    );
    assert_err_contains(
        import_commit_skipping_path(
            &conn,
            BOOK,
            &path,
            NOW_MS,
            TZ_CN,
            false,
            &pre.source_sha256,
            &[4, 3],
        ),
        "CSV_ERR:skip_selection_invalid:",
    );
    assert_err_contains(
        import_commit_skipping_path(
            &conn,
            BOOK,
            &path,
            NOW_MS,
            TZ_CN,
            false,
            &pre.source_sha256,
            &[3, 99],
        ),
        "CSV_ERR:skip_selection_invalid:",
    );
    // 跳过好行。
    assert_err_contains(
        import_commit_skipping_path(
            &conn,
            BOOK,
            &path,
            NOW_MS,
            TZ_CN,
            false,
            &pre.source_sha256,
            &[5],
        ),
        "CSV_ERR:skip_line_not_invalid:",
    );
    // 父单不可单独跳（整组不完整）。
    assert_err_contains(
        import_commit_skipping_path(
            &conn,
            BOOK,
            &path,
            NOW_MS,
            TZ_CN,
            false,
            &pre.source_sha256,
            &[3],
        ),
        "CSV_ERR:skip_group_incomplete:",
    );
    // 源文件字节变化 -> preflight_stale。
    let mut changed = text.clone().into_bytes();
    changed.push(b'\r');
    std::fs::write(&path, &changed).unwrap();
    assert_err_contains(
        import_commit_skipping_path(
            &conn,
            BOOK,
            &path,
            NOW_MS,
            TZ_CN,
            false,
            &pre.source_sha256,
            &[3, 4],
        ),
        "CSV_ERR:preflight_stale:",
    );
    assert_eq!(count(&conn, "details"), 0);
    assert_eq!(count(&conn, "import_batches"), 0);
    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn v2_refund_child_diff_batch_undo_zero_residue_and_reimport_idempotent() {
    let dir = temp_dir("undo");
    let conn = seeded();
    let account = seed::DEFAULT_ACCOUNT_ID;
    let baseline_balance = balance(&conn, account);

    let mut parent = v2_row(90);
    parent[4] = "100.00".to_string();
    let mut child = v2_row(91);
    child[18] = "退款子单".to_string();
    child[2].clear();
    child[3].clear();
    child[20] = row_key(90);
    child[4] = "30.00".to_string();
    let mut diff = v2_row(92);
    diff[18] = "退款差额".to_string();
    diff[2].clear();
    diff[3].clear();
    diff[20] = row_key(90);
    diff[4] = "5.00".to_string();
    let mut normal = v2_row(93);
    normal[1] = "2026-11-12 08:00:00".to_string();
    normal[4] = "20.00".to_string();
    let mut bad = v2_row(94);
    bad[1] = "坏日期".to_string();
    let text = v2_csv(&[parent, child, diff, normal, bad]);
    let path = write_file(&dir, "v2undo.csv", text.as_bytes());

    let pre = import_preflight_path(&conn, BOOK, &path, NOW_MS, TZ_CN).unwrap();
    assert_eq!(
        (
            pre.total,
            pre.valid_rows,
            pre.needs_mapping_rows,
            pre.invalid_rows
        ),
        (5, 4, 0, 1)
    );
    assert_conserved(&pre);
    let first = import_commit_skipping_path(
        &conn,
        BOOK,
        &path,
        NOW_MS,
        TZ_CN,
        false,
        &pre.source_sha256,
        &[7],
    )
    .unwrap();
    assert_eq!((first.total, first.imported, first.skipped), (5, 4, 1));
    assert_eq!(first.imported, first.total - first.skipped);
    assert_eq!(first.issues.len(), 1);
    assert_eq!(
        (first.issues[0].line, first.issues[0].code.as_str()),
        (7, "date_invalid")
    );
    let first_balance = balance(&conn, account);
    assert_ne!(first_balance, baseline_balance);

    let rows: Vec<(i32, i64, i64)> = {
        let mut stmt = conn
            .prepare(
                "SELECT from_src, COALESCE(refund_amount_cents, 0), COALESCE(import_batch_id, 0)
                 FROM details WHERE deleted = 0 ORDER BY id",
            )
            .unwrap();
        let rows = stmt
            .query_map([], |r| {
                Ok((
                    r.get::<_, i32>(0)?,
                    r.get::<_, i64>(1)?,
                    r.get::<_, i64>(2)?,
                ))
            })
            .unwrap();
        rows.map(|r| r.unwrap()).collect()
    };
    assert_eq!(rows.len(), 4);
    assert!(rows.iter().all(|(_, _, bid)| *bid == first.batch_id));
    assert_eq!(
        rows.iter().map(|r| r.0).collect::<Vec<_>>(),
        vec![
            source::IMPORT,
            source::IMPORT,
            source::REFUND,
            source::REFUND
        ]
    );
    assert_eq!(rows[0].1, 3000, "parent refund amount equals child abs sum");
    assert_eq!(
        import_preflight_path(&conn, BOOK, &path, NOW_MS, TZ_CN)
            .unwrap()
            .duplicate_batch_id,
        first.batch_id
    );

    let removed = undo_import_batch(&conn, BOOK, first.batch_id).unwrap();
    assert_eq!(removed, 4);
    assert_eq!(balance(&conn, account), baseline_balance);
    assert_eq!(
        conn.query_row("SELECT COUNT(*) FROM details WHERE deleted = 0", [], |r| {
            r.get::<_, i64>(0)
        })
        .unwrap(),
        0
    );
    assert_eq!(
        conn.query_row(
            "SELECT status, deleted FROM import_batches WHERE id = ?1",
            [first.batch_id],
            |r| Ok((r.get::<_, i64>(0)?, r.get::<_, i64>(1)?))
        )
        .unwrap(),
        (2, 1)
    );
    let after_undo_pre = import_preflight_path(&conn, BOOK, &path, NOW_MS, TZ_CN).unwrap();
    assert_eq!(after_undo_pre.duplicate_batch_id, 0);

    let second = import_commit_skipping_path(
        &conn,
        BOOK,
        &path,
        NOW_MS,
        TZ_CN,
        false,
        &after_undo_pre.source_sha256,
        &[7],
    )
    .unwrap();
    assert!(second.batch_id > first.batch_id);
    assert_eq!((second.total, second.imported, second.skipped), (5, 4, 1));
    assert_eq!(balance(&conn, account), first_balance);
    let live_rows: Vec<(i32, i64, i64)> = {
        let mut stmt = conn
            .prepare(
                "SELECT from_src, COALESCE(refund_amount_cents, 0), COALESCE(import_batch_id, 0)
                 FROM details WHERE deleted = 0 ORDER BY id",
            )
            .unwrap();
        let rows = stmt
            .query_map([], |r| {
                Ok((
                    r.get::<_, i32>(0)?,
                    r.get::<_, i64>(1)?,
                    r.get::<_, i64>(2)?,
                ))
            })
            .unwrap();
        rows.map(|r| r.unwrap()).collect()
    };
    assert_eq!(live_rows.len(), 4);
    assert!(live_rows.iter().all(|(_, _, bid)| *bid == second.batch_id));
    assert_eq!(live_rows[0].1, 3000);
    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn xlsx_v2_preflight_and_skip_route_through_versioned_parser() {
    let dir = temp_dir("xlsxv2");
    let conn = seeded();
    let mut bad = v2_row(120);
    bad[1] = "坏日期".to_string();
    let good = v2_row(121);
    let mut rows: Vec<Vec<String>> = vec![
        vec![STANDARD_V2_MARKER.to_string()],
        STANDARD_V2_HEADER_LINE
            .split(',')
            .map(str::to_string)
            .collect::<Vec<String>>(),
        bad.to_vec(),
        good.to_vec(),
    ];
    let bytes = build_xlsx_bytes(&rows);
    let path = write_file(&dir, "v2.xlsx", &bytes);
    let pre = import_preflight_path(&conn, BOOK, &path, NOW_MS, TZ_CN).unwrap();
    assert_eq!(pre.format_version, "v2");
    assert_eq!(
        (
            pre.total,
            pre.valid_rows,
            pre.needs_mapping_rows,
            pre.invalid_rows
        ),
        (2, 1, 0, 1)
    );
    assert_conserved(&pre);
    assert_eq!(pre.issues.len(), 1);
    assert_eq!(
        (pre.issues[0].line, pre.issues[0].code.as_str()),
        (3, "date_invalid")
    );
    let report = import_commit_skipping_path(
        &conn,
        BOOK,
        &path,
        NOW_MS,
        TZ_CN,
        false,
        &pre.source_sha256,
        &[3],
    )
    .unwrap();
    assert_eq!((report.total, report.imported, report.skipped), (2, 1, 1));
    assert_eq!(count(&conn, "details"), 1);
    rows.clear();
    std::fs::remove_dir_all(&dir).unwrap();
}
