//! Q2 缺项预检/确认新建/映射/同事务回滚/幂等集成回归（ADR-0098）。

#![allow(clippy::unwrap_used, clippy::expect_used)]

use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};

use rstar_core::source;
use rstar_storage::csvio::{import_book_from_path_with, undo_import_batch, HEADER};
use rstar_storage::import_preflight::{
    import_commit_skipping_q2_path, import_commit_with_plan_path, import_preflight_path,
    import_preflight_plan_path, ImportItemResolution, ImportMissingItem, ImportPreflightPlan,
};
use rstar_storage::repo::account::{Account, AccountRepo};
use rstar_storage::repo::category::{Category, CategoryGroup, CategoryRepo};
use rstar_storage::repo::member::MemberRepo;
use rstar_storage::tabular_import::sha256_hex;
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
        "rstar-missing-it-{tag}-{}-{}",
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

fn new_empty_book(conn: &Connection, name: &str) -> i64 {
    conn.execute(
        "INSERT INTO books(name, currency_id) VALUES (?1, 0)",
        [name],
    )
    .unwrap();
    conn.last_insert_rowid()
}

fn write_file(dir: &Path, name: &str, bytes: &[u8]) -> PathBuf {
    let path = dir.join(name);
    std::fs::write(&path, bytes).unwrap();
    path
}

fn count(conn: &Connection, table: &str) -> i64 {
    conn.query_row(&format!("SELECT COUNT(*) FROM {table}"), [], |r| r.get(0))
        .unwrap()
}

fn count_book(conn: &Connection, table: &str, book_id: i64) -> i64 {
    conn.query_row(
        &format!("SELECT COUNT(*) FROM {table} WHERE book_id = ?1"),
        [book_id],
        |r| r.get(0),
    )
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

fn err_text<T: std::fmt::Debug>(result: Result<T, StorageError>) -> String {
    result.expect_err("expected error").to_string()
}

fn assert_err<T: std::fmt::Debug>(result: Result<T, StorageError>, code: &str) {
    let text = err_text(result);
    assert!(text.contains(code), "expected `{code}` in `{text}`");
}

#[allow(clippy::too_many_arguments)]
fn v1_row(
    type_: &str,
    date: &str,
    group: &str,
    category: &str,
    amount: &str,
    account: &str,
    target: &str,
    member: &str,
    currency: &str,
    orig: &str,
    rate: &str,
    remark: &str,
) -> Vec<String> {
    [
        type_, date, group, category, amount, account, target, "", "", "", "", member, remark,
        currency, "", "", orig, rate,
    ]
    .into_iter()
    .map(str::to_string)
    .collect()
}

fn expense(date: &str, amount: &str, account: &str) -> Vec<String> {
    v1_row(
        "支出", date, "餐饮", "早餐", amount, account, "", "", "CNY", "", "", "",
    )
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

fn map_res(
    kind: &str,
    name: &str,
    detail_type: i64,
    parent: &str,
    id: i64,
) -> ImportItemResolution {
    ImportItemResolution {
        kind: kind.to_string(),
        name: name.to_string(),
        detail_type,
        parent_group_name: parent.to_string(),
        action: "map_existing".to_string(),
        existing_id: id,
        create_name: String::new(),
        create_account_type: 0,
        create_icon: String::new(),
    }
}

fn create_res(
    kind: &str,
    name: &str,
    detail_type: i64,
    parent: &str,
    create_name: &str,
) -> ImportItemResolution {
    ImportItemResolution {
        kind: kind.to_string(),
        name: name.to_string(),
        detail_type,
        parent_group_name: parent.to_string(),
        action: "create".to_string(),
        existing_id: 0,
        create_name: create_name.to_string(),
        create_account_type: 0,
        create_icon: String::new(),
    }
}

fn find_missing<'a>(
    plan: &'a ImportPreflightPlan,
    kind: &str,
    name: &str,
    parent: &str,
) -> &'a ImportMissingItem {
    plan.missing_items
        .iter()
        .find(|m| m.kind == kind && m.name == name && m.parent_group_name == parent)
        .unwrap_or_else(|| {
            panic!(
                "missing item {kind}/{name}/{parent} in {:?}",
                plan.missing_items
            )
        })
}

fn assert_conserved(plan: &ImportPreflightPlan) {
    assert_eq!(
        plan.total,
        plan.valid_rows + plan.needs_mapping_rows + plan.invalid_rows,
        "counts must conserve: {plan:?}"
    );
    assert!(plan.missing_items.len() <= 200);
    assert!(plan.issues.len() <= 200);
}

fn account_id(conn: &Connection, book_id: i64, name: &str) -> i64 {
    conn.query_row(
        "SELECT id FROM accounts WHERE book_id = ?1 AND name = ?2 AND deleted = 0",
        rusqlite::params![book_id, name],
        |r| r.get(0),
    )
    .unwrap()
}

fn group_id(conn: &Connection, book_id: i64, detail_type: i64, name: &str) -> i64 {
    conn.query_row(
        "SELECT id FROM type_groups
         WHERE book_id = ?1 AND detail_type = ?2 AND name = ?3 AND deleted = 0",
        rusqlite::params![book_id, detail_type, name],
        |r| r.get(0),
    )
    .unwrap()
}

fn category_row(
    conn: &Connection,
    book_id: i64,
    detail_type: i64,
    name: &str,
) -> (i64, i64, i64, i64) {
    conn.query_row(
        "SELECT c.id, c.group_id, c.sort, c.common_sort
         FROM categories c JOIN type_groups g ON g.id = c.group_id
         WHERE g.book_id = ?1 AND g.detail_type = ?2 AND c.name = ?3 AND c.deleted = 0",
        rusqlite::params![book_id, detail_type, name],
        |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
    )
    .unwrap()
}

fn insert_account(conn: &Connection, book_id: i64, name: &str, kind: i32) -> i64 {
    AccountRepo::new(conn)
        .insert(&Account {
            book_id,
            kind,
            name: name.to_string(),
            currency_id: 0,
            include_in_net: true,
            ..Default::default()
        })
        .unwrap()
}

fn insert_group(conn: &Connection, book_id: i64, detail_type: i32, name: &str) -> i64 {
    CategoryRepo::new(conn)
        .insert_group(&CategoryGroup {
            book_id,
            detail_type,
            name: name.to_string(),
            ..Default::default()
        })
        .unwrap()
}

fn insert_category(
    conn: &Connection,
    book_id: i64,
    detail_type: i32,
    group_id: i64,
    name: &str,
) -> i64 {
    let sort = CategoryRepo::new(conn)
        .next_category_sort(group_id)
        .unwrap();
    CategoryRepo::new(conn)
        .insert_category(&Category {
            book_id,
            detail_type,
            group_id,
            name: name.to_string(),
            sort,
            common_sort: sort,
            ..Default::default()
        })
        .unwrap()
}

fn find_currency_id(conn: &Connection, code: &str) -> i64 {
    conn.query_row(
        "SELECT id FROM currencies WHERE code = ?1 AND deleted = 0",
        [code],
        |r| r.get(0),
    )
    .unwrap()
}

fn row_key(n: u64) -> String {
    format!("h2:{n:064x}")
}

fn combo_key(n: u64) -> String {
    format!("c2:{n:064x}")
}

fn v2_row(
    type_: &str,
    date: &str,
    group: &str,
    category: &str,
    amount: &str,
    account: &str,
    remark: &str,
) -> [String; 29] {
    let mut r: [String; 29] = std::array::from_fn(|_| String::new());
    r[0] = type_.to_string();
    r[1] = date.to_string();
    r[2] = group.to_string();
    r[3] = category.to_string();
    r[4] = amount.to_string();
    r[5] = account.to_string();
    r[12] = remark.to_string();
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
fn empty_book_plan_creates_all_missing_items_in_one_transaction() {
    let dir = temp_dir("emptybook");
    let conn = seeded();
    let book = new_empty_book(&conn, "合成空账本");

    let rows = vec![
        expense("2026-11-01 08:00:00", "10.00", "新账户A"),
        expense("2026-11-02 08:00:00", "20.00", "新账户A"),
        v1_row(
            "支出",
            "2026-11-03 08:00:00",
            "大类B",
            "小类B",
            "30.00",
            "新账户B",
            "",
            "",
            "CNY",
            "",
            "",
            "",
        ),
        v1_row(
            "借贷",
            "2026-11-04 08:00:00",
            "大类C",
            "小类C",
            "40.00",
            "新账户A",
            "对方户",
            "新成员",
            "CNY",
            "",
            "",
            "",
        ),
        v1_row(
            "转账",
            "2026-11-05 08:00:00",
            "",
            "",
            "50.00",
            "账户C",
            "对方D",
            "",
            "CNY",
            "",
            "",
            "",
        ),
    ];
    let text = csv_text(&rows);
    let path = write_file(&dir, "empty.csv", text.as_bytes());
    let before_configs = count(&conn, "configs");

    // Q4-only 基线入口行为不变：缺项仍计 invalid_rows、needs_mapping_rows=0。
    let baseline = import_preflight_path(&conn, book, &path, NOW_MS, TZ_CN).unwrap();
    assert_eq!(
        (
            baseline.total,
            baseline.valid_rows,
            baseline.needs_mapping_rows,
            baseline.invalid_rows
        ),
        (5, 0, 0, 5)
    );
    assert_eq!(baseline.issues.len(), 5);
    assert_eq!(baseline.issues[0].code, "group_not_found");

    let plan = import_preflight_plan_path(&conn, book, &path, NOW_MS, TZ_CN).unwrap();
    assert_eq!(plan.book_id, book);
    assert_eq!(plan.book_name, "合成空账本");
    assert_eq!(plan.format_version, "v1");
    assert_eq!(plan.source_sha256.len(), 64);
    assert_eq!(
        (
            plan.total,
            plan.valid_rows,
            plan.needs_mapping_rows,
            plan.invalid_rows
        ),
        (5, 0, 5, 0)
    );
    assert_conserved(&plan);
    assert!(plan.issues.is_empty());
    assert_eq!(plan.missing_items.len(), 12);
    assert!(!plan.missing_items_truncated);
    assert_eq!(plan.needs_mapping_rows, 5);
    assert!(!find_missing(&plan, "account", "新账户A", "").ambiguous);
    assert_eq!(
        find_missing(&plan, "category", "小类C", "大类C").detail_type,
        3
    );
    assert_eq!(find_missing(&plan, "member", "新成员", "").kind, "member");
    // 预检只读。
    assert_eq!(count_book(&conn, "details", book), 0);
    assert_eq!(count_book(&conn, "import_batches", book), 0);
    assert_eq!(count_book(&conn, "accounts", book), 0);
    assert_eq!(count_book(&conn, "type_groups", book), 0);
    assert_eq!(count_book(&conn, "categories", book), 0);
    assert_eq!(count_book(&conn, "members", book), 0);
    assert_eq!(count(&conn, "configs"), before_configs);

    // Q2 跳过提交边界：全缺项直接拒 missing_item_unresolved（不落 no_valid_rows）。
    assert_err(
        import_commit_skipping_q2_path(
            &conn,
            book,
            &path,
            NOW_MS,
            TZ_CN,
            false,
            &plan.source_sha256,
            &[],
        ),
        "CSV_ERR:missing_item_unresolved:",
    );
    assert_eq!(count_book(&conn, "accounts", book), 0);

    let mut resolutions = vec![
        create_res("account", "新账户A", 0, "", ""),
        create_res("account", "新账户B", 0, "", ""),
        create_res("account", "对方户", 0, "", ""),
        create_res("account", "账户C", 0, "", ""),
        create_res("account", "对方D", 0, "", ""),
        create_res("group", "餐饮", 0, "", ""),
        create_res("group", "大类B", 0, "", ""),
        create_res("group", "大类C", 3, "", ""),
        create_res("category", "小类B", 0, "大类B", ""),
        create_res("category", "小类C", 3, "大类C", ""),
        create_res("member", "新成员", 0, "", ""),
    ];
    // 预检缺项键 12 个：另含 餐饮/早餐 在空库也是缺失项。
    resolutions.push(create_res("category", "早餐", 0, "餐饮", ""));
    resolutions[0].create_account_type = 1;
    resolutions[0].create_icon = "wallet".to_string();

    let commit = import_commit_with_plan_path(
        &conn,
        book,
        &path,
        NOW_MS,
        TZ_CN,
        false,
        &plan.source_sha256,
        &resolutions,
        &[],
    )
    .unwrap();
    assert_eq!(
        (
            commit.report.total,
            commit.report.imported,
            commit.report.skipped
        ),
        (5, 5, 0)
    );
    assert_eq!(commit.report.batch_id, 1);
    assert!(commit.report.issues.is_empty());
    assert_eq!(commit.created_accounts, 5);
    assert_eq!(commit.created_groups, 3);
    assert_eq!(commit.created_categories, 3);
    assert_eq!(commit.created_members, 1);
    assert_eq!(count_book(&conn, "accounts", book), 5);
    assert_eq!(count_book(&conn, "type_groups", book), 3);
    assert_eq!(count_book(&conn, "categories", book), 3);
    assert_eq!(count_book(&conn, "members", book), 1);
    assert_eq!(count_book(&conn, "details", book), 5);
    assert_eq!(count_book(&conn, "import_batches", book), 1);

    // 批次与明细写入口径。
    let rows_in_db: Vec<(i64, i64, Option<i64>)> = {
        let mut stmt = conn
            .prepare("SELECT from_src, import_batch_id, account_id FROM details ORDER BY id")
            .unwrap();
        stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))
            .unwrap()
            .map(Result::unwrap)
            .collect()
    };
    assert_eq!(rows_in_db.len(), 5);
    for (from_src, batch_id, account) in &rows_in_db {
        assert_eq!(*from_src, i64::from(source::IMPORT));
        assert_eq!(*batch_id, commit.report.batch_id);
        assert!(account.is_some());
    }
    let batch: (i64, i64, i64, i64) = conn
        .query_row(
            "SELECT total, imported, skipped, status FROM import_batches WHERE id = ?1",
            [commit.report.batch_id],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
        )
        .unwrap();
    assert_eq!(batch, (5, 5, 0, 1));

    let a_id = account_id(&conn, book, "新账户A");
    let a_row: (i32, Option<String>, i64, i64, i32, Option<i32>, i64) = conn
        .query_row(
            "SELECT type, icon, opening_balance_cents, currency_id, include_in_net,
                    repay_day_type, deleted
             FROM accounts WHERE id = ?1",
            [a_id],
            |r| {
                Ok((
                    r.get(0)?,
                    r.get(1)?,
                    r.get(2)?,
                    r.get(3)?,
                    r.get(4)?,
                    r.get(5)?,
                    r.get(6)?,
                ))
            },
        )
        .unwrap();
    assert_eq!(a_row, (1, Some("wallet".to_string()), 0, 0, 1, Some(0), 0));
    assert_eq!(balance(&conn, a_id), -3000);
    let b_id = account_id(&conn, book, "新账户B");
    assert_eq!(balance(&conn, b_id), -3000);
    assert_eq!(balance(&conn, account_id(&conn, book, "账户C")), -5000);
    assert_eq!(balance(&conn, account_id(&conn, book, "对方D")), 5000);
    let member_is_default: i64 = conn
        .query_row(
            "SELECT is_default FROM members WHERE book_id = ?1",
            [book],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(member_is_default, 0);
    let g_b = group_id(&conn, book, 0, "大类B");
    let g_a = group_id(&conn, book, 0, "餐饮");
    let cat_b = category_row(&conn, book, 0, "小类B");
    assert_eq!(cat_b.1, g_b);
    let cat_a = category_row(&conn, book, 0, "早餐");
    assert_eq!(cat_a.1, g_a);
    // sort 队尾（从 0 起递增）。
    assert!(cat_b.2 >= 0 && cat_b.2 == cat_b.3);

    // 导入后再次预检：缺项清空、重复批次只读提示。
    let plan2 = import_preflight_plan_path(&conn, book, &path, NOW_MS, TZ_CN).unwrap();
    assert_eq!(
        (
            plan2.valid_rows,
            plan2.needs_mapping_rows,
            plan2.invalid_rows
        ),
        (5, 0, 0)
    );
    assert!(plan2.missing_items.is_empty());
    assert_eq!(plan2.duplicate_batch_id, commit.report.batch_id);
    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn default_book_reuses_existing_and_reimport_is_idempotent_after_undo() {
    let dir = temp_dir("reuse");
    let conn = seeded();
    let cash = seed::DEFAULT_ACCOUNT_ID;
    let cash_before: (i64, i64) = conn
        .query_row(
            "SELECT opening_balance_cents, balance_cents FROM accounts WHERE id = ?1",
            [cash],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .unwrap();
    let rows = vec![
        expense("2026-11-01 08:00:00", "10.00", "现金"),
        v1_row(
            "支出",
            "2026-11-02 08:00:00",
            "餐饮",
            "合成小类",
            "20.00",
            "合成卡",
            "",
            "",
            "CNY",
            "",
            "",
            "",
        ),
        v1_row(
            "支出",
            "2026-11-03 08:00:00",
            "合成大类",
            "合成猫粮",
            "30.00",
            "合成卡",
            "",
            "",
            "CNY",
            "",
            "",
            "",
        ),
    ];
    let text = csv_text(&rows);
    let path = write_file(&dir, "reuse.csv", text.as_bytes());

    let plan = import_preflight_plan_path(&conn, BOOK, &path, NOW_MS, TZ_CN).unwrap();
    assert_eq!(
        (
            plan.total,
            plan.valid_rows,
            plan.needs_mapping_rows,
            plan.invalid_rows
        ),
        (3, 1, 2, 0)
    );
    assert_conserved(&plan);
    let kinds: Vec<_> = plan
        .missing_items
        .iter()
        .map(|m| {
            (
                m.kind.as_str(),
                m.name.as_str(),
                m.parent_group_name.as_str(),
            )
        })
        .collect();
    assert!(kinds.contains(&("category", "合成小类", "餐饮")));
    assert!(kinds.contains(&("group", "合成大类", "")));
    assert!(kinds.contains(&("category", "合成猫粮", "合成大类")));
    assert!(kinds.contains(&("account", "合成卡", "")));
    assert_eq!(plan.missing_items.len(), 4);

    let resolutions = vec![
        create_res("account", "合成卡", 0, "", ""),
        create_res("group", "合成大类", 0, "", ""),
        create_res("category", "合成小类", 0, "餐饮", ""),
        create_res("category", "合成猫粮", 0, "合成大类", ""),
    ];
    let first = import_commit_with_plan_path(
        &conn,
        BOOK,
        &path,
        NOW_MS,
        TZ_CN,
        false,
        &plan.source_sha256,
        &resolutions,
        &[],
    )
    .unwrap();
    assert_eq!(first.report.imported, 3);
    assert_eq!(first.created_accounts, 1);
    assert_eq!(first.created_groups, 1);
    assert_eq!(first.created_categories, 2);
    assert_eq!(first.created_members, 0);
    assert_eq!(count(&conn, "details"), 3);
    assert_eq!(balance(&conn, cash), cash_before.1 - 1000);
    let cash_now: (i64, i64) = conn
        .query_row(
            "SELECT opening_balance_cents, balance_cents FROM accounts WHERE id = ?1",
            [cash],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .unwrap();
    assert_eq!(cash_now.0, cash_before.0);

    // 撤销只软删本批明细、保留新建项；余额恢复基线。
    let undone = undo_import_batch(&conn, BOOK, first.report.batch_id).unwrap();
    assert_eq!(undone, 3);
    assert_eq!(balance(&conn, cash), cash_before.1);
    assert_eq!(count(&conn, "details"), 3); // soft-deleted rows remain
    let live_details: i64 = conn
        .query_row("SELECT COUNT(*) FROM details WHERE deleted = 0", [], |r| {
            r.get(0)
        })
        .unwrap();
    assert_eq!(live_details, 0);
    assert!(account_id(&conn, BOOK, "合成卡") > 0);
    assert!(group_id(&conn, BOOK, 0, "合成大类") > 0);
    assert!(category_row(&conn, BOOK, 0, "合成小类").0 > 0);

    // 撤销后重新预检：缺项清空（新建项复用），提交空 resolution 成功且 created_*=0。
    let plan_after = import_preflight_plan_path(&conn, BOOK, &path, NOW_MS, TZ_CN).unwrap();
    assert_eq!(
        (
            plan_after.valid_rows,
            plan_after.needs_mapping_rows,
            plan_after.invalid_rows
        ),
        (3, 0, 0)
    );
    assert!(plan_after.missing_items.is_empty());
    assert_eq!(plan_after.duplicate_batch_id, 0);
    let reimport = import_commit_with_plan_path(
        &conn,
        BOOK,
        &path,
        NOW_MS + 1000,
        TZ_CN,
        false,
        &plan_after.source_sha256,
        &[],
        &[],
    )
    .unwrap();
    assert_eq!(reimport.report.imported, 3);
    assert_eq!(
        (
            reimport.created_accounts,
            reimport.created_groups,
            reimport.created_categories,
            reimport.created_members
        ),
        (0, 0, 0, 0)
    );
    assert_eq!(balance(&conn, cash), cash_before.1 - 1000);
    let live_details: i64 = conn
        .query_row("SELECT COUNT(*) FROM details WHERE deleted = 0", [], |r| {
            r.get(0)
        })
        .unwrap();
    assert_eq!(live_details, 3);

    // 同文件 allow_duplicate=true 重导（仍复用，不重复建）。
    let dup_ok = import_commit_with_plan_path(
        &conn,
        BOOK,
        &path,
        NOW_MS + 2000,
        TZ_CN,
        true,
        &plan_after.source_sha256,
        &[],
        &[],
    )
    .unwrap();
    assert_eq!(dup_ok.report.imported, 3);
    assert_eq!(
        (
            dup_ok.created_accounts,
            dup_ok.created_groups,
            dup_ok.created_categories
        ),
        (0, 0, 0)
    );
    // 软删后按缺失重新建同名新项（不 undelete）。
    AccountRepo::new(&conn)
        .soft_delete(account_id(&conn, BOOK, "合成卡"))
        .unwrap();
    let plan_deleted = import_preflight_plan_path(&conn, BOOK, &path, NOW_MS, TZ_CN).unwrap();
    assert_eq!(plan_deleted.needs_mapping_rows, 2);
    assert!(find_missing(&plan_deleted, "account", "合成卡", "").kind == "account");
    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn ambiguous_choices_cross_book_and_invalid_choices_zero_write() {
    let dir = temp_dir("ambig");
    let conn = seeded();
    let dup1 = insert_account(&conn, BOOK, "重名账户", 0);
    let dup2 = insert_account(&conn, BOOK, "重名账户", 1);
    let other_book = new_empty_book(&conn, "另一账本");
    let foreign_account = insert_account(&conn, other_book, "重名账户", 0);
    let unrelated = insert_account(&conn, BOOK, "其他账户", 0);
    let m1 = MemberRepo::new(&conn)
        .insert(&rstar_storage::repo::member::Member {
            book_id: BOOK,
            name: "重名成员".into(),
            ..Default::default()
        })
        .unwrap();
    let m2 = MemberRepo::new(&conn)
        .insert(&rstar_storage::repo::member::Member {
            book_id: BOOK,
            name: "重名成员".into(),
            ..Default::default()
        })
        .unwrap();

    let rows = vec![
        expense("2026-11-01 08:00:00", "10.00", "重名账户"),
        v1_row(
            "借贷",
            "2026-11-02 08:00:00",
            "借贷",
            seed::BORROW_IN,
            "20.00",
            "现金",
            "",
            "重名成员",
            "CNY",
            "",
            "",
            "",
        ),
    ];
    let text = csv_text(&rows);
    let path = write_file(&dir, "ambig.csv", text.as_bytes());
    let plan = import_preflight_plan_path(&conn, BOOK, &path, NOW_MS, TZ_CN).unwrap();
    assert_conserved(&plan);
    assert_eq!(plan.needs_mapping_rows, 2);
    assert_eq!(plan.missing_items.len(), 2, "{:?}", plan.missing_items);
    let acc_item = find_missing(&plan, "account", "重名账户", "");
    assert!(acc_item.ambiguous);
    assert_eq!(acc_item.candidates.len(), 2);
    let ids: Vec<i64> = acc_item.candidates.iter().map(|c| c.id).collect();
    assert!(ids.contains(&dup1) && ids.contains(&dup2));
    assert!(!ids.contains(&foreign_account));
    let mem_item = find_missing(&plan, "member", "重名成员", "");
    assert!(mem_item.ambiguous);
    assert_eq!(mem_item.candidates.len(), 2);
    let mem_ids: Vec<i64> = mem_item.candidates.iter().map(|c| c.id).collect();
    assert!(mem_ids.contains(&m1) && mem_ids.contains(&m2));

    let before_accounts = count(&conn, "accounts");
    let sha = &plan.source_sha256;
    // 缺 resolution。
    assert_err(
        import_commit_with_plan_path(&conn, BOOK, &path, NOW_MS, TZ_CN, false, sha, &[], &[]),
        "CSV_ERR:missing_item_unresolved:",
    );
    // 跨账本 id。
    let mut cross = vec![map_res("account", "重名账户", 0, "", foreign_account)];
    cross.push(map_res("member", "重名成员", 0, "", m1));
    assert_err(
        import_commit_with_plan_path(&conn, BOOK, &path, NOW_MS, TZ_CN, false, sha, &cross, &[]),
        "CSV_ERR:missing_item_choice_invalid:",
    );
    // 同名合法但非候选 id。
    let mut non_candidate = vec![map_res("account", "重名账户", 0, "", unrelated)];
    non_candidate.push(map_res("member", "重名成员", 0, "", m1));
    assert_err(
        import_commit_with_plan_path(
            &conn,
            BOOK,
            &path,
            NOW_MS,
            TZ_CN,
            false,
            sha,
            &non_candidate,
            &[],
        ),
        "CSV_ERR:missing_item_ambiguous:",
    );
    // 歧义下仍按原名 create -> create_name_duplicate。
    let mut same_name = vec![create_res("account", "重名账户", 0, "", "")];
    same_name.push(map_res("member", "重名成员", 0, "", m1));
    assert_err(
        import_commit_with_plan_path(
            &conn,
            BOOK,
            &path,
            NOW_MS,
            TZ_CN,
            false,
            sha,
            &same_name,
            &[],
        ),
        "CSV_ERR:create_name_duplicate:",
    );
    // 额外/未知键 resolution。
    let mut extra = vec![map_res("account", "重名账户", 0, "", dup1)];
    extra.push(map_res("member", "重名成员", 0, "", m1));
    extra.push(map_res("account", "幽灵账户", 0, "", unrelated));
    assert_err(
        import_commit_with_plan_path(&conn, BOOK, &path, NOW_MS, TZ_CN, false, sha, &extra, &[]),
        "CSV_ERR:missing_item_unresolved:",
    );
    assert_eq!(count(&conn, "accounts"), before_accounts);
    assert_eq!(count(&conn, "details"), 0);
    assert_eq!(count(&conn, "import_batches"), 0);

    let good = vec![
        map_res("account", "重名账户", 0, "", dup2),
        map_res("member", "重名成员", 0, "", m2),
    ];
    let commit =
        import_commit_with_plan_path(&conn, BOOK, &path, NOW_MS, TZ_CN, false, sha, &good, &[])
            .unwrap();
    assert_eq!(commit.report.imported, 2);
    assert_eq!(
        (
            commit.created_accounts,
            commit.created_groups,
            commit.created_categories,
            commit.created_members
        ),
        (0, 0, 0, 0)
    );
    let acc_ids: Vec<i64> = {
        let mut stmt = conn
            .prepare("SELECT account_id FROM details WHERE deleted = 0 ORDER BY id")
            .unwrap();
        stmt.query_map([], |r| r.get(0))
            .unwrap()
            .map(Result::unwrap)
            .collect()
    };
    assert_eq!(acc_ids, vec![dup2, seed::DEFAULT_ACCOUNT_ID]);
    let linked_member: i64 = conn
        .query_row(
            "SELECT member_id FROM detail_members dm
             JOIN details d ON d.id = dm.detail_id
             WHERE d.deleted = 0 LIMIT 1",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(linked_member, m2);
    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn category_parent_group_create_and_cross_parent_conflicts() {
    let dir = temp_dir("catconflict");
    let conn = seeded();
    let book = new_empty_book(&conn, "分类冲突账本");
    let ga = insert_group(&conn, book, 0, "大类A");
    let gb = insert_group(&conn, book, 0, "大类B");
    let gc = insert_group(&conn, book, 0, "大类C");
    let _gc_cat = insert_category(&conn, book, 0, gc, "其他");
    let existing_b = insert_category(&conn, book, 0, gb, "原有小类");

    let rows = vec![
        v1_row(
            "支出",
            "2026-11-01 08:00:00",
            "大类A",
            "其他",
            "10.00",
            "新账户",
            "",
            "",
            "CNY",
            "",
            "",
            "",
        ),
        v1_row(
            "支出",
            "2026-11-02 08:00:00",
            "大类B",
            "其他",
            "20.00",
            "新账户",
            "",
            "",
            "CNY",
            "",
            "",
            "",
        ),
    ];
    let text = csv_text(&rows);
    let path = write_file(&dir, "conflict.csv", text.as_bytes());
    let plan = import_preflight_plan_path(&conn, book, &path, NOW_MS, TZ_CN).unwrap();
    assert_eq!(
        (
            plan.total,
            plan.valid_rows,
            plan.needs_mapping_rows,
            plan.invalid_rows
        ),
        (2, 0, 2, 0)
    );
    assert_eq!(plan.missing_items.len(), 3);
    let cat_a = find_missing(&plan, "category", "其他", "大类A");
    let cat_b = find_missing(&plan, "category", "其他", "大类B");
    for item in [cat_a, cat_b] {
        assert!(item.name_conflict, "expected name_conflict: {item:?}");
        assert!(item
            .conflicting_parent_groups
            .contains(&"大类A".to_string()));
        assert!(item
            .conflicting_parent_groups
            .contains(&"大类B".to_string()));
        assert!(item
            .conflicting_parent_groups
            .contains(&"大类C".to_string()));
    }

    let sha = &plan.source_sha256;
    // 两个 create 都沿用原名 -> missing_item_conflict，零写入。
    let both_same = vec![
        create_res("account", "新账户", 0, "", ""),
        create_res("category", "其他", 0, "大类A", ""),
        create_res("category", "其他", 0, "大类B", ""),
    ];
    assert_err(
        import_commit_with_plan_path(
            &conn,
            book,
            &path,
            NOW_MS,
            TZ_CN,
            false,
            sha,
            &both_same,
            &[],
        ),
        "CSV_ERR:missing_item_conflict:",
    );
    assert_eq!(count_book(&conn, "categories", book), 2);
    // 与当前账本跨父组既有同名小类冲突 -> create_name_duplicate。
    let existing_conflict = vec![
        create_res("account", "新账户", 0, "", ""),
        create_res("category", "其他", 0, "大类A", "其他"),
        create_res("category", "其他", 0, "大类B", "其他B"),
    ];
    assert_err(
        import_commit_with_plan_path(
            &conn,
            book,
            &path,
            NOW_MS,
            TZ_CN,
            false,
            sha,
            &existing_conflict,
            &[],
        ),
        "CSV_ERR:create_name_duplicate:",
    );
    assert_eq!(count_book(&conn, "categories", book), 2);

    // 为冲突项改不同 create_name -> 成功分别挂到 A/B。
    let good = vec![
        create_res("account", "新账户", 0, "", ""),
        create_res("category", "其他", 0, "大类A", "其他A"),
        create_res("category", "其他", 0, "大类B", "其他B"),
    ];
    let commit =
        import_commit_with_plan_path(&conn, book, &path, NOW_MS, TZ_CN, false, sha, &good, &[])
            .unwrap();
    assert_eq!(commit.report.imported, 2);
    assert_eq!(commit.created_categories, 2);
    assert_eq!(commit.created_accounts, 1);
    let new_a = category_row(&conn, book, 0, "其他A");
    let new_b = category_row(&conn, book, 0, "其他B");
    assert_eq!(new_a.1, ga);
    assert_eq!(new_b.1, gb);
    // 同一计划重跑（自定义 create_name）：账户已唯一存在不再列缺项，故只提交仍缺的小类；
    // 服务端按唯一域复用自定义新建名，不重复建也不报重名。
    let replay_res = vec![
        create_res("category", "其他", 0, "大类A", "其他A"),
        create_res("category", "其他", 0, "大类B", "其他B"),
    ];
    let replay = import_commit_with_plan_path(
        &conn,
        book,
        &path,
        NOW_MS,
        TZ_CN,
        true,
        sha,
        &replay_res,
        &[],
    )
    .unwrap();
    assert_eq!(replay.report.imported, 2);
    assert_eq!(
        (
            replay.created_accounts,
            replay.created_groups,
            replay.created_categories,
            replay.created_members
        ),
        (0, 0, 0, 0)
    );
    assert_eq!(category_row(&conn, book, 0, "其他A").0, new_a.0);
    assert_eq!(category_row(&conn, book, 0, "其他B").0, new_b.0);
    assert_eq!(count_book(&conn, "accounts", book), 1);

    // 映射既有小类必须父组匹配：B 组既有小类不可映射给 A 组缺失上下文。
    let cat_map_path = write_file(
        &dir,
        "catmap.csv",
        csv_text(&[v1_row(
            "支出",
            "2026-11-03 08:00:00",
            "大类A",
            "缺小类",
            "10.00",
            "新账户",
            "",
            "",
            "CNY",
            "",
            "",
            "",
        )])
        .as_bytes(),
    );
    let plan_map = import_preflight_plan_path(&conn, book, &cat_map_path, NOW_MS, TZ_CN).unwrap();
    assert_eq!(
        plan_map
            .missing_items
            .iter()
            .filter(|m| m.kind == "category")
            .count(),
        1
    );
    let bad_map = vec![map_res("category", "缺小类", 0, "大类A", existing_b)];
    assert_err(
        import_commit_with_plan_path(
            &conn,
            book,
            &cat_map_path,
            NOW_MS,
            TZ_CN,
            false,
            &plan_map.source_sha256,
            &bad_map,
            &[],
        ),
        "CSV_ERR:missing_item_choice_invalid:",
    );
    // 映射到 A 组中已新建的“其他A”成功。
    let good_map = vec![map_res("category", "缺小类", 0, "大类A", new_a.0)];
    let mapped = import_commit_with_plan_path(
        &conn,
        book,
        &cat_map_path,
        NOW_MS,
        TZ_CN,
        false,
        &plan_map.source_sha256,
        &good_map,
        &[],
    )
    .unwrap();
    assert_eq!(mapped.report.imported, 1);
    assert_eq!(mapped.created_categories, 0);
    // 新大类 + 新小类两级创建，小类排序队尾。
    let two_level_path = write_file(
        &dir,
        "twolevel.csv",
        csv_text(&[v1_row(
            "支出",
            "2026-11-04 08:00:00",
            "新大类",
            "新小类",
            "10.00",
            "新账户",
            "",
            "",
            "CNY",
            "",
            "",
            "",
        )])
        .as_bytes(),
    );
    let plan_two = import_preflight_plan_path(&conn, book, &two_level_path, NOW_MS, TZ_CN).unwrap();
    let res_two = vec![
        create_res("group", "新大类", 0, "", ""),
        create_res("category", "新小类", 0, "新大类", ""),
    ];
    let committed_two = import_commit_with_plan_path(
        &conn,
        book,
        &two_level_path,
        NOW_MS,
        TZ_CN,
        false,
        &plan_two.source_sha256,
        &res_two,
        &[],
    )
    .unwrap();
    assert_eq!(committed_two.created_groups, 1);
    assert_eq!(committed_two.created_categories, 1);
    let new_g = group_id(&conn, book, 0, "新大类");
    assert_eq!(category_row(&conn, book, 0, "新小类").1, new_g);
    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn v2_refund_combo_forced_groups_mixed_priority_and_skip_guard() {
    let dir = temp_dir("v2mixed");
    let conn = seeded();
    let cash = seed::DEFAULT_ACCOUNT_ID;

    // 行号自 3 起（marker=1, header=2）。
    let mut mixed = v2_row(
        "支出",
        "坏日期",
        "餐饮",
        "早餐",
        "10.00",
        "缺账户M",
        "敏感备注",
    );
    mixed[18] = "普通".into();
    mixed[19] = row_key(1);

    let mut bad_date = v2_row("支出", "坏日期", "餐饮", "早餐", "10.00", "现金", "");
    bad_date[18] = "普通".into();
    bad_date[19] = row_key(2);

    let mut pure_missing = v2_row(
        "支出",
        "2026-11-03 08:00:00",
        "餐饮",
        "早餐",
        "25.00",
        "缺账户B",
        "",
    );
    pure_missing[18] = "普通".into();
    pure_missing[19] = row_key(3);

    // 退款组：父单坏日期 + 子单仅缺账户 -> 必跳整组。
    let mut refund_parent = v2_row("支出", "坏日期", "餐饮", "早餐", "100.00", "现金", "");
    refund_parent[18] = "普通".into();
    refund_parent[19] = row_key(4);

    let mut refund_child = v2_row(
        "支出",
        "2026-11-05 08:00:00",
        "",
        "",
        "30.00",
        "缺账户R",
        "",
    );
    refund_child[18] = "退款子单".into();
    refund_child[19] = row_key(5);
    refund_child[20] = row_key(4);

    // 组合组：成员一个坏日期、一个仅缺账户 -> 必跳整组。
    let mut combo_bad = v2_row("支出", "坏日期", "餐饮", "早餐", "10.00", "现金", "");
    combo_bad[18] = "普通".into();
    combo_bad[19] = row_key(6);
    combo_bad[21] = combo_key(9);
    combo_bad[22] = "组合A".into();

    let mut combo_missing = v2_row(
        "支出",
        "2026-11-06 08:00:00",
        "餐饮",
        "早餐",
        "20.00",
        "缺账户Combo",
        "",
    );
    combo_missing[18] = "普通".into();
    combo_missing[19] = row_key(7);
    combo_missing[21] = combo_key(9);
    combo_missing[22] = "组合A".into();

    let text = v2_csv(&[
        mixed,
        bad_date,
        pure_missing,
        refund_parent,
        refund_child,
        combo_bad,
        combo_missing,
    ]);
    let path = write_file(&dir, "mixed_v2.csv", text.as_bytes());
    let plan = import_preflight_plan_path(&conn, BOOK, &path, NOW_MS, TZ_CN).unwrap();
    assert_eq!(plan.format_version, "v2");
    assert_eq!(
        (
            plan.total,
            plan.valid_rows,
            plan.needs_mapping_rows,
            plan.invalid_rows
        ),
        (7, 0, 1, 6)
    );
    assert_conserved(&plan);
    assert_eq!(plan.groups.len(), 2);
    let refund_group = plan.groups.iter().find(|g| g.kind == "refund").unwrap();
    assert_eq!(refund_group.lines, vec![6, 7]);
    assert!(refund_group.has_invalid_line);
    let combo_group = plan.groups.iter().find(|g| g.kind == "combo").unwrap();
    assert_eq!(combo_group.lines, vec![8, 9]);
    assert!(combo_group.has_invalid_line);
    // 缺项清单仅包含非必跳组、无 Q4 错误的纯缺项行。
    assert_eq!(plan.missing_items.len(), 1);
    assert_eq!(plan.missing_items[0].kind, "account");
    assert_eq!(plan.missing_items[0].name, "缺账户B");
    assert!(!plan.issues.iter().any(|i| i.reason.contains("敏感")));
    assert_eq!(plan.issues.len(), 4);
    assert_eq!(plan.issues[0].line, 3);
    assert_eq!(plan.issues[0].code, "date_invalid");

    let sha = &plan.source_sha256;
    let map_only = vec![map_res("account", "缺账户B", 0, "", cash)];
    // Q2 跳过守卫：needs_mapping_rows=1 -> 直接拒 missing_item_unresolved（零写入）。
    assert_err(
        import_commit_skipping_q2_path(
            &conn,
            BOOK,
            &path,
            NOW_MS,
            TZ_CN,
            true,
            sha,
            &[3, 4, 6, 7, 8, 9],
        ),
        "CSV_ERR:missing_item_unresolved:",
    );
    // 必跳整组部分选择 -> skip_group_incomplete。
    assert_err(
        import_commit_with_plan_path(
            &conn,
            BOOK,
            &path,
            NOW_MS,
            TZ_CN,
            false,
            sha,
            &map_only,
            &[6],
        ),
        "CSV_ERR:skip_group_incomplete:",
    );
    // 不属于必跳整组的纯 Q2 缺项行列 skipped -> skip_line_not_invalid。
    assert_err(
        import_commit_with_plan_path(
            &conn,
            BOOK,
            &path,
            NOW_MS,
            TZ_CN,
            false,
            sha,
            &map_only,
            &[5],
        ),
        "CSV_ERR:skip_line_not_invalid:",
    );
    // 未跳过混合/坏行 -> 拒绝报告，零写入且不建项。
    let rejected = import_commit_with_plan_path(
        &conn,
        BOOK,
        &path,
        NOW_MS,
        TZ_CN,
        false,
        sha,
        &map_only,
        &[6, 7, 8, 9],
    )
    .unwrap();
    assert_eq!(rejected.report.imported, 0);
    assert_eq!(rejected.report.batch_id, 0);
    assert_eq!(rejected.report.skipped, plan.invalid_rows);
    assert_eq!(rejected.created_accounts, 0);
    assert_eq!(count(&conn, "details"), 0);
    assert_eq!(count(&conn, "import_batches"), 0);
    assert_eq!(count(&conn, "accounts"), count(&seeded(), "accounts"));

    // 完整跳过全部 Q4 坏行/必跳整组 + 解析缺项 -> 成功且计数守恒。
    let commit = import_commit_with_plan_path(
        &conn,
        BOOK,
        &path,
        NOW_MS,
        TZ_CN,
        false,
        sha,
        &map_only,
        &[3, 4, 6, 7, 8, 9],
    )
    .unwrap();
    assert_eq!(
        (
            commit.report.total,
            commit.report.imported,
            commit.report.skipped
        ),
        (7, 1, 6)
    );
    assert_eq!(
        commit.report.imported + commit.report.skipped,
        commit.report.total
    );
    assert_eq!(
        (
            commit.created_accounts,
            commit.created_groups,
            commit.created_categories,
            commit.created_members
        ),
        (0, 0, 0, 0)
    );
    assert_eq!(count(&conn, "details"), 1);
    assert_eq!(balance(&conn, cash), -2500);
    let issue_codes: Vec<(i64, String)> = commit
        .report
        .issues
        .iter()
        .map(|i| (i.line, i.code.clone()))
        .collect();
    assert_eq!(
        issue_codes,
        vec![
            (3, "date_invalid".to_string()),
            (4, "date_invalid".to_string()),
            (6, "date_invalid".to_string()),
            (7, "skip_group_member".to_string()),
            (8, "date_invalid".to_string()),
            (9, "skip_group_member".to_string()),
        ]
    );
    assert!(!format!("{:?}", commit.report.issues).contains("缺账户"));
    assert!(!format!("{:?}", commit.report.issues).contains("敏感"));

    // 全文件仅必跳整组 -> no_valid_rows 零写入。
    let mut p = v2_row("支出", "坏日期", "餐饮", "早餐", "100.00", "现金", "");
    p[18] = "普通".into();
    p[19] = row_key(20);
    let mut c = v2_row(
        "支出",
        "2026-11-05 08:00:00",
        "",
        "",
        "30.00",
        "缺账户R",
        "",
    );
    c[18] = "退款子单".into();
    c[19] = row_key(21);
    c[20] = row_key(20);
    let only_group_text = v2_csv(&[p, c]);
    let only_group_path = write_file(&dir, "only_group.csv", only_group_text.as_bytes());
    let plan_only =
        import_preflight_plan_path(&conn, BOOK, &only_group_path, NOW_MS, TZ_CN).unwrap();
    assert_eq!(
        (
            plan_only.valid_rows,
            plan_only.needs_mapping_rows,
            plan_only.invalid_rows
        ),
        (0, 0, 2)
    );
    assert!(plan_only.missing_items.is_empty());
    assert_err(
        import_commit_with_plan_path(
            &conn,
            BOOK,
            &only_group_path,
            NOW_MS,
            TZ_CN,
            false,
            &plan_only.source_sha256,
            &[],
            &[3, 4],
        ),
        "CSV_ERR:no_valid_rows:",
    );
    assert_err(
        import_commit_skipping_q2_path(
            &conn,
            BOOK,
            &only_group_path,
            NOW_MS,
            TZ_CN,
            false,
            &plan_only.source_sha256,
            &[3, 4],
        ),
        "CSV_ERR:no_valid_rows:",
    );
    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn v2_refund_balance_undo_and_reimport_idempotent() {
    let dir = temp_dir("v2refund");
    let conn = seeded();
    let cash = seed::DEFAULT_ACCOUNT_ID;
    let cash_before = balance(&conn, cash);

    let mut parent = v2_row(
        "支出",
        "2026-11-01 08:00:00",
        "餐饮",
        "早餐",
        "100.00",
        "现金",
        "",
    );
    parent[18] = "普通".into();
    parent[19] = row_key(100);

    let mut child = v2_row(
        "支出",
        "2026-11-02 08:00:00",
        "",
        "",
        "30.00",
        "缺退款账户",
        "",
    );
    child[18] = "退款子单".into();
    child[19] = row_key(101);
    child[20] = row_key(100);

    let mut diff = v2_row(
        "支出",
        "2026-11-03 08:00:00",
        "",
        "",
        "10.00",
        "缺退款账户",
        "",
    );
    diff[18] = "退款差额".into();
    diff[19] = row_key(102);
    diff[20] = row_key(100);

    let text = v2_csv(&[parent, child, diff]);
    let path = write_file(&dir, "refund.csv", text.as_bytes());
    let plan = import_preflight_plan_path(&conn, BOOK, &path, NOW_MS, TZ_CN).unwrap();
    assert_eq!(
        (
            plan.total,
            plan.valid_rows,
            plan.needs_mapping_rows,
            plan.invalid_rows
        ),
        (3, 1, 2, 0)
    );
    assert_eq!(plan.missing_items.len(), 1);
    assert_eq!(plan.missing_items[0].kind, "account");
    assert_eq!(plan.missing_items[0].name, "缺退款账户");
    let resolutions = vec![create_res("account", "缺退款账户", 0, "", "")];
    let commit = import_commit_with_plan_path(
        &conn,
        BOOK,
        &path,
        NOW_MS,
        TZ_CN,
        false,
        &plan.source_sha256,
        &resolutions,
        &[],
    )
    .unwrap();
    assert_eq!(commit.report.imported, 3);
    assert_eq!(commit.created_accounts, 1);
    let refund_acc = account_id(&conn, BOOK, "缺退款账户");
    // v2 普通行 from_src=4，子单/差额 from_src=5，均归属本批。
    let rows: Vec<(i64, i64, i64, i64)> = {
        let mut stmt = conn
            .prepare(
                "SELECT detail_type, from_src, import_batch_id, account_id
                 FROM details WHERE deleted = 0 ORDER BY id",
            )
            .unwrap();
        stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)))
            .unwrap()
            .map(Result::unwrap)
            .collect()
    };
    assert_eq!(rows.len(), 3);
    assert_eq!(rows[0].0, 0);
    assert_eq!(rows[0].1, i64::from(source::IMPORT));
    assert_eq!(rows[0].2, commit.report.batch_id);
    assert_eq!(rows[1].0, 4);
    assert_eq!(rows[1].1, i64::from(source::REFUND));
    assert_eq!(rows[2].1, i64::from(source::REFUND));
    assert!(rows.iter().all(|r| r.2 == commit.report.batch_id));
    assert_eq!(balance(&conn, cash), cash_before - 10_000);
    // 子单系统行 + 差额普通行都重算进退款账户。
    let bal_refund = balance(&conn, refund_acc);
    assert_eq!(bal_refund, 2_000);
    let a_repo = AccountRepo::new(&conn);
    assert_eq!(a_repo.recalc_balance(refund_acc).unwrap(), bal_refund);
    assert_eq!(a_repo.recalc_balance(cash).unwrap(), cash_before - 10_000);
    let parent_refund: i64 = conn
        .query_row(
            "SELECT refund_amount_cents FROM details WHERE id = 1",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(parent_refund, 3_000);

    // undo 整批软删（含 from_src=5 子单/差额），余额恢复，新建项保留。
    let removed = undo_import_batch(&conn, BOOK, commit.report.batch_id).unwrap();
    assert_eq!(removed, 3);
    assert_eq!(balance(&conn, cash), cash_before);
    assert_eq!(balance(&conn, refund_acc), 0);
    assert!(account_id(&conn, BOOK, "缺退款账户") > 0);
    let plan2 = import_preflight_plan_path(&conn, BOOK, &path, NOW_MS, TZ_CN).unwrap();
    assert_eq!(
        (
            plan2.valid_rows,
            plan2.needs_mapping_rows,
            plan2.invalid_rows
        ),
        (3, 0, 0)
    );
    assert!(plan2.missing_items.is_empty());
    let reimport = import_commit_with_plan_path(
        &conn,
        BOOK,
        &path,
        NOW_MS + 1000,
        TZ_CN,
        false,
        &plan2.source_sha256,
        &[],
        &[],
    )
    .unwrap();
    assert_eq!(reimport.report.imported, 3);
    assert_eq!(reimport.created_accounts, 0);
    assert_eq!(balance(&conn, cash), cash_before - 10_000);
    assert_eq!(balance(&conn, refund_acc), 2_000);
    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn currency_can_only_map_existing_supported_currency() {
    let dir = temp_dir("currency");
    let conn = seeded();
    let cash = seed::DEFAULT_ACCOUNT_ID;
    let usd = find_currency_id(&conn, "USD");

    let rows = vec![v1_row(
        "支出",
        "2026-11-01 08:00:00",
        "餐饮",
        "早餐",
        "71.23",
        "现金",
        "",
        "",
        "ZZZ",
        "",
        "",
        "",
    )];
    let text = csv_text(&rows);
    let path = write_file(&dir, "cur.csv", text.as_bytes());
    let plan = import_preflight_plan_path(&conn, BOOK, &path, NOW_MS, TZ_CN).unwrap();
    assert_eq!(
        (
            plan.total,
            plan.valid_rows,
            plan.needs_mapping_rows,
            plan.invalid_rows
        ),
        (1, 0, 1, 0)
    );
    let item = find_missing(&plan, "currency", "ZZZ", "");
    assert!(!item.ambiguous);
    assert_eq!(item.detail_type, 0);
    assert_err(
        import_commit_with_plan_path(
            &conn,
            BOOK,
            &path,
            NOW_MS,
            TZ_CN,
            false,
            &plan.source_sha256,
            &[create_res("currency", "ZZZ", 0, "", "")],
            &[],
        ),
        "CSV_ERR:missing_item_choice_invalid:",
    );
    // 停用币种不可映射。
    conn.execute("UPDATE currencies SET use = 0 WHERE id = ?1", [usd])
        .unwrap();
    assert_err(
        import_commit_with_plan_path(
            &conn,
            BOOK,
            &path,
            NOW_MS,
            TZ_CN,
            false,
            &plan.source_sha256,
            &[map_res("currency", "ZZZ", 0, "", usd)],
            &[],
        ),
        "CSV_ERR:missing_item_choice_invalid:",
    );
    conn.execute("UPDATE currencies SET use = 1 WHERE id = ?1", [usd])
        .unwrap();
    // 外币快照币种映射到 USD 后正常落库。
    let rows = vec![v1_row(
        "支出",
        "2026-11-01 08:00:00",
        "餐饮",
        "早餐",
        "71.23",
        "现金",
        "",
        "",
        "ZZZ",
        "10.00",
        "7123",
        "",
    )];
    let text = csv_text(&rows);
    let path = write_file(&dir, "cur_fx.csv", text.as_bytes());
    let plan = import_preflight_plan_path(&conn, BOOK, &path, NOW_MS, TZ_CN).unwrap();
    assert_eq!(plan.needs_mapping_rows, 1);
    assert_eq!(find_missing(&plan, "currency", "ZZZ", "").kind, "currency");
    let commit = import_commit_with_plan_path(
        &conn,
        BOOK,
        &path,
        NOW_MS,
        TZ_CN,
        false,
        &plan.source_sha256,
        &[map_res("currency", "ZZZ", 0, "", usd)],
        &[],
    )
    .unwrap();
    assert_eq!(commit.report.imported, 1);
    let row: (i64, Option<i64>, i64, String) = conn
        .query_row(
            "SELECT currency_id, currency_amount_cents, currency_rate_x1000, currency_rate_source
             FROM details WHERE deleted = 0",
            [],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
        )
        .unwrap();
    assert_eq!(row, (usd, Some(1000), 7123, "tabular_v1".to_string()));
    assert_eq!(balance(&conn, cash), -7123);

    // 重名币种预检标 ambiguous + 候选；非候选/不完整选择拒。
    let c1 = conn
        .execute(
            "INSERT INTO currencies(code, name, rate_x1000, use, sort, deleted, symbol, decimals,
                 decimals_unknown, rate_e8, rate_source, rate_date, rate_updated_ms)
             VALUES ('DUP', '重复一', 1000, 1, 0, 0, '', 2, 0, 100000000, 'manual', '', 0)",
            [],
        )
        .unwrap();
    assert_eq!(c1, 1);
    conn.execute(
        "INSERT INTO currencies(code, name, rate_x1000, use, sort, deleted, symbol, decimals,
             decimals_unknown, rate_e8, rate_source, rate_date, rate_updated_ms)
         VALUES ('DUP', '重复二', 1000, 1, 0, 0, '', 2, 0, 100000000, 'manual', '', 0)",
        [],
    )
    .unwrap();
    let dup_path = write_file(
        &dir,
        "dup_cur.csv",
        csv_text(&[v1_row(
            "支出",
            "2026-11-01 08:00:00",
            "餐饮",
            "早餐",
            "71.23",
            "现金",
            "",
            "",
            "DUP",
            "10.00",
            "7123",
            "",
        )])
        .as_bytes(),
    );
    let dup_plan = import_preflight_plan_path(&conn, BOOK, &dup_path, NOW_MS, TZ_CN).unwrap();
    let dup_item = find_missing(&dup_plan, "currency", "DUP", "");
    assert!(dup_item.ambiguous);
    assert_eq!(dup_item.candidates.len(), 2);
    let dup_ids: Vec<i64> = dup_item.candidates.iter().map(|c| c.id).collect();
    assert_err(
        import_commit_with_plan_path(
            &conn,
            BOOK,
            &dup_path,
            NOW_MS,
            TZ_CN,
            false,
            &dup_plan.source_sha256,
            &[map_res("currency", "DUP", 0, "", usd)],
            &[],
        ),
        "CSV_ERR:missing_item_ambiguous:",
    );
    let chosen = dup_ids[0];
    let committed = import_commit_with_plan_path(
        &conn,
        BOOK,
        &dup_path,
        NOW_MS,
        TZ_CN,
        false,
        &dup_plan.source_sha256,
        &[map_res("currency", "DUP", 0, "", chosen)],
        &[],
    )
    .unwrap();
    assert_eq!(committed.report.imported, 1);
    let stored_cur: i64 = conn
        .query_row(
            "SELECT currency_id FROM details WHERE deleted = 0 ORDER BY id DESC LIMIT 1",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(stored_cur, chosen);
    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn stale_missing_resolution_limits_and_rollback_injection() {
    let dir = temp_dir("rollback");
    let conn = seeded();
    let rows = vec![expense("2026-11-01 08:00:00", "10.00", "新账户")];
    let text = csv_text(&rows);
    let path = write_file(&dir, "rollback.csv", text.as_bytes());
    let plan = import_preflight_plan_path(&conn, BOOK, &path, NOW_MS, TZ_CN).unwrap();
    assert_eq!(plan.missing_items.len(), 1);

    // stale SHA。
    assert_err(
        import_commit_with_plan_path(
            &conn,
            BOOK,
            &path,
            NOW_MS,
            TZ_CN,
            false,
            "not-the-sha",
            &[create_res("account", "新账户", 0, "", "")],
            &[],
        ),
        "CSV_ERR:preflight_stale:",
    );
    // source 字节改变 -> stale。
    std::fs::write(&path, format!("{text}\r\n")).unwrap();
    assert_err(
        import_commit_with_plan_path(
            &conn,
            BOOK,
            &path,
            NOW_MS,
            TZ_CN,
            false,
            &plan.source_sha256,
            &[create_res("account", "新账户", 0, "", "")],
            &[],
        ),
        "CSV_ERR:preflight_stale:",
    );
    std::fs::write(&path, text.as_bytes()).unwrap();

    // 重复/缺失 resolution 错码与零写入。
    let res = vec![
        create_res("account", "新账户", 0, "", ""),
        create_res("account", "新账户", 0, "", ""),
    ];
    assert_err(
        import_commit_with_plan_path(
            &conn,
            BOOK,
            &path,
            NOW_MS,
            TZ_CN,
            false,
            &plan.source_sha256,
            &res,
            &[],
        ),
        "CSV_ERR:missing_item_unresolved:",
    );
    // 注入明细写入失败：建项/明细/批次/指纹全部回滚。
    conn.execute_batch(
        "CREATE TRIGGER inj_detail_fail BEFORE INSERT ON details
         BEGIN SELECT RAISE(ABORT, 'injected'); END;",
    )
    .unwrap();
    let accounts_before = count(&conn, "accounts");
    let configs_before = count(&conn, "configs");
    let mutate_err = err_text(import_commit_with_plan_path(
        &conn,
        BOOK,
        &path,
        NOW_MS,
        TZ_CN,
        false,
        &plan.source_sha256,
        &[create_res("account", "新账户", 0, "", "")],
        &[],
    ));
    assert!(!mutate_err.is_empty());
    assert_eq!(count(&conn, "accounts"), accounts_before);
    assert_eq!(count(&conn, "details"), 0);
    assert_eq!(count(&conn, "import_batches"), 0);
    assert_eq!(count(&conn, "configs"), configs_before);
    conn.execute_batch("DROP TRIGGER inj_detail_fail;").unwrap();

    // 超过 200 个唯一缺项 -> 截断标记 + 确认拒 too_many_missing_items。
    let mut too_many = Vec::new();
    for i in 0..201 {
        too_many.push(expense(
            "2026-11-01 08:00:00",
            "10.00",
            &format!("缺账户{i}"),
        ));
    }
    let many_text = csv_text(&too_many);
    let many_path = write_file(&dir, "many.csv", many_text.as_bytes());
    let many_plan = import_preflight_plan_path(&conn, BOOK, &many_path, NOW_MS, TZ_CN).unwrap();
    assert_eq!(many_plan.needs_mapping_rows, 201);
    assert_eq!(many_plan.missing_items.len(), 200);
    assert!(many_plan.missing_items_truncated);
    assert_conserved(&many_plan);
    let resolutions: Vec<ImportItemResolution> = (0..200)
        .map(|i| create_res("account", &format!("缺账户{i}"), 0, "", ""))
        .collect();
    assert_err(
        import_commit_with_plan_path(
            &conn,
            BOOK,
            &many_path,
            NOW_MS,
            TZ_CN,
            false,
            &many_plan.source_sha256,
            &resolutions,
            &[],
        ),
        "CSV_ERR:too_many_missing_items:",
    );
    assert_eq!(count(&conn, "details"), 0);
    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn blank_currency_foreign_snapshot_is_q4_invalid_not_missing_item() {
    let dir = temp_dir("blankcur");
    let conn = seeded();
    let usd = find_currency_id(&conn, "USD");

    // 币种为空/全空白且带原币金额与汇率：按原错误码归 Q4 行级错误，不列缺项。
    let blank_fx = v1_row(
        "支出",
        "2026-11-01 08:00:00",
        "餐饮",
        "早餐",
        "71.23",
        "现金",
        "",
        "",
        " ",
        "10.00",
        "7123",
        "",
    );
    let only_text = csv_text(std::slice::from_ref(&blank_fx));
    let only_path = write_file(&dir, "blank_only.csv", only_text.as_bytes());
    let only_plan = import_preflight_plan_path(&conn, BOOK, &only_path, NOW_MS, TZ_CN).unwrap();
    assert_conserved(&only_plan);
    assert_eq!(
        (
            only_plan.total,
            only_plan.valid_rows,
            only_plan.needs_mapping_rows,
            only_plan.invalid_rows
        ),
        (1, 0, 0, 1)
    );
    assert!(only_plan.missing_items.is_empty());
    assert_eq!(only_plan.issues.len(), 1);
    assert_eq!(only_plan.issues[0].line, 2);
    assert_eq!(only_plan.issues[0].code, "csv_currency_unknown");
    // 仅该行无可写内容：计划提交拒 no_valid_rows 零写入；附带空币种 resolution 也被拒。
    assert_err(
        import_commit_with_plan_path(
            &conn,
            BOOK,
            &only_path,
            NOW_MS,
            TZ_CN,
            false,
            &only_plan.source_sha256,
            &[],
            &[],
        ),
        "CSV_ERR:no_valid_rows:",
    );
    assert_err(
        import_commit_with_plan_path(
            &conn,
            BOOK,
            &only_path,
            NOW_MS,
            TZ_CN,
            false,
            &only_plan.source_sha256,
            &[map_res("currency", "", 0, "", usd)],
            &[],
        ),
        "CSV_ERR:missing_item_unresolved:",
    );
    assert_eq!(count(&conn, "details"), 0);
    assert_eq!(count(&conn, "import_batches"), 0);

    // 坏行 + 合法行：预检只多一条 Q4 issue；未跳坏行时拒绝且零写入，按 plan 跳过后只导合法行。
    let valid = expense("2026-11-02 08:00:00", "10.00", "现金");
    let mixed_text = csv_text(&[blank_fx, valid]);
    let mixed_path = write_file(&dir, "blank_mixed.csv", mixed_text.as_bytes());
    let mixed_plan = import_preflight_plan_path(&conn, BOOK, &mixed_path, NOW_MS, TZ_CN).unwrap();
    assert_conserved(&mixed_plan);
    assert_eq!(
        (
            mixed_plan.total,
            mixed_plan.valid_rows,
            mixed_plan.needs_mapping_rows,
            mixed_plan.invalid_rows
        ),
        (2, 1, 0, 1)
    );
    assert!(mixed_plan.missing_items.is_empty());
    assert_eq!(mixed_plan.issues.len(), 1);
    assert_eq!(mixed_plan.issues[0].line, 2);
    assert_eq!(mixed_plan.issues[0].code, "csv_currency_unknown");
    // 附带空币种 resolution 被拒且零写入。
    assert_err(
        import_commit_with_plan_path(
            &conn,
            BOOK,
            &mixed_path,
            NOW_MS,
            TZ_CN,
            false,
            &mixed_plan.source_sha256,
            &[map_res("currency", "", 0, "", usd)],
            &[2],
        ),
        "CSV_ERR:missing_item_unresolved:",
    );
    assert_eq!(count(&conn, "details"), 0);
    assert_eq!(count(&conn, "import_batches"), 0);
    // 未跳坏行：返回零导入拒绝报告，不落批次。
    let rejected = import_commit_with_plan_path(
        &conn,
        BOOK,
        &mixed_path,
        NOW_MS,
        TZ_CN,
        false,
        &mixed_plan.source_sha256,
        &[],
        &[],
    )
    .unwrap();
    assert_eq!(rejected.report.total, 2);
    assert_eq!(rejected.report.imported, 0);
    assert_eq!(rejected.report.skipped, 1);
    assert_eq!(rejected.report.batch_id, 0);
    assert_eq!(rejected.report.issues[0].code, "csv_currency_unknown");
    assert_eq!(count(&conn, "details"), 0);
    assert_eq!(count(&conn, "import_batches"), 0);
    // 跳过坏行后仅导入合法行。
    let committed = import_commit_with_plan_path(
        &conn,
        BOOK,
        &mixed_path,
        NOW_MS,
        TZ_CN,
        false,
        &mixed_plan.source_sha256,
        &[],
        &[2],
    )
    .unwrap();
    assert_eq!(
        (
            committed.report.total,
            committed.report.imported,
            committed.report.skipped
        ),
        (2, 1, 1)
    );
    assert!(committed.report.batch_id > 0);
    assert_eq!(committed.report.issues[0].code, "csv_currency_unknown");
    assert_eq!(
        (committed.created_accounts, committed.created_categories),
        (0, 0)
    );
    let stored: Vec<(i64, Option<i64>)> = {
        let mut stmt = conn
            .prepare("SELECT import_batch_id, account_id FROM details WHERE deleted = 0")
            .unwrap();
        stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))
            .unwrap()
            .map(Result::unwrap)
            .collect()
    };
    assert_eq!(stored.len(), 1);
    assert_eq!(stored[0].0, committed.report.batch_id);
    assert!(stored[0].1.is_some());
    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn blank_currency_mixed_missing_items_is_q4_in_v1_and_v2() {
    let dir = temp_dir("blankcur_mixed");
    let conn = seeded();

    // v1：空/全空白币种 + 外币快照，同行还缺大类下小类、账户、借贷成员。
    let v1_bad = v1_row(
        "借贷",
        "2026-11-01 08:00:00",
        "借贷",
        "缺失小类",
        "71.23",
        "缺失账户",
        "",
        "缺失成员",
        " ",
        "10.00",
        "7123",
        "",
    );
    let v1_only_text = csv_text(std::slice::from_ref(&v1_bad));
    let v1_only_path = write_file(&dir, "blank_v1_only.csv", v1_only_text.as_bytes());
    let v1_only_plan =
        import_preflight_plan_path(&conn, BOOK, &v1_only_path, NOW_MS, TZ_CN).unwrap();
    assert_conserved(&v1_only_plan);
    assert_eq!(
        (
            v1_only_plan.total,
            v1_only_plan.valid_rows,
            v1_only_plan.needs_mapping_rows,
            v1_only_plan.invalid_rows
        ),
        (1, 0, 0, 1)
    );
    assert!(v1_only_plan.missing_items.is_empty());
    assert_eq!(v1_only_plan.issues.len(), 1);
    assert_eq!(v1_only_plan.issues[0].line, 2);
    assert_eq!(v1_only_plan.issues[0].code, "csv_currency_unknown");
    let complete_v1 = vec![
        create_res("category", "缺失小类", 3, "借贷", ""),
        create_res("account", "缺失账户", 0, "", ""),
        create_res("member", "缺失成员", 0, "", ""),
    ];
    // 带完整其它缺项 resolution 仍稳定拒（不出现 choice_invalid），零写入。
    assert_err(
        import_commit_with_plan_path(
            &conn,
            BOOK,
            &v1_only_path,
            NOW_MS,
            TZ_CN,
            false,
            &v1_only_plan.source_sha256,
            &complete_v1,
            &[],
        ),
        "CSV_ERR:missing_item_unresolved:",
    );
    assert_err(
        import_commit_with_plan_path(
            &conn,
            BOOK,
            &v1_only_path,
            NOW_MS,
            TZ_CN,
            false,
            &v1_only_plan.source_sha256,
            &[],
            &[],
        ),
        "CSV_ERR:no_valid_rows:",
    );
    assert_eq!(count(&conn, "details"), 0);
    assert_eq!(count(&conn, "import_batches"), 0);
    assert_eq!(count_book(&conn, "accounts", BOOK), 1);

    let v1_valid = expense("2026-11-02 08:00:00", "10.00", "现金");
    let v1_mixed_text = csv_text(&[v1_bad, v1_valid]);
    let v1_mixed_path = write_file(&dir, "blank_v1_mixed.csv", v1_mixed_text.as_bytes());
    let v1_mixed_plan =
        import_preflight_plan_path(&conn, BOOK, &v1_mixed_path, NOW_MS, TZ_CN).unwrap();
    assert_conserved(&v1_mixed_plan);
    assert_eq!(
        (
            v1_mixed_plan.total,
            v1_mixed_plan.valid_rows,
            v1_mixed_plan.needs_mapping_rows,
            v1_mixed_plan.invalid_rows
        ),
        (2, 1, 0, 1)
    );
    assert!(v1_mixed_plan.missing_items.is_empty());
    assert_eq!(v1_mixed_plan.issues[0].code, "csv_currency_unknown");
    assert_err(
        import_commit_with_plan_path(
            &conn,
            BOOK,
            &v1_mixed_path,
            NOW_MS,
            TZ_CN,
            false,
            &v1_mixed_plan.source_sha256,
            &complete_v1,
            &[],
        ),
        "CSV_ERR:missing_item_unresolved:",
    );
    // Q4 规则：未跳坏行拒绝报告零写入；Q2 skip 路径跳过坏行只导合法行。
    let rejected = import_commit_with_plan_path(
        &conn,
        BOOK,
        &v1_mixed_path,
        NOW_MS,
        TZ_CN,
        false,
        &v1_mixed_plan.source_sha256,
        &[],
        &[],
    )
    .unwrap();
    assert_eq!(
        (
            rejected.report.total,
            rejected.report.imported,
            rejected.report.skipped,
            rejected.report.batch_id
        ),
        (2, 0, 1, 0)
    );
    assert_eq!(rejected.report.issues[0].code, "csv_currency_unknown");
    let q2_rejected = import_commit_skipping_q2_path(
        &conn,
        BOOK,
        &v1_mixed_path,
        NOW_MS,
        TZ_CN,
        false,
        &v1_mixed_plan.source_sha256,
        &[],
    )
    .unwrap();
    assert_eq!(
        (
            q2_rejected.total,
            q2_rejected.imported,
            q2_rejected.skipped,
            q2_rejected.batch_id
        ),
        (2, 0, 1, 0)
    );
    assert_eq!(q2_rejected.issues[0].code, "csv_currency_unknown");
    assert_eq!(count(&conn, "details"), 0);
    assert_eq!(count(&conn, "import_batches"), 0);
    let q2_skip_v1 = import_commit_skipping_q2_path(
        &conn,
        BOOK,
        &v1_mixed_path,
        NOW_MS,
        TZ_CN,
        false,
        &v1_mixed_plan.source_sha256,
        &[2],
    )
    .unwrap();
    assert_eq!(
        (q2_skip_v1.total, q2_skip_v1.imported, q2_skip_v1.skipped),
        (2, 1, 1)
    );
    assert_eq!(q2_skip_v1.issues[0].code, "csv_currency_unknown");
    let plan_skip_v1 = import_commit_with_plan_path(
        &conn,
        BOOK,
        &v1_mixed_path,
        NOW_MS,
        TZ_CN,
        true,
        &v1_mixed_plan.source_sha256,
        &[],
        &[2],
    )
    .unwrap();
    assert_eq!(
        (
            plan_skip_v1.report.total,
            plan_skip_v1.report.imported,
            plan_skip_v1.report.skipped
        ),
        (2, 1, 1)
    );
    assert_eq!(
        (
            plan_skip_v1.created_accounts,
            plan_skip_v1.created_groups,
            plan_skip_v1.created_categories,
            plan_skip_v1.created_members
        ),
        (0, 0, 0, 0)
    );
    assert_eq!(count_book(&conn, "accounts", BOOK), 1);

    // v2：同样的空币种+外币快照+其它 Q2 缺项混合行。
    let details_before_v2 = count(&conn, "details");
    let batches_before_v2 = count(&conn, "import_batches");
    let mut v2_bad = v2_row(
        "借贷",
        "2026-11-01 08:00:00",
        "借贷",
        "缺失小类",
        "71.23",
        "缺失账户",
        "",
    );
    v2_bad[11] = "缺失成员".into();
    v2_bad[13] = " ".into();
    v2_bad[16] = "10.00".into();
    v2_bad[17] = "7123".into();
    v2_bad[18] = "普通".into();
    v2_bad[19] = row_key(1);
    let v2_only_text = v2_csv(std::slice::from_ref(&v2_bad));
    let v2_only_path = write_file(&dir, "blank_v2_only.csv", v2_only_text.as_bytes());
    let v2_only_plan =
        import_preflight_plan_path(&conn, BOOK, &v2_only_path, NOW_MS, TZ_CN).unwrap();
    assert_conserved(&v2_only_plan);
    assert_eq!(
        (
            v2_only_plan.total,
            v2_only_plan.valid_rows,
            v2_only_plan.needs_mapping_rows,
            v2_only_plan.invalid_rows
        ),
        (1, 0, 0, 1)
    );
    assert!(v2_only_plan.missing_items.is_empty());
    assert_eq!(v2_only_plan.issues.len(), 1);
    assert_eq!(v2_only_plan.issues[0].line, 3);
    assert_eq!(v2_only_plan.issues[0].code, "csv_currency_unknown");
    assert_err(
        import_commit_with_plan_path(
            &conn,
            BOOK,
            &v2_only_path,
            NOW_MS,
            TZ_CN,
            false,
            &v2_only_plan.source_sha256,
            &complete_v1,
            &[],
        ),
        "CSV_ERR:missing_item_unresolved:",
    );
    assert_eq!(count(&conn, "details"), details_before_v2);
    assert_eq!(count(&conn, "import_batches"), batches_before_v2);
    assert_eq!(count(&conn, "accounts"), 1);

    let mut v2_valid = v2_row(
        "支出",
        "2026-11-02 08:00:00",
        "餐饮",
        "早餐",
        "10.00",
        "现金",
        "",
    );
    v2_valid[18] = "普通".into();
    v2_valid[19] = row_key(2);
    let v2_mixed_text = v2_csv(&[v2_bad, v2_valid]);
    let v2_mixed_path = write_file(&dir, "blank_v2_mixed.csv", v2_mixed_text.as_bytes());
    let v2_mixed_plan =
        import_preflight_plan_path(&conn, BOOK, &v2_mixed_path, NOW_MS, TZ_CN).unwrap();
    assert_conserved(&v2_mixed_plan);
    assert_eq!(
        (
            v2_mixed_plan.total,
            v2_mixed_plan.valid_rows,
            v2_mixed_plan.needs_mapping_rows,
            v2_mixed_plan.invalid_rows
        ),
        (2, 1, 0, 1)
    );
    assert!(v2_mixed_plan.missing_items.is_empty());
    assert_eq!(v2_mixed_plan.issues.len(), 1);
    assert_eq!(v2_mixed_plan.issues[0].line, 3);
    assert_eq!(v2_mixed_plan.issues[0].code, "csv_currency_unknown");
    assert_err(
        import_commit_with_plan_path(
            &conn,
            BOOK,
            &v2_mixed_path,
            NOW_MS,
            TZ_CN,
            false,
            &v2_mixed_plan.source_sha256,
            &complete_v1,
            &[],
        ),
        "CSV_ERR:missing_item_unresolved:",
    );
    let q2_skip_v2 = import_commit_skipping_q2_path(
        &conn,
        BOOK,
        &v2_mixed_path,
        NOW_MS,
        TZ_CN,
        false,
        &v2_mixed_plan.source_sha256,
        &[3],
    )
    .unwrap();
    assert_eq!(
        (q2_skip_v2.total, q2_skip_v2.imported, q2_skip_v2.skipped),
        (2, 1, 1)
    );
    assert_eq!(q2_skip_v2.issues[0].line, 3);
    assert_eq!(q2_skip_v2.issues[0].code, "csv_currency_unknown");
    let plan_skip_v2 = import_commit_with_plan_path(
        &conn,
        BOOK,
        &v2_mixed_path,
        NOW_MS,
        TZ_CN,
        true,
        &v2_mixed_plan.source_sha256,
        &[],
        &[3],
    )
    .unwrap();
    assert_eq!(
        (
            plan_skip_v2.report.total,
            plan_skip_v2.report.imported,
            plan_skip_v2.report.skipped
        ),
        (2, 1, 1)
    );
    assert_eq!(
        (
            plan_skip_v2.created_accounts,
            plan_skip_v2.created_groups,
            plan_skip_v2.created_categories,
            plan_skip_v2.created_members
        ),
        (0, 0, 0, 0)
    );
    assert_eq!(count_book(&conn, "accounts", BOOK), 1);
    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn xlsx_path_works_with_plan_and_commit() {
    let dir = temp_dir("xlsx");
    let conn = seeded();
    let mut header_row: Vec<String> = HEADER.split(',').map(str::to_string).collect();
    let data = expense("2026-11-01 08:00:00", "10.00", "表格账户");
    let rows = vec![header_row.split_off(0), data];
    let bytes = build_xlsx_bytes(&rows);
    let path = write_file(&dir, "book.xlsx", &bytes);
    let plan = import_preflight_plan_path(&conn, BOOK, &path, NOW_MS, TZ_CN).unwrap();
    assert_eq!(plan.format_version, "v1");
    assert_eq!(plan.source_sha256, sha256_hex(&bytes));
    assert_eq!(plan.needs_mapping_rows, 1);
    assert_eq!(plan.missing_items[0].kind, "account");
    assert_eq!(plan.missing_items[0].name, "表格账户");
    let commit = import_commit_with_plan_path(
        &conn,
        BOOK,
        &path,
        NOW_MS,
        TZ_CN,
        false,
        &plan.source_sha256,
        &[create_res("account", "表格账户", 0, "", "")],
        &[],
    )
    .unwrap();
    assert_eq!(commit.report.imported, 1);
    assert_eq!(commit.created_accounts, 1);
    let batch: (String, i64) = conn
        .query_row(
            "SELECT source, imported FROM import_batches WHERE id = ?1",
            [commit.report.batch_id],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .unwrap();
    assert_eq!(batch, ("xlsx".to_string(), 1));
    // 旧接口 import_book_from_path_with 遇缺项仍整单拒绝零新建（独立空账本）。
    let other_book = new_empty_book(&conn, "旧接口账本");
    let csv_path = write_file(
        &dir,
        "legacy.csv",
        csv_text(&[expense("2026-11-01 08:00:00", "10.00", "旧接口缺账户")]).as_bytes(),
    );
    let report =
        import_book_from_path_with(&conn, other_book, TZ_CN, &csv_path, NOW_MS, false).unwrap();
    assert_eq!(report.imported, 0);
    assert_eq!(report.batch_id, 0);
    let cnt: i64 = conn
        .query_row(
            "SELECT COUNT(*) FROM accounts WHERE book_id = ?1",
            [other_book],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(cnt, 0);
    std::fs::remove_dir_all(&dir).unwrap();
}
