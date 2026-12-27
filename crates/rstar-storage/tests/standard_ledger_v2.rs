//! standard-ledger-v2 导出/导入/往返、版本拒绝、导出前预检与批次撤销回归（ADR-0095）。

#![allow(clippy::unwrap_used, clippy::expect_used)]

use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};

use rstar_core::{detail_type, source};
use rstar_storage::csvio::{
    export_book_range_to_path_outcome, export_book_to_path_outcome, export_book_to_string,
    import_book_from_path_with, import_book_from_str_with, undo_import_batch, HEADER,
};
use rstar_storage::export_preflight::{export_preflight, ExportScope};
use rstar_storage::photo_export_package::{
    build_photo_export_snapshot, run_photo_export, PhotoExportHooks, PhotoExportOptions,
};
use rstar_storage::repo::{Account, AccountRepo, Detail, DetailRepo, MemberRepo};
use rstar_storage::tabular_import::ImportReport;
use rstar_storage::tabular_v2::{
    LedgerVersion, STANDARD_V2_HEADERS, STANDARD_V2_HEADER_LINE, STANDARD_V2_MARKER,
};
use rstar_storage::xlsx_export::{export_book_xlsx, export_book_xlsx_outcome};
use rstar_storage::xlsx_import::{
    import_xlsx_path, parse_standard_xlsx_bytes, parse_standard_xlsx_versioned,
};
use rstar_storage::{open_memory, seed, StorageError};
use rusqlite::Connection;
use zip::write::SimpleFileOptions;
use zip::{CompressionMethod, ZipWriter};

const BOOK: i64 = 1;
const TZ_CN: i64 = 8 * 3_600_000;
const TZ_NY: i64 = -5 * 3_600_000;
const NOW_MS: i64 = 1_786_761_000_000;

static SEQ: AtomicUsize = AtomicUsize::new(0);

fn temp_dir(tag: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!(
        "rstar-v2-{tag}-{}-{}",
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

fn category_named(conn: &Connection, dtype: i32, name: &str) -> (i64, i64) {
    conn.query_row(
        "SELECT g.id, c.id FROM type_groups g
         JOIN categories c ON c.group_id = g.id
         WHERE g.book_id = ?1 AND g.detail_type = ?2 AND c.name = ?3 LIMIT 1",
        rusqlite::params![BOOK, dtype, name],
        |r| Ok((r.get(0)?, r.get(1)?)),
    )
    .unwrap()
}

fn first_category(conn: &Connection, dtype: i32) -> (i64, i64) {
    conn.query_row(
        "SELECT g.id, c.id FROM type_groups g
         JOIN categories c ON c.group_id = g.id
         WHERE g.book_id = ?1 AND g.detail_type = ?2 ORDER BY g.id, c.id LIMIT 1",
        rusqlite::params![BOOK, dtype],
        |r| Ok((r.get(0)?, r.get(1)?)),
    )
    .unwrap()
}

fn add_account(conn: &Connection, name: &str) -> i64 {
    AccountRepo::new(conn)
        .insert(&Account {
            book_id: BOOK,
            name: name.to_string(),
            kind: 1,
            ..Default::default()
        })
        .unwrap()
}

fn add_custom_category(conn: &Connection, dtype: i32, group_id: i64, name: &str) -> i64 {
    conn.execute(
        "INSERT INTO categories(book_id, detail_type, group_id, icon, name, sort, use_count)
         VALUES (?1, ?2, ?3, 'x', ?4, 0, 0)",
        rusqlite::params![BOOK, dtype, group_id, name],
    )
    .unwrap();
    conn.last_insert_rowid()
}

fn enable_usd(conn: &Connection) -> i64 {
    let id: i64 = conn
        .query_row(
            "SELECT id FROM currencies WHERE UPPER(code) = 'USD'",
            [],
            |r| r.get(0),
        )
        .unwrap();
    conn.execute(
        "UPDATE currencies SET use = 1, deleted = 0, decimals = 2, decimals_unknown = 0,
         rate_x1000 = 7123, rate_e8 = 712_300_000, rate_source = 'manual' WHERE id = ?1",
        [id],
    )
    .unwrap();
    id
}

fn insert(conn: &Connection, detail: Detail) -> i64 {
    DetailRepo::new(conn).insert(&detail).unwrap()
}

fn recalc(conn: &Connection, account_id: i64) {
    AccountRepo::new(conn).recalc_balance(account_id).unwrap();
}

fn balance(conn: &Connection, account_id: i64) -> i64 {
    conn.query_row(
        "SELECT balance_cents FROM accounts WHERE id = ?1",
        [account_id],
        |r| r.get(0),
    )
    .unwrap()
}

fn expense(conn: &Connection, time_ms: i64, amount_cents: i64, remark: &str) -> Detail {
    let (g, c) = first_category(conn, detail_type::EXPENSE);
    Detail {
        book_id: BOOK,
        detail_type: detail_type::EXPENSE,
        time_ms,
        amount_cents,
        group_id: Some(g),
        category_id: Some(c),
        account_id: Some(seed::DEFAULT_ACCOUNT_ID),
        remark: Some(remark.to_string()),
        last_update_ms: time_ms,
        ..Default::default()
    }
}

fn row_key(n: u64) -> String {
    format!("h2:{n:064x}")
}

fn import_key(n: u64) -> String {
    format!("h1:{n:064x}")
}

fn v2_row() -> [String; 29] {
    let mut r: [String; 29] = std::array::from_fn(|_| String::new());
    r[0] = "支出".to_string();
    r[1] = "2026-11-01 08:00:00".to_string();
    r[2] = "餐饮".to_string();
    r[3] = "早餐".to_string();
    r[4] = "10.00".to_string();
    r[5] = "现金".to_string();
    r[18] = "普通".to_string();
    r
}

fn v2_csv(rows: &[[String; 29]]) -> String {
    v2_csv_with_header(rows, STANDARD_V2_HEADER_LINE)
}

fn v2_csv_with_header(rows: &[[String; 29]], header: &str) -> String {
    let mut s = format!("{STANDARD_V2_MARKER}\r\n{header}\r\n");
    for r in rows {
        s.push_str(&r.join(","));
        s.push_str("\r\n");
    }
    s
}

fn v2_csv_raw(rows: &[Vec<String>]) -> String {
    let mut s = format!("{STANDARD_V2_MARKER}\r\n{STANDARD_V2_HEADER_LINE}\r\n");
    for r in rows {
        s.push_str(&r.join(","));
        s.push_str("\r\n");
    }
    s
}

fn import_v2(conn: &Connection, text: &str) -> Result<ImportReport, StorageError> {
    import_book_from_str_with(conn, BOOK, TZ_CN, text, "v2.csv", NOW_MS, false)
}

fn import_v2_allow_dup(conn: &Connection, text: &str) -> Result<ImportReport, StorageError> {
    import_book_from_str_with(conn, BOOK, TZ_CN, text, "v2.csv", NOW_MS, true)
}

fn err_text(result: Result<impl std::fmt::Debug, StorageError>) -> String {
    result.expect_err("expected error").to_string()
}

fn assert_err_contains(result: Result<impl std::fmt::Debug, StorageError>, needle: &str) {
    let text = err_text(result);
    assert!(text.contains(needle), "expected `{needle}`, got `{text}`");
}

fn count_details(conn: &Connection) -> i64 {
    conn.query_row("SELECT COUNT(*) FROM details", [], |r| r.get(0))
        .unwrap()
}

fn config_count(conn: &Connection) -> i64 {
    conn.query_row("SELECT COUNT(*) FROM configs", [], |r| r.get(0))
        .unwrap()
}

fn export_csv_blocked(conn: &Connection, dir: &Path, code: &str) {
    let csv_path = dir.join("block.csv");
    let xlsx_path = dir.join("block.xlsx");
    assert_err_contains(
        export_book_to_path_outcome(conn, BOOK, TZ_CN, &csv_path),
        &format!("EXPORT_ERR:{code}"),
    );
    assert_err_contains(
        export_book_xlsx_outcome(conn, BOOK, 0, 0, TZ_CN, &xlsx_path),
        &format!("EXPORT_ERR:{code}"),
    );
    assert_err_contains(
        export_preflight(conn, BOOK, 0, 0, ExportScope::Csv),
        &format!("EXPORT_ERR:{code}"),
    );
    assert!(!csv_path.exists(), "blocking export must leave no CSV file");
    assert!(
        !xlsx_path.exists(),
        "blocking export must leave no XLSX file"
    );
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

#[test]
fn default_v1_export_stays_18_columns_and_has_no_v2_marker() {
    let conn = seeded();
    let account2 = add_account(&conn, "招商银行");
    let (inc_g, inc_c) = first_category(&conn, detail_type::INCOME);
    let (bor_g, bor_c) = first_category(&conn, detail_type::BORROW);
    let member = MemberRepo::new(&conn)
        .insert(&rstar_storage::repo::Member {
            book_id: BOOK,
            name: "张三".to_string(),
            ..Default::default()
        })
        .unwrap();
    insert(&conn, expense(&conn, NOW_MS, 1000, "普通支出"));
    insert(
        &conn,
        Detail {
            book_id: BOOK,
            detail_type: detail_type::INCOME,
            time_ms: NOW_MS + 1000,
            amount_cents: 2000,
            group_id: Some(inc_g),
            category_id: Some(inc_c),
            account_id: Some(seed::DEFAULT_ACCOUNT_ID),
            remark: Some("普通收入".into()),
            ..Default::default()
        },
    );
    insert(
        &conn,
        Detail {
            book_id: BOOK,
            detail_type: detail_type::TRANSFER,
            time_ms: NOW_MS + 2000,
            amount_cents: 5000,
            account_id: Some(seed::DEFAULT_ACCOUNT_ID),
            target_account_id: Some(account2),
            remark: Some("普通转账".into()),
            ..Default::default()
        },
    );
    let borrow_id = insert(
        &conn,
        Detail {
            book_id: BOOK,
            detail_type: detail_type::BORROW,
            time_ms: NOW_MS + 3000,
            amount_cents: 8000,
            group_id: Some(bor_g),
            category_id: Some(bor_c),
            account_id: Some(seed::DEFAULT_ACCOUNT_ID),
            remark: Some("普通借贷".into()),
            ..Default::default()
        },
    );
    MemberRepo::new(&conn)
        .set_detail_counterparty(borrow_id, Some(member))
        .unwrap();

    let dir = temp_dir("default-v1");
    let csv_path = dir.join("v1.csv");
    let xlsx_path = dir.join("v1.xlsx");
    let outcome = export_book_to_path_outcome(&conn, BOOK, TZ_CN, &csv_path).unwrap();
    assert_eq!(outcome.rows, 4);
    assert_eq!(outcome.preflight.format_version, "v1");
    assert!(!outcome.preflight.needs_v2);
    assert!(outcome.preflight.v2_reasons.is_empty());
    assert!(outcome.preflight.reimportable);
    assert!(outcome.preflight.issues.is_empty());
    let text = std::fs::read_to_string(&csv_path).unwrap();
    let body = text.strip_prefix('\u{feff}').unwrap_or(&text);
    assert!(body.starts_with(HEADER));
    assert!(!body.contains(STANDARD_V2_MARKER));
    assert_eq!(body.lines().filter(|l| !l.is_empty()).count(), 5);

    let x_outcome = export_book_xlsx_outcome(&conn, BOOK, 0, 0, TZ_CN, &xlsx_path).unwrap();
    assert_eq!(x_outcome.rows, 4);
    assert_eq!(x_outcome.preflight.format_version, "v1");
    assert_eq!(
        export_book_xlsx(&conn, BOOK, 0, 0, TZ_CN, &dir.join("v1-2.xlsx")).unwrap(),
        4
    );
    let (string, n) = export_book_to_string(&conn, BOOK, TZ_CN).unwrap();
    assert_eq!(n, 4);
    assert!(string.starts_with('\u{feff}'));
    assert!(string.contains(HEADER));
}

#[test]
fn warning_aggregation_plaintext_import_key_omitted_and_export_succeeds() {
    let conn = seeded();
    let account2 = add_account(&conn, "招商银行");
    let (g, c) = first_category(&conn, detail_type::EXPENSE);
    // 转账残留分类 -> warning；不触发 v2。
    insert(
        &conn,
        Detail {
            book_id: BOOK,
            detail_type: detail_type::TRANSFER,
            time_ms: NOW_MS,
            amount_cents: 5000,
            group_id: Some(g),
            category_id: Some(c),
            account_id: Some(seed::DEFAULT_ACCOUNT_ID),
            target_account_id: Some(account2),
            remark: Some("转账残留分类".into()),
            ..Default::default()
        },
    );
    // 非转账缺小类 -> warning。
    insert(
        &conn,
        Detail {
            book_id: BOOK,
            detail_type: detail_type::EXPENSE,
            time_ms: NOW_MS + 1000,
            amount_cents: 1000,
            group_id: Some(g),
            category_id: None,
            account_id: Some(seed::DEFAULT_ACCOUNT_ID),
            remark: Some("缺小类".into()),
            ..Default::default()
        },
    );
    // 旧明文键 + fee_included -> 触发 v2，旧明文键不导出且 warning。
    insert(
        &conn,
        Detail {
            book_id: BOOK,
            detail_type: detail_type::EXPENSE,
            time_ms: NOW_MS + 2000,
            amount_cents: 2000,
            group_id: Some(g),
            category_id: Some(c),
            account_id: Some(seed::DEFAULT_ACCOUNT_ID),
            remark: Some("明文键行".into()),
            fee_included: true,
            import_row_key: Some("app_key:order123".into()),
            ..Default::default()
        },
    );

    let dir = temp_dir("warnings");
    let path = dir.join("warn.csv");
    let outcome = export_book_to_path_outcome(&conn, BOOK, TZ_CN, &path).unwrap();
    assert_eq!(outcome.preflight.format_version, "v2");
    assert!(outcome.preflight.needs_v2);
    assert_eq!(
        outcome.preflight.v2_reasons,
        vec!["v2_trigger_fee_included"]
    );
    assert!(outcome.preflight.reimportable);
    assert!(!outcome.preflight.issues_truncated);
    let issue = |code: &str| {
        outcome
            .preflight
            .issues
            .iter()
            .find(|i| i.code == code)
            .unwrap_or_else(|| panic!("missing warning {code}: {:?}", outcome.preflight.issues))
    };
    assert_eq!(issue("export_transfer_category_ignored").count, 1);
    assert_eq!(issue("export_category_missing").count, 1);
    assert_eq!(issue("export_import_key_plaintext_omitted").count, 1);
    for item in &outcome.preflight.issues {
        assert_eq!(item.severity, "warning");
        assert_eq!(item.reason, item.code);
        assert!(!item.reason.contains("order123"));
    }
    let text = std::fs::read_to_string(&path).unwrap();
    assert!(!text.contains("order123"));
    assert!(!text.contains("app_key"));
    let body = text.strip_prefix('\u{feff}').unwrap_or(&text);
    let lines: Vec<&str> = body.lines().filter(|l| !l.is_empty()).collect();
    assert_eq!(lines[0], STANDARD_V2_MARKER);
    assert_eq!(lines[1], STANDARD_V2_HEADER_LINE);
    assert_eq!(lines.len(), 5);
    // 转账行分类列留空；明文键行第 28 列（导入键）留空。
    let transfer_cells: Vec<&str> = lines[2].split(',').collect();
    assert_eq!(transfer_cells[2], "");
    assert_eq!(transfer_cells[3], "");
    let plaintext_cells: Vec<&str> = lines[4].split(',').collect();
    assert_eq!(plaintext_cells[27], "");
    assert_eq!(plaintext_cells[28], "否");
}

#[test]
fn refund_group_v2_roundtrip_batch_attribution_undo_and_reimport() {
    let conn = seeded();
    let parent = insert(
        &conn,
        Detail {
            refund_amount_cents: Some(1000),
            ..expense(&conn, NOW_MS, 10_000, "退款父单")
        },
    );
    let child = insert(
        &conn,
        Detail {
            book_id: BOOK,
            detail_type: detail_type::SYSTEM,
            from_src: source::REFUND,
            time_ms: NOW_MS + 1000,
            amount_cents: 1000,
            account_id: Some(seed::DEFAULT_ACCOUNT_ID),
            refund_parent_id: Some(parent),
            remark: Some("退款子单".into()),
            ..Default::default()
        },
    );
    let diff = insert(
        &conn,
        Detail {
            book_id: BOOK,
            detail_type: detail_type::EXPENSE,
            from_src: source::REFUND,
            time_ms: NOW_MS + 2000,
            amount_cents: 200,
            account_id: Some(seed::DEFAULT_ACCOUNT_ID),
            refund_parent_id: Some(parent),
            remark: None,
            ..Default::default()
        },
    );
    recalc(&conn, seed::DEFAULT_ACCOUNT_ID);
    let src_balance = balance(&conn, seed::DEFAULT_ACCOUNT_ID);

    let dir = temp_dir("refund-roundtrip");
    let path = dir.join("refund.csv");
    let outcome = export_book_to_path_outcome(&conn, BOOK, TZ_CN, &path).unwrap();
    assert_eq!(outcome.rows, 3);
    assert_eq!(outcome.preflight.format_version, "v2");
    assert!(outcome.preflight.needs_v2);
    assert_eq!(
        outcome.preflight.v2_reasons,
        vec!["v2_trigger_refund", "v2_trigger_refund_diff"]
    );
    assert!(outcome.preflight.issues.is_empty());
    assert!(outcome.preflight.reimportable);

    let text = std::fs::read_to_string(&path).unwrap();
    let body = text.strip_prefix('\u{feff}').unwrap_or(&text);
    let lines: Vec<&str> = body.lines().filter(|l| !l.is_empty()).collect();
    assert_eq!(lines[0], STANDARD_V2_MARKER);
    assert_eq!(lines[1], STANDARD_V2_HEADER_LINE);
    assert_eq!(lines.len(), 5);
    let parent_cells: Vec<&str> = lines[2].split(',').collect();
    let child_cells: Vec<&str> = lines[3].split(',').collect();
    let diff_cells: Vec<&str> = lines[4].split(',').collect();
    assert_eq!(parent_cells.len(), 29);
    assert_eq!(parent_cells[18], "普通");
    assert_eq!(parent_cells[28], "否");
    assert_eq!(child_cells[18], "退款子单");
    assert_eq!(child_cells[0], "支出");
    assert_eq!(child_cells[4], "10.00");
    assert_eq!(child_cells[20], parent_cells[19]);
    assert_eq!(child_cells[28], "");
    assert_eq!(diff_cells[18], "退款差额");
    assert_eq!(diff_cells[4], "2.00");
    assert_eq!(diff_cells[20], parent_cells[19]);
    assert_eq!(diff_cells[28], "");

    // 导入到新库：父/子/差额同批，父 refund_amount 重算。
    let dst = seeded();
    let report = import_v2(&dst, &text).unwrap();
    assert_eq!(report.total, 3);
    assert_eq!(report.imported, 3);
    assert_eq!(report.skipped, 0);
    assert!(report.issues.is_empty());
    let batch_id = report.batch_id;
    let rows = DetailRepo::new(&dst)
        .list_by_range(BOOK, 0, i64::MAX)
        .unwrap();
    assert_eq!(rows.len(), 3);
    let dst_parent = rows.iter().find(|d| d.from_src == source::IMPORT).unwrap();
    assert_eq!(dst_parent.detail_type, detail_type::EXPENSE);
    assert_eq!(dst_parent.amount_cents, 10_000);
    assert_eq!(dst_parent.refund_amount_cents, Some(1000));
    assert_eq!(dst_parent.import_batch_id, Some(batch_id));
    assert!(!dst_parent.is_reimburse);
    let dst_child = rows
        .iter()
        .find(|d| d.from_src == source::REFUND && d.detail_type == detail_type::SYSTEM)
        .unwrap();
    assert_eq!(dst_child.amount_cents, 1000);
    assert_eq!(dst_child.refund_parent_id, Some(dst_parent.id));
    assert_eq!(dst_child.import_batch_id, Some(batch_id));
    assert_eq!(dst_child.remark.as_deref(), Some("退款子单"));
    let dst_diff = rows
        .iter()
        .find(|d| d.from_src == source::REFUND && d.detail_type == detail_type::EXPENSE)
        .unwrap();
    assert_eq!(dst_diff.amount_cents, 200);
    assert_eq!(dst_diff.refund_parent_id, Some(dst_parent.id));
    assert_eq!(dst_diff.import_batch_id, Some(batch_id));
    assert_eq!(dst_diff.remark.as_deref(), Some("退款差额"));
    assert_eq!(balance(&dst, seed::DEFAULT_ACCOUNT_ID), src_balance);

    // 撤销：本批全部行（含 from_src=5）软删，批次结束，余额回基线。
    assert_eq!(undo_import_batch(&dst, BOOK, batch_id).unwrap(), 3);
    let live: i64 = dst
        .query_row(
            "SELECT COUNT(*) FROM details WHERE book_id = ?1 AND deleted = 0",
            [BOOK],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(live, 0);
    let deleted_in_batch: i64 = dst
        .query_row(
            "SELECT COUNT(*) FROM details WHERE import_batch_id = ?1 AND deleted = 1",
            [batch_id],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(deleted_in_batch, 3);
    let (status, deleted): (i64, i64) = dst
        .query_row(
            "SELECT status, deleted FROM import_batches WHERE id = ?1",
            [batch_id],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .unwrap();
    assert_eq!((status, deleted), (2, 1));
    assert_eq!(balance(&dst, seed::DEFAULT_ACCOUNT_ID), 0);

    // 撤销后同文件可重导：新 batch_id、同明细/余额。
    let second = import_v2(&dst, &text).unwrap();
    assert_eq!(second.imported, 3);
    assert_ne!(second.batch_id, batch_id);
    assert_eq!(balance(&dst, seed::DEFAULT_ACCOUNT_ID), src_balance);
    let live_rows = DetailRepo::new(&dst)
        .list_by_range(BOOK, 0, i64::MAX)
        .unwrap();
    assert_eq!(live_rows.len(), 3);
    assert!(live_rows
        .iter()
        .all(|d| d.import_batch_id == Some(second.batch_id)));
    // 活跃批次重复导入仍被文件指纹拦截。
    assert_err_contains(import_v2(&dst, &text), "CSV_ERR:duplicate");
    let _ = (child, diff);
}

#[test]
fn is_reimburse_trigger_matrix_and_roundtrip_normalizes_residual_bx() {
    let conn = seeded();
    let account2 = add_account(&conn, "招商银行");
    let (exp_g, exp_c) = first_category(&conn, detail_type::EXPENSE);
    let (bor_g, bor_c) = category_named(&conn, detail_type::BORROW, "借入");
    let push_exp = |remark: &str, bx: i32, is_reimburse: bool| {
        insert(
            &conn,
            Detail {
                book_id: BOOK,
                detail_type: detail_type::EXPENSE,
                time_ms: NOW_MS,
                amount_cents: 1000,
                group_id: Some(exp_g),
                category_id: Some(exp_c),
                account_id: Some(seed::DEFAULT_ACCOUNT_ID),
                bx_state: bx,
                is_reimburse,
                remark: Some(remark.to_string()),
                ..Default::default()
            },
        );
    };
    push_exp("exp_mismatch_pending", 1, false);
    push_exp("exp_mismatch_flag", 0, true);
    for (remark, bx, is_reimburse) in [("xfer_bx1_flag1", 1, true), ("xfer_bx2_flag0", 2, false)] {
        insert(
            &conn,
            Detail {
                book_id: BOOK,
                detail_type: detail_type::TRANSFER,
                time_ms: NOW_MS + 1000,
                amount_cents: 5000,
                account_id: Some(seed::DEFAULT_ACCOUNT_ID),
                target_account_id: Some(account2),
                bx_state: bx,
                is_reimburse,
                remark: Some(remark.to_string()),
                ..Default::default()
            },
        );
    }
    for (remark, bx, is_reimburse) in [
        ("borrow_bx1_flag1", 1, true),
        ("borrow_bx2_flag0", 2, false),
    ] {
        insert(
            &conn,
            Detail {
                book_id: BOOK,
                detail_type: detail_type::BORROW,
                time_ms: NOW_MS + 2000,
                amount_cents: 8000,
                group_id: Some(bor_g),
                category_id: Some(bor_c),
                account_id: Some(seed::DEFAULT_ACCOUNT_ID),
                bx_state: bx,
                is_reimburse,
                remark: Some(remark.to_string()),
                ..Default::default()
            },
        );
    }
    recalc(&conn, seed::DEFAULT_ACCOUNT_ID);
    recalc(&conn, account2);
    let src_bal1 = balance(&conn, seed::DEFAULT_ACCOUNT_ID);
    let src_bal2 = balance(&conn, account2);

    let dir = temp_dir("reimburse");
    let path = dir.join("reimburse.csv");
    let outcome = export_book_to_path_outcome(&conn, BOOK, TZ_CN, &path).unwrap();
    assert_eq!(outcome.preflight.format_version, "v2");
    assert_eq!(
        outcome.preflight.v2_reasons,
        vec!["v2_trigger_is_reimburse"]
    );
    let text = std::fs::read_to_string(&path).unwrap();
    let body = text.strip_prefix('\u{feff}').unwrap_or(&text);
    let lines: Vec<&str> = body.lines().filter(|l| !l.is_empty()).collect();
    assert_eq!(lines.len(), 8);
    let cells: Vec<Vec<&str>> = lines[2..].iter().map(|l| l.split(',').collect()).collect();
    // 顺序：两个支出、两个转账、两个借贷。
    assert_eq!(cells[0][7], "待报销");
    assert_eq!(cells[0][28], "否");
    assert_eq!(cells[1][7], "");
    assert_eq!(cells[1][28], "是");
    for idx in [2usize, 3] {
        assert_eq!(cells[idx][7], "", "transfer 报销列必须留空");
    }
    assert_eq!(cells[2][28], "是");
    assert_eq!(cells[3][28], "否");
    for idx in [4usize, 5] {
        assert_eq!(cells[idx][7], "", "borrow 报销列必须留空");
    }
    assert_eq!(cells[4][28], "是");
    assert_eq!(cells[5][28], "否");

    let dst = seeded();
    let account2_dst: i64 = dst
        .query_row(
            "SELECT id FROM accounts WHERE book_id = ?1 AND name = '招商银行'",
            [BOOK],
            |r| r.get(0),
        )
        .unwrap_or_else(|_| add_account(&dst, "招商银行"));
    let report = import_v2(&dst, &text).unwrap();
    assert_eq!(report.imported, 6);
    let rows = DetailRepo::new(&dst)
        .list_by_range(BOOK, 0, i64::MAX)
        .unwrap();
    let by_remark = |remark: &str| {
        rows.iter()
            .find(|d| d.remark.as_deref() == Some(remark))
            .unwrap()
    };
    assert_eq!(by_remark("exp_mismatch_pending").bx_state, 1);
    assert!(!by_remark("exp_mismatch_pending").is_reimburse);
    assert_eq!(by_remark("exp_mismatch_flag").bx_state, 0);
    assert!(by_remark("exp_mismatch_flag").is_reimburse);
    for (remark, is_reimburse) in [
        ("xfer_bx1_flag1", true),
        ("xfer_bx2_flag0", false),
        ("borrow_bx1_flag1", true),
        ("borrow_bx2_flag0", false),
    ] {
        let row = by_remark(remark);
        assert_eq!(row.bx_state, 0, "{remark} 残留 bx_state 应归一为 0");
        assert_eq!(row.is_reimburse, is_reimburse, "{remark}");
    }
    assert_eq!(balance(&dst, seed::DEFAULT_ACCOUNT_ID), src_bal1);
    assert_eq!(balance(&dst, account2_dst), src_bal2);
}

#[test]
fn combo_loan_target_due_fee_import_key_v2_roundtrip() {
    let conn = seeded();
    let account2 = add_account(&conn, "招商银行");
    let (bor_g, _) = first_category(&conn, detail_type::BORROW);
    let custom_cat = add_custom_category(&conn, detail_type::BORROW, bor_g, "自定义借贷");
    let (exp_g, exp_c) = first_category(&conn, detail_type::EXPENSE);
    let first_combo = insert(
        &conn,
        Detail {
            book_id: BOOK,
            detail_type: detail_type::EXPENSE,
            time_ms: NOW_MS,
            amount_cents: 1000,
            group_id: Some(exp_g),
            category_id: Some(exp_c),
            account_id: Some(seed::DEFAULT_ACCOUNT_ID),
            combo_name: Some("组合A".into()),
            remark: Some("组合一".into()),
            ..Default::default()
        },
    );
    let second_combo = insert(
        &conn,
        Detail {
            book_id: BOOK,
            detail_type: detail_type::EXPENSE,
            time_ms: NOW_MS + 1000,
            amount_cents: 2000,
            group_id: Some(exp_g),
            category_id: Some(exp_c),
            account_id: Some(account2),
            combo_group_id: Some(first_combo),
            combo_name: Some("组合A".into()),
            remark: Some("组合二".into()),
            ..Default::default()
        },
    );
    conn.execute(
        "UPDATE details SET combo_group_id = ?1 WHERE id = ?1",
        [first_combo],
    )
    .unwrap();
    let h1_key = import_key(42);
    let due_ms = NOW_MS + 30 * 86_400_000;
    insert(
        &conn,
        Detail {
            book_id: BOOK,
            detail_type: detail_type::BORROW,
            time_ms: NOW_MS + 2000,
            amount_cents: 50_000,
            group_id: Some(bor_g),
            category_id: Some(custom_cat),
            account_id: Some(seed::DEFAULT_ACCOUNT_ID),
            target_account_id: Some(account2),
            target_amount_cents: Some(12_345),
            loan_role: Some("lend_out".into()),
            due_date_ms: Some(due_ms),
            fee_included: true,
            import_row_key: Some(h1_key.clone()),
            remark: Some("自定义借贷".into()),
            ..Default::default()
        },
    );
    insert(
        &conn,
        Detail {
            book_id: BOOK,
            detail_type: detail_type::TRANSFER,
            time_ms: NOW_MS + 3000,
            amount_cents: 5000,
            account_id: Some(seed::DEFAULT_ACCOUNT_ID),
            target_account_id: Some(account2),
            target_amount_cents: Some(6000),
            remark: Some("双端转账".into()),
            ..Default::default()
        },
    );
    recalc(&conn, seed::DEFAULT_ACCOUNT_ID);
    recalc(&conn, account2);
    let src_bal1 = balance(&conn, seed::DEFAULT_ACCOUNT_ID);
    let src_bal2 = balance(&conn, account2);

    let dir = temp_dir("combo-fields");
    let path = dir.join("v2.csv");
    let outcome = export_book_to_path_outcome(&conn, BOOK, TZ_CN, &path).unwrap();
    assert_eq!(outcome.rows, 4);
    assert_eq!(outcome.preflight.format_version, "v2");
    assert_eq!(
        outcome.preflight.v2_reasons,
        vec![
            "v2_trigger_loan_role",
            "v2_trigger_target_amount",
            "v2_trigger_combo",
            "v2_trigger_due_date",
            "v2_trigger_fee_included",
            "v2_trigger_import_key",
        ]
    );
    let loan_warn = outcome
        .preflight
        .issues
        .iter()
        .find(|i| i.code == "v2_trigger_loan_role")
        .unwrap();
    assert_eq!(loan_warn.severity, "warning");
    assert_eq!(loan_warn.count, 1);
    assert!(outcome.preflight.reimportable);

    let text = std::fs::read_to_string(&path).unwrap();
    let body = text.strip_prefix('\u{feff}').unwrap_or(&text);
    let lines: Vec<&str> = body.lines().filter(|l| !l.is_empty()).collect();
    let cells: Vec<Vec<&str>> = lines[2..].iter().map(|l| l.split(',').collect()).collect();
    // 组合两行同组键同组名。
    assert!(cells[0][21].starts_with("c2:"));
    assert_eq!(cells[0][21], cells[1][21]);
    assert_eq!(cells[0][22], "组合A");
    assert_eq!(cells[1][22], "组合A");
    // 借贷新字段。
    assert_eq!(cells[2][23], "借出");
    assert_eq!(cells[2][24], "123.45");
    assert_eq!(cells[2][26], "是");
    assert_eq!(cells[2][27], h1_key);
    assert_eq!(cells[2][28], "否");
    // 转账对方金额。
    assert_eq!(cells[3][24], "60.00");

    let dst = seeded();
    let account2_dst = add_account(&dst, "招商银行");
    let (dst_bor_g, _) = first_category(&dst, detail_type::BORROW);
    add_custom_category(&dst, detail_type::BORROW, dst_bor_g, "自定义借贷");
    let report = import_v2(&dst, &text).unwrap();
    assert_eq!(report.imported, 4);
    let rows = DetailRepo::new(&dst)
        .list_by_range(BOOK, 0, i64::MAX)
        .unwrap();
    let combo_rows: Vec<&Detail> = rows
        .iter()
        .filter(|d| d.remark.as_deref() == Some("组合一") || d.remark.as_deref() == Some("组合二"))
        .collect();
    assert_eq!(combo_rows.len(), 2);
    let anchor = combo_rows
        .iter()
        .find(|d| d.remark.as_deref() == Some("组合一"))
        .unwrap()
        .id;
    for row in &combo_rows {
        assert_eq!(row.combo_group_id, Some(anchor));
        assert_eq!(row.combo_name.as_deref(), Some("组合A"));
    }
    let _ = second_combo;
    let loan = rows
        .iter()
        .find(|d| d.remark.as_deref() == Some("自定义借贷"))
        .unwrap();
    assert_eq!(loan.detail_type, detail_type::BORROW);
    assert_eq!(loan.loan_role.as_deref(), Some("lend_out"));
    assert_eq!(loan.target_amount_cents, Some(12_345));
    assert_eq!(loan.due_date_ms, Some(due_ms));
    assert!(loan.fee_included);
    assert_eq!(loan.import_row_key.as_deref(), Some(h1_key.as_str()));
    let xfer = rows
        .iter()
        .find(|d| d.remark.as_deref() == Some("双端转账"))
        .unwrap();
    assert_eq!(xfer.target_amount_cents, Some(6000));
    assert_eq!(balance(&dst, seed::DEFAULT_ACCOUNT_ID), src_bal1);
    assert_eq!(balance(&dst, account2_dst), src_bal2);
}

#[test]
fn import_key_duplicate_conflict_soft_delete_reimport() {
    let conn = seeded();
    let mut r = v2_row();
    r[19] = row_key(1);
    r[27] = import_key(1);
    let file1 = v2_csv(&[r.clone()]);
    let report = import_v2(&conn, &file1).unwrap();
    assert_eq!(report.imported, 1);
    assert_eq!(count_details(&conn), 1);

    // 同文件重复（活跃指纹）默认拒绝；allow_duplicate 仍受导入键冲突拦截。
    assert_err_contains(import_v2(&conn, &file1), "CSV_ERR:duplicate");
    assert_err_contains(
        import_v2_allow_dup(&conn, &file1),
        "CSV_ERR:import_key_conflict",
    );
    assert_eq!(count_details(&conn), 1);

    // 不同文件（不同备注/字节）但同 h1 键 -> 冲突。
    let mut r2 = r.clone();
    r2[12] = "另一文件".to_string();
    assert_err_contains(
        import_v2(&conn, &v2_csv(&[r2])),
        "CSV_ERR:import_key_conflict",
    );
    assert_eq!(count_details(&conn), 1);

    // 同文件内重复导入键 -> 结构/业务整单拒。
    let mut d1 = v2_row();
    d1[19] = row_key(2);
    d1[27] = import_key(2);
    let mut d2 = v2_row();
    d2[19] = row_key(3);
    d2[27] = import_key(2);
    assert_err_contains(
        import_v2(&conn, &v2_csv(&[d1, d2])),
        "CSV_ERR:v2_import_key_duplicate",
    );
    assert_eq!(count_details(&conn), 1);

    // 非法明文键 -> 整单拒。
    let mut bad = v2_row();
    bad[19] = row_key(4);
    bad[27] = "app_key:order123".to_string();
    assert_err_contains(
        import_v2(&conn, &v2_csv(&[bad])),
        "CSV_ERR:v2_import_key_invalid",
    );
    assert_eq!(count_details(&conn), 1);

    // 软删旧行不占唯一索引，同键可再次 live 入库。
    conn.execute("UPDATE details SET deleted = 1 WHERE book_id = ?1", [BOOK])
        .unwrap();
    let mut r3 = r;
    r3[12] = "软删后重导".to_string();
    let again = import_v2(&conn, &v2_csv(&[r3])).unwrap();
    assert_eq!(again.imported, 1);
    let live: i64 = conn
        .query_row(
            "SELECT COUNT(*) FROM details WHERE book_id = ?1 AND deleted = 0",
            [BOOK],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(live, 1);
    let _ = report;
}

#[test]
fn version_and_header_rejection_is_stable_and_zero_write() {
    let conn = seeded();
    assert_eq!(count_details(&conn), 0);

    // 未知版本：CSV。
    let v3 = format!("#rstar-standard-ledger-v3\r\n{HEADER}\r\n");
    assert_err_contains(
        import_v2(&conn, &v3),
        "CSV_ERR:standard_ledger_version_unsupported",
    );
    assert_eq!(count_details(&conn), 0);

    // v2 标记后缺表头 / 错列数 / 错序 / 无标记 29 列表头。
    assert_err_contains(
        import_v2(&conn, &format!("{STANDARD_V2_MARKER}\r\n")),
        "CSV_ERR:invalid_header",
    );
    let mut short_header: Vec<&str> = STANDARD_V2_HEADERS.to_vec();
    short_header.pop();
    assert_err_contains(
        import_v2(
            &conn,
            &format!("{STANDARD_V2_MARKER}\r\n{}\r\n", short_header.join(",")),
        ),
        "CSV_ERR:invalid_header",
    );
    let mut reordered: Vec<&str> = STANDARD_V2_HEADERS.to_vec();
    reordered.swap(0, 1);
    assert_err_contains(
        import_v2(
            &conn,
            &format!("{STANDARD_V2_MARKER}\r\n{}\r\n", reordered.join(",")),
        ),
        "CSV_ERR:invalid_header",
    );
    assert_err_contains(
        import_v2(&conn, &format!("{}\r\n", STANDARD_V2_HEADERS.join(","))),
        "CSV_ERR:invalid_header",
    );
    assert_eq!(count_details(&conn), 0);

    // 未知版本：XLSX。
    let dir = temp_dir("version-xlsx");
    let v3_path = dir.join("v3.xlsx");
    let v3_bytes = build_xlsx_bytes(&[
        vec!["#rstar-standard-ledger-v3".to_string()],
        STANDARD_V2_HEADERS.iter().map(|s| s.to_string()).collect(),
    ]);
    std::fs::write(&v3_path, &v3_bytes).unwrap();
    assert_err_contains(
        import_xlsx_path(&conn, BOOK, &v3_path, TZ_CN, NOW_MS, false),
        "XLSX_ERR:standard_ledger_version_unsupported",
    );
    let bad_hdr_path = dir.join("bad-hdr.xlsx");
    std::fs::write(
        &bad_hdr_path,
        build_xlsx_bytes(&[
            vec![STANDARD_V2_MARKER.to_string()],
            short_header.iter().map(|s| s.to_string()).collect(),
        ]),
    )
    .unwrap();
    assert_err_contains(
        import_xlsx_path(&conn, BOOK, &bad_hdr_path, TZ_CN, NOW_MS, false),
        "XLSX_ERR:invalid_header",
    );
    assert_eq!(count_details(&conn), 0);
}

#[test]
fn v2_structural_errors_and_row_level_rejections_zero_write() {
    let fresh = seeded();
    let base = |key: u64| {
        let mut r = v2_row();
        r[19] = row_key(key);
        r
    };

    // 列数不足。
    {
        let mut r = base(1);
        r[19] = row_key(1);
        let mut v: Vec<String> = r.to_vec();
        v.truncate(28);
        assert_err_contains(
            import_v2(&fresh, &v2_csv_raw(&[v])),
            "CSV_ERR:column_count_mismatch",
        );
    }
    // 行角色非法。
    {
        let mut r = base(1);
        r[18] = "未知".into();
        assert_err_contains(
            import_v2(&fresh, &v2_csv(&[r])),
            "CSV_ERR:v2_row_role_invalid",
        );
    }
    // 行键非法 / 重复。
    {
        let mut r = base(1);
        r[19] = "bad-key".into();
        assert_err_contains(
            import_v2(&fresh, &v2_csv(&[r])),
            "CSV_ERR:v2_row_key_invalid",
        );
        assert_err_contains(
            import_v2(&fresh, &v2_csv(&[base(1), base(1)])),
            "CSV_ERR:v2_row_key_duplicate",
        );
    }
    // 普通行带父行键。
    {
        let mut r = base(1);
        r[20] = row_key(99);
        assert_err_contains(
            import_v2(&fresh, &v2_csv(&[r])),
            "CSV_ERR:v2_parent_key_invalid",
        );
    }
    // 退款悬空父行键。
    {
        let mut refund = v2_row();
        refund[19] = row_key(2);
        refund[18] = "退款子单".into();
        refund[20] = row_key(99);
        assert_err_contains(
            import_v2(&fresh, &v2_csv(&[refund])),
            "CSV_ERR:v2_parent_key_invalid",
        );
    }
    // 退款类型与父单不一致。
    {
        let parent = base(1);
        let mut refund = v2_row();
        refund[0] = "收入".into();
        refund[19] = row_key(2);
        refund[18] = "退款子单".into();
        refund[20] = row_key(1);
        refund[4] = "-1.00".into();
        assert_err_contains(
            import_v2(&fresh, &v2_csv(&[parent, refund])),
            "CSV_ERR:v2_refund_parent_mismatch",
        );
    }
    // 退款子单符号错误。
    {
        let parent = base(1);
        let mut refund = v2_row();
        refund[19] = row_key(2);
        refund[18] = "退款子单".into();
        refund[20] = row_key(1);
        refund[4] = "-1.00".into();
        assert_err_contains(
            import_v2(&fresh, &v2_csv(&[parent, refund])),
            "CSV_ERR:v2_refund_sign_invalid",
        );
    }
    // 重复差额行。
    {
        let parent = base(1);
        let mut diff1 = v2_row();
        diff1[19] = row_key(2);
        diff1[18] = "退款差额".into();
        diff1[20] = row_key(1);
        diff1[4] = "1.00".into();
        let mut diff2 = diff1.clone();
        diff2[19] = row_key(3);
        assert_err_contains(
            import_v2(&fresh, &v2_csv(&[parent, diff1, diff2])),
            "CSV_ERR:v2_refund_duplicate_diff",
        );
    }
    // 退款累计超过父单金额。
    {
        let parent = base(1);
        let mut refund = v2_row();
        refund[19] = row_key(2);
        refund[18] = "退款子单".into();
        refund[20] = row_key(1);
        refund[4] = "10.01".into();
        assert_err_contains(
            import_v2(&fresh, &v2_csv(&[parent, refund])),
            "CSV_ERR:v2_refund_over_amount",
        );
    }
    // 退款父单填组合组键（组互斥）。
    {
        let mut parent = base(1);
        parent[21] = format!("c2:{:064x}", 1);
        parent[22] = "组合A".into();
        let mut refund = v2_row();
        refund[19] = row_key(2);
        refund[18] = "退款子单".into();
        refund[20] = row_key(1);
        refund[4] = "1.00".into();
        assert_err_contains(
            import_v2(&fresh, &v2_csv(&[parent, refund])),
            "CSV_ERR:v2_combo_invalid",
        );
    }
    // 组合键非法 / 无键有名 / 同名组键名不一致 / 退款行填组合。
    {
        let mut r = base(1);
        r[21] = "c2:bad".into();
        assert_err_contains(import_v2(&fresh, &v2_csv(&[r])), "CSV_ERR:v2_combo_invalid");

        let mut r = base(1);
        r[22] = "组合A".into();
        assert_err_contains(import_v2(&fresh, &v2_csv(&[r])), "CSV_ERR:v2_combo_invalid");

        let combo_key = format!("c2:{:064x}", 7);
        let mut a = base(1);
        a[21] = combo_key.clone();
        a[22] = "组合A".into();
        let mut b = base(2);
        b[21] = combo_key;
        b[22] = "组合B".into();
        assert_err_contains(
            import_v2(&fresh, &v2_csv(&[a, b])),
            "CSV_ERR:v2_combo_invalid",
        );

        let mut parent = base(1);
        parent[21] = format!("c2:{:064x}", 8);
        let mut refund = v2_row();
        refund[19] = row_key(2);
        refund[18] = "退款子单".into();
        refund[20] = row_key(1);
        refund[4] = "1.00".into();
        refund[21] = format!("c2:{:064x}", 9);
        assert_err_contains(
            import_v2(&fresh, &v2_csv(&[parent, refund])),
            "CSV_ERR:v2_combo_invalid",
        );
    }
    // 导入键非法 / 文件内重复 / 与现有 live 行冲突。
    {
        let mut r = base(1);
        r[27] = "app_key:order123".into();
        assert_err_contains(
            import_v2(&fresh, &v2_csv(&[r])),
            "CSV_ERR:v2_import_key_invalid",
        );
        let mut a = base(1);
        a[27] = import_key(1);
        let mut b = base(2);
        b[27] = import_key(1);
        assert_err_contains(
            import_v2(&fresh, &v2_csv(&[a, b])),
            "CSV_ERR:v2_import_key_duplicate",
        );
        let conflict_conn = seeded();
        let (g, c) = first_category(&conflict_conn, detail_type::EXPENSE);
        insert(
            &conflict_conn,
            Detail {
                book_id: BOOK,
                detail_type: detail_type::EXPENSE,
                time_ms: NOW_MS,
                amount_cents: 100,
                group_id: Some(g),
                category_id: Some(c),
                account_id: Some(seed::DEFAULT_ACCOUNT_ID),
                import_row_key: Some(import_key(1)),
                ..Default::default()
            },
        );
        let mut r = base(1);
        r[27] = import_key(1);
        assert_err_contains(
            import_v2(&conflict_conn, &v2_csv(&[r])),
            "CSV_ERR:import_key_conflict",
        );
        assert_eq!(count_details(&conflict_conn), 1);
    }
    assert_eq!(count_details(&fresh), 0);

    // 行级错误：整单拒绝报告 + 零写入。
    let row_level = |text: &str, code: &str| {
        let conn = seeded();
        let report = import_v2(&conn, text).unwrap();
        assert_eq!(report.imported, 0);
        assert!(report.skipped >= 1);
        assert!(
            report.issues.iter().any(|i| i.code == code),
            "expected issue {code}, got {:?}",
            report.issues
        );
        assert_eq!(count_details(&conn), 0);
    };
    {
        let mut r = base(1);
        r[28] = "maybe".into();
        row_level(&v2_csv(&[r]), "v2_is_reimburse_invalid");
    }
    {
        let mut r = base(1);
        r[23] = "借入".into();
        row_level(&v2_csv(&[r]), "v2_loan_role_invalid");
    }
    {
        let mut r = base(1);
        r[24] = "1.00".into();
        row_level(&v2_csv(&[r]), "v2_target_amount_not_allowed");
    }
    {
        let mut r = base(1);
        r[25] = "2026-12-31 00:00:00".into();
        row_level(&v2_csv(&[r]), "v2_due_date_not_allowed");
    }
    {
        let mut r = base(1);
        r[26] = "否".into();
        row_level(&v2_csv(&[r]), "v2_fee_included_invalid");
    }
    {
        let parent = base(1);
        let mut refund = v2_row();
        refund[19] = row_key(2);
        refund[18] = "退款子单".into();
        refund[20] = row_key(1);
        refund[4] = "1.00".into();
        refund[2] = "餐饮".into();
        row_level(&v2_csv(&[parent, refund]), "v2_refund_field_not_allowed");
    }
    {
        let parent = base(1);
        let mut refund = v2_row();
        refund[19] = row_key(2);
        refund[18] = "退款子单".into();
        refund[20] = row_key(1);
        refund[4] = "1.00".into();
        refund[10] = "未付".into();
        row_level(&v2_csv(&[parent, refund]), "paid_state_not_allowed");
    }
    {
        let parent = base(1);
        let mut refund = v2_row();
        refund[19] = row_key(2);
        refund[18] = "退款子单".into();
        refund[20] = row_key(1);
        refund[4] = "1.00".into();
        refund[28] = "是".into();
        row_level(&v2_csv(&[parent, refund]), "v2_is_reimburse_invalid");
    }
}

#[test]
fn v2_col29_is_reimburse_import_default_explicit_and_residual() {
    let conn = seeded();
    let _account2 = add_account(&conn, "招商银行");
    let mut rows = Vec::new();
    // 空 -> 按 bx_state != 0 推导。
    let mut r1 = v2_row();
    r1[19] = row_key(1);
    r1[7] = "待报销".into();
    r1[12] = "empty_pending".into();
    rows.push(r1);
    // 显式否 + 报销=待报销（原值各自保持）。
    let mut r2 = v2_row();
    r2[19] = row_key(2);
    r2[7] = "待报销".into();
    r2[28] = "否".into();
    r2[12] = "explicit_no_pending".into();
    rows.push(r2);
    // 显式是 + 报销=空。
    let mut r3 = v2_row();
    r3[19] = row_key(3);
    r3[28] = "是".into();
    r3[12] = "explicit_yes_empty".into();
    rows.push(r3);
    // 转账显式是 / 空。
    let mut r4 = v2_row();
    r4[0] = "转账".into();
    r4[2] = String::new();
    r4[3] = String::new();
    r4[6] = "招商银行".into();
    r4[19] = row_key(4);
    r4[28] = "是".into();
    r4[12] = "transfer_yes".into();
    rows.push(r4);
    let mut r5 = v2_row();
    r5[0] = "借贷".into();
    r5[2] = "借贷".into();
    r5[3] = "借入".into();
    r5[19] = row_key(5);
    r5[28] = "否".into();
    r5[12] = "borrow_no".into();
    rows.push(r5);

    let report = import_v2(&conn, &v2_csv(&rows)).unwrap();
    assert_eq!(report.imported, 5);
    let details = DetailRepo::new(&conn)
        .list_by_range(BOOK, 0, i64::MAX)
        .unwrap();
    let by_remark = |remark: &str| {
        details
            .iter()
            .find(|d| d.remark.as_deref() == Some(remark))
            .unwrap()
    };
    assert_eq!(by_remark("empty_pending").bx_state, 1);
    assert!(by_remark("empty_pending").is_reimburse);
    assert_eq!(by_remark("explicit_no_pending").bx_state, 1);
    assert!(!by_remark("explicit_no_pending").is_reimburse);
    assert_eq!(by_remark("explicit_yes_empty").bx_state, 0);
    assert!(by_remark("explicit_yes_empty").is_reimburse);
    assert_eq!(by_remark("transfer_yes").bx_state, 0);
    assert!(by_remark("transfer_yes").is_reimburse);
    assert_eq!(by_remark("borrow_no").bx_state, 0);
    assert!(!by_remark("borrow_no").is_reimburse);
}

#[test]
fn export_preflight_blocking_matrix_zero_file_and_read_only() {
    let dir = temp_dir("preflight-block");
    // 1) 软删引用 -> export_ref_deleted。
    {
        let conn = seeded();
        let (g, c) = first_category(&conn, detail_type::EXPENSE);
        insert(&conn, expense(&conn, NOW_MS, 1000, "引用被删"));
        conn.execute("UPDATE categories SET deleted = 1 WHERE id = ?1", [c])
            .unwrap();
        let before_details = count_details(&conn);
        let before_configs = config_count(&conn);
        export_csv_blocked(&conn, &dir, "export_ref_deleted");
        assert_eq!(count_details(&conn), before_details);
        assert_eq!(config_count(&conn), before_configs);
        let _ = g;
    }
    // 2) 币种不可用 -> export_currency_unusable。
    {
        let conn = seeded();
        let usd = enable_usd(&conn);
        conn.execute("UPDATE currencies SET use = 0 WHERE id = ?1", [usd])
            .unwrap();
        let (g, c) = first_category(&conn, detail_type::EXPENSE);
        insert(
            &conn,
            Detail {
                book_id: BOOK,
                detail_type: detail_type::EXPENSE,
                time_ms: NOW_MS,
                amount_cents: 7123,
                currency_id: usd,
                currency_amount_cents: Some(1000),
                currency_rate_x1000: 7123,
                group_id: Some(g),
                category_id: Some(c),
                account_id: Some(seed::DEFAULT_ACCOUNT_ID),
                ..Default::default()
            },
        );
        export_csv_blocked(&conn, &dir, "export_currency_unusable");
    }
    // 3a) 外币缺原币金额快照（NULL）-> export_currency_snapshot_missing。
    {
        let conn = seeded();
        let usd = enable_usd(&conn);
        let (g, c) = first_category(&conn, detail_type::EXPENSE);
        insert(
            &conn,
            Detail {
                book_id: BOOK,
                detail_type: detail_type::EXPENSE,
                time_ms: NOW_MS,
                amount_cents: 7123,
                currency_id: usd,
                currency_amount_cents: None,
                currency_rate_x1000: 7123,
                group_id: Some(g),
                category_id: Some(c),
                account_id: Some(seed::DEFAULT_ACCOUNT_ID),
                ..Default::default()
            },
        );
        export_csv_blocked(&conn, &dir, "export_currency_snapshot_missing");
    }
    // 3b) 外币汇率 <= 0 -> export_currency_snapshot_missing。
    {
        let conn = seeded();
        let usd = enable_usd(&conn);
        let (g, c) = first_category(&conn, detail_type::EXPENSE);
        insert(
            &conn,
            Detail {
                book_id: BOOK,
                detail_type: detail_type::EXPENSE,
                time_ms: NOW_MS,
                amount_cents: 300,
                currency_id: usd,
                currency_amount_cents: Some(10_000_000),
                currency_rate_x1000: 0,
                group_id: Some(g),
                category_id: Some(c),
                account_id: Some(seed::DEFAULT_ACCOUNT_ID),
                ..Default::default()
            },
        );
        export_csv_blocked(&conn, &dir, "export_currency_snapshot_missing");
    }
    // 4) 非转账缺大类 -> export_group_missing。
    {
        let conn = seeded();
        insert(
            &conn,
            Detail {
                book_id: BOOK,
                detail_type: detail_type::EXPENSE,
                time_ms: NOW_MS,
                amount_cents: 1000,
                account_id: Some(seed::DEFAULT_ACCOUNT_ID),
                ..Default::default()
            },
        );
        export_csv_blocked(&conn, &dir, "export_group_missing");
    }
    // 5) 借贷方向未定 -> export_loan_role_unresolved。
    {
        let conn = seeded();
        let (bor_g, _) = first_category(&conn, detail_type::BORROW);
        let custom = add_custom_category(&conn, detail_type::BORROW, bor_g, "自定义借贷");
        insert(
            &conn,
            Detail {
                book_id: BOOK,
                detail_type: detail_type::BORROW,
                time_ms: NOW_MS,
                amount_cents: 1000,
                group_id: Some(bor_g),
                category_id: Some(custom),
                account_id: Some(seed::DEFAULT_ACCOUNT_ID),
                loan_role: None,
                ..Default::default()
            },
        );
        export_csv_blocked(&conn, &dir, "export_loan_role_unresolved");
    }
    // 6) 退款不一致 -> export_refund_inconsistent。
    {
        let conn = seeded();
        let parent = insert(&conn, expense(&conn, NOW_MS, 10_000, "父单"));
        insert(
            &conn,
            Detail {
                book_id: BOOK,
                detail_type: detail_type::SYSTEM,
                from_src: source::REFUND,
                time_ms: NOW_MS + 1000,
                amount_cents: 1000,
                account_id: Some(seed::DEFAULT_ACCOUNT_ID),
                refund_parent_id: Some(parent),
                ..Default::default()
            },
        );
        export_csv_blocked(&conn, &dir, "export_refund_inconsistent");
    }
    // 7) 退款父单与组合组重叠 -> export_refund_combo_overlap（v1/v2/图文包都拦截）。
    {
        let conn = seeded();
        let parent = insert(
            &conn,
            Detail {
                combo_name: Some("组合A".into()),
                refund_amount_cents: Some(1000),
                ..expense(&conn, NOW_MS, 10_000, "重叠父单")
            },
        );
        insert(
            &conn,
            Detail {
                book_id: BOOK,
                detail_type: detail_type::SYSTEM,
                from_src: source::REFUND,
                time_ms: NOW_MS + 1000,
                amount_cents: 1000,
                account_id: Some(seed::DEFAULT_ACCOUNT_ID),
                refund_parent_id: Some(parent),
                ..Default::default()
            },
        );
        export_csv_blocked(&conn, &dir, "export_refund_combo_overlap");
        assert_err_contains(
            export_preflight(&conn, BOOK, 0, 0, ExportScope::PhotoPackage),
            "EXPORT_ERR:export_refund_combo_overlap",
        );
        let photo_root = dir.join("photos-root");
        std::fs::create_dir_all(&photo_root).unwrap();
        let out_path = dir.join("overlap.zip");
        assert_err_contains(
            build_photo_export_snapshot(
                &conn,
                PhotoExportOptions {
                    book_id: BOOK,
                    utc_offset_ms: TZ_CN,
                    exported_at_ms: NOW_MS,
                    photo_root,
                    out_path: out_path.clone(),
                    available_bytes: i64::MAX,
                },
            ),
            "EXPORT_ERR:export_refund_combo_overlap",
        );
        assert!(!out_path.exists());
        // 修复组合归属后导出 v2 成功。
        conn.execute(
            "UPDATE details SET combo_name = NULL, combo_group_id = NULL WHERE id = ?1",
            [parent],
        )
        .unwrap();
        let ok_path = dir.join("fixed.csv");
        let outcome = export_book_to_path_outcome(&conn, BOOK, TZ_CN, &ok_path).unwrap();
        assert_eq!(outcome.preflight.format_version, "v2");
        assert!(ok_path.exists());
    }
    // 8) 图片包遇到 v2 触发内容 -> 导出 photo-package-v2（不再 blocking）。
    {
        let conn = seeded();
        let (g, c) = first_category(&conn, detail_type::EXPENSE);
        insert(
            &conn,
            Detail {
                book_id: BOOK,
                detail_type: detail_type::EXPENSE,
                time_ms: NOW_MS,
                amount_cents: 1000,
                group_id: Some(g),
                category_id: Some(c),
                account_id: Some(seed::DEFAULT_ACCOUNT_ID),
                fee_included: true,
                ..Default::default()
            },
        );
        let preflight = export_preflight(&conn, BOOK, 0, 0, ExportScope::PhotoPackage).unwrap();
        assert!(preflight.needs_v2);
        assert_eq!(preflight.format_version, "v2");
        let photo_root = dir.join("photos-root-2");
        std::fs::create_dir_all(&photo_root).unwrap();
        let out_path = dir.join("v2-photo.zip");
        let snapshot = build_photo_export_snapshot(
            &conn,
            PhotoExportOptions {
                book_id: BOOK,
                utc_offset_ms: TZ_CN,
                exported_at_ms: NOW_MS,
                photo_root,
                out_path: out_path.clone(),
                available_bytes: i64::MAX,
            },
        )
        .unwrap();
        assert_eq!(snapshot.format_version, "v2");
        run_photo_export(&snapshot, &PhotoExportHooks::default()).unwrap();
        assert!(out_path.exists());
    }
    // 9) 多个 blocking 按稳定顺序拼接。
    {
        let conn = seeded();
        let usd = enable_usd(&conn);
        conn.execute("UPDATE currencies SET use = 0 WHERE id = ?1", [usd])
            .unwrap();
        let (g, c) = first_category(&conn, detail_type::EXPENSE);
        insert(
            &conn,
            Detail {
                book_id: BOOK,
                detail_type: detail_type::EXPENSE,
                time_ms: NOW_MS,
                amount_cents: 1000,
                group_id: Some(g),
                category_id: Some(c),
                account_id: Some(seed::DEFAULT_ACCOUNT_ID),
                remark: Some("被删分类".into()),
                ..Default::default()
            },
        );
        conn.execute("UPDATE categories SET deleted = 1 WHERE id = ?1", [c])
            .unwrap();
        insert(
            &conn,
            Detail {
                book_id: BOOK,
                detail_type: detail_type::EXPENSE,
                time_ms: NOW_MS + 1000,
                amount_cents: 7123,
                currency_id: usd,
                currency_amount_cents: Some(1000),
                currency_rate_x1000: 7123,
                group_id: Some(g),
                category_id: Some(c),
                account_id: Some(seed::DEFAULT_ACCOUNT_ID),
                ..Default::default()
            },
        );
        insert(
            &conn,
            Detail {
                book_id: BOOK,
                detail_type: detail_type::EXPENSE,
                time_ms: NOW_MS + 2000,
                amount_cents: 1000,
                account_id: Some(seed::DEFAULT_ACCOUNT_ID),
                ..Default::default()
            },
        );
        let err = err_text(export_book_to_path_outcome(
            &conn,
            BOOK,
            TZ_CN,
            &dir.join("order.csv"),
        ));
        assert!(
            err.contains(
                "EXPORT_ERR:export_ref_deleted; EXPORT_ERR:export_currency_unusable; EXPORT_ERR:export_group_missing"
            ),
            "unexpected order: {err}"
        );
        assert!(!dir.join("order.csv").exists());
    }
}

#[test]
fn refund_range_selection_out_of_scope_warning_and_timezone_roundtrip() {
    let conn = seeded();
    let parent = insert(
        &conn,
        Detail {
            refund_amount_cents: Some(1000),
            ..expense(&conn, NOW_MS, 10_000, "范围父单")
        },
    );
    insert(
        &conn,
        Detail {
            book_id: BOOK,
            detail_type: detail_type::SYSTEM,
            from_src: source::REFUND,
            time_ms: NOW_MS + 100,
            amount_cents: 1000,
            account_id: Some(seed::DEFAULT_ACCOUNT_ID),
            refund_parent_id: Some(parent),
            remark: Some("范围退款".into()),
            ..Default::default()
        },
    );
    let dir = temp_dir("range");
    // 父单不在范围、子单在范围：整组不导出，给 warning，v1 无孤立子单。
    let out_of_scope_path = dir.join("out-of-scope.csv");
    let outcome = export_book_range_to_path_outcome(
        &conn,
        BOOK,
        NOW_MS + 50,
        NOW_MS + 200,
        TZ_CN,
        &out_of_scope_path,
    )
    .unwrap();
    assert_eq!(outcome.rows, 0);
    assert_eq!(outcome.preflight.format_version, "v1");
    assert!(outcome.preflight.reimportable);
    let warn = outcome
        .preflight
        .issues
        .iter()
        .find(|i| i.code == "export_refund_group_out_of_scope")
        .unwrap();
    assert_eq!(warn.count, 1);
    assert_eq!(warn.severity, "warning");
    let text = std::fs::read_to_string(&out_of_scope_path).unwrap();
    let body = text.strip_prefix('\u{feff}').unwrap_or(&text);
    assert!(body.starts_with(HEADER));
    assert!(!body.contains("范围退款"));
    assert!(!body.contains("范围父单"));

    // 父单在范围、子单时间在范围外：仍整组纳入 v2。
    let grouped_path = dir.join("grouped.csv");
    let outcome =
        export_book_range_to_path_outcome(&conn, BOOK, NOW_MS, NOW_MS + 50, TZ_CN, &grouped_path)
            .unwrap();
    assert_eq!(outcome.rows, 2);
    assert_eq!(outcome.preflight.format_version, "v2");
    assert!(outcome
        .preflight
        .v2_reasons
        .contains(&"v2_trigger_refund".to_string()));
    let text = std::fs::read_to_string(&grouped_path).unwrap();
    let body = text.strip_prefix('\u{feff}').unwrap_or(&text);
    assert_eq!(body.lines().filter(|l| !l.is_empty()).count(), 4);

    // 时区：到期还款日按传入 utc_offset_ms 往返保持 UTC 毫秒。
    let tz_conn = seeded();
    let (bor_g, bor_c) = category_named(&tz_conn, detail_type::BORROW, "借出");
    let due_ms = NOW_MS + 123_456_000;
    insert(
        &tz_conn,
        Detail {
            book_id: BOOK,
            detail_type: detail_type::BORROW,
            time_ms: NOW_MS,
            amount_cents: 5000,
            group_id: Some(bor_g),
            category_id: Some(bor_c),
            account_id: Some(seed::DEFAULT_ACCOUNT_ID),
            due_date_ms: Some(due_ms),
            ..Default::default()
        },
    );
    let tz_path = dir.join("tz.csv");
    let outcome = export_book_to_path_outcome(&tz_conn, BOOK, TZ_NY, &tz_path).unwrap();
    assert_eq!(outcome.preflight.format_version, "v2");
    let text = std::fs::read_to_string(&tz_path).unwrap();
    let dst = seeded();
    let report =
        import_book_from_path_with(&dst, BOOK, TZ_NY, &tz_path, NOW_MS + 10_000, false).unwrap();
    assert_eq!(report.imported, 1);
    let rows = DetailRepo::new(&dst)
        .list_by_range(BOOK, 0, i64::MAX)
        .unwrap();
    assert_eq!(rows[0].due_date_ms, Some(due_ms));
    let body = text.strip_prefix('\u{feff}').unwrap_or(&text);
    let data = body.lines().filter(|l| !l.is_empty()).nth(2).unwrap();
    let cells: Vec<&str> = data.split(',').collect();
    assert_eq!(cells[25].len(), 19);
}

#[test]
fn xlsx_v2_export_roundtrip_and_legacy_parse_behavior() {
    let conn = seeded();
    let (g, c) = first_category(&conn, detail_type::EXPENSE);
    insert(
        &conn,
        Detail {
            book_id: BOOK,
            detail_type: detail_type::EXPENSE,
            time_ms: NOW_MS,
            amount_cents: 1500,
            group_id: Some(g),
            category_id: Some(c),
            account_id: Some(seed::DEFAULT_ACCOUNT_ID),
            remark: Some("xlsx v2".into()),
            fee_included: true,
            ..Default::default()
        },
    );
    let dir = temp_dir("xlsx-v2");
    let path = dir.join("v2.xlsx");
    let outcome = export_book_xlsx_outcome(&conn, BOOK, 0, 0, TZ_CN, &path).unwrap();
    assert_eq!(outcome.rows, 1);
    assert_eq!(outcome.preflight.format_version, "v2");
    assert_eq!(
        outcome.preflight.v2_reasons,
        vec!["v2_trigger_fee_included"]
    );
    let bytes = std::fs::read(&path).unwrap();
    let (version, (header, rows)) = parse_standard_xlsx_versioned(&bytes).unwrap();
    assert_eq!(version, LedgerVersion::V2);
    assert_eq!(header.len(), 29);
    assert_eq!(
        header,
        STANDARD_V2_HEADERS
            .iter()
            .map(|s| s.to_string())
            .collect::<Vec<_>>()
    );
    assert_eq!(rows.len(), 1);
    assert_eq!(rows[0].1.len(), 29);
    // 旧解析函数保持旧语义：v2 标记会被旧调用方当成单格表头。
    let legacy = parse_standard_xlsx_bytes(&bytes).unwrap();
    assert_eq!(legacy.0.len(), 1);
    assert_eq!(legacy.0[0], STANDARD_V2_MARKER);

    let dst = seeded();
    let report = import_xlsx_path(&dst, BOOK, &path, TZ_CN, NOW_MS + 10_000, false).unwrap();
    assert_eq!(report.imported, 1);
    let rows = DetailRepo::new(&dst)
        .list_by_range(BOOK, 0, i64::MAX)
        .unwrap();
    assert_eq!(rows[0].amount_cents, 1500);
    assert!(rows[0].fee_included);
    assert_eq!(rows[0].remark.as_deref(), Some("xlsx v2"));
}
