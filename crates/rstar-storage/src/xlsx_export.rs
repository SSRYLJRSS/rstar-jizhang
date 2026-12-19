//! XLSX 六表导出（F3-02）：支出 / 收入 / 转账 / 借贷 / 应付 / 应收。
//!
//! 只写最小 OOXML（inlineStr），不引额外依赖；金额按元保留两位小数。
//! 口径与 CSV 导出一致：`details.deleted=0`，窗口 `[start, end)`（0 = 全部）。

use std::fs::File;
use std::io::{BufWriter, Write};
use std::path::Path;

use rusqlite::Connection;
use zip::write::SimpleFileOptions;
use zip::{CompressionMethod, ZipWriter};

use crate::StorageError;

const SHEETS: [(&str, i32, bool); 6] = [
    ("支出", 0, false),
    ("收入", 1, false),
    ("转账", 2, false),
    ("借贷", 3, false),
    ("应付", 0, true),
    ("应收", 1, true),
];

/// 导出六表 xlsx，返回写入的数据行数（不含表头）。
pub fn export_book_xlsx(
    conn: &Connection,
    book_id: i64,
    start_ms: i64,
    end_ms: i64,
    utc_offset_ms: i64,
    path: &Path,
) -> Result<usize, StorageError> {
    let mut writer = ZipWriter::new(BufWriter::new(File::create(path)?));
    let opts = SimpleFileOptions::default().compression_method(CompressionMethod::Deflated);
    let mut total_rows = 0usize;
    let mut sheet_files = Vec::new();
    for (index, (name, kind, pre)) in SHEETS.iter().enumerate() {
        let rows = sheet_rows(conn, book_id, *kind, *pre, start_ms, end_ms, utc_offset_ms)?;
        total_rows += rows.len();
        let xml = sheet_xml(name, &rows);
        let file = format!("xl/worksheets/sheet{}.xml", index + 1);
        writer
            .start_file(file.clone(), opts)
            .map_err(|e| StorageError::Invalid(format!("写 xlsx 表失败: {e}")))?;
        writer.write_all(xml.as_bytes())?;
        sheet_files.push(file);
    }
    write_static(
        &mut writer,
        opts,
        "[Content_Types].xml",
        &content_types(sheet_files.len()),
    )?;
    write_static(&mut writer, opts, "_rels/.rels", ROOT_RELS)?;
    write_static(&mut writer, opts, "xl/workbook.xml", &workbook_xml())?;
    write_static(
        &mut writer,
        opts,
        "xl/_rels/workbook.xml.rels",
        &workbook_rels(sheet_files.len()),
    )?;
    writer
        .finish()
        .map_err(|e| StorageError::Invalid(format!("完成 xlsx 失败: {e}")))?;
    Ok(total_rows)
}

fn write_static<W: Write + std::io::Seek>(
    writer: &mut ZipWriter<W>,
    opts: SimpleFileOptions,
    name: &str,
    body: &str,
) -> Result<(), StorageError> {
    writer
        .start_file(name, opts)
        .map_err(|e| StorageError::Invalid(format!("写 xlsx 条目 {name} 失败: {e}")))?;
    writer.write_all(body.as_bytes())?;
    Ok(())
}

type Row = (
    String,
    i64,
    String,
    String,
    String,
    String,
    String,
    String,
    String,
    String,
);

#[allow(clippy::too_many_arguments)]
fn sheet_rows(
    conn: &Connection,
    book_id: i64,
    kind: i32,
    pre: bool,
    start_ms: i64,
    end_ms: i64,
    utc_offset_ms: i64,
) -> Result<Vec<Row>, StorageError> {
    let offset_sec = utc_offset_ms / 1000;
    let mut sql = String::from(
        "SELECT strftime('%Y-%m-%d %H:%M', d.time_ms / 1000 + ?1, 'unixepoch') AS dt,
                d.amount_cents,
                COALESCE(cg.name, '') AS group_name,
                COALESCE(c.name, '') AS cat_name,
                COALESCE(a1.name, '') AS account_name,
                COALESCE(a2.name, '') AS target_name,
                COALESCE(d.remark, '') AS remark,
                CASE d.bx_state WHEN 1 THEN '待报销' WHEN 2 THEN '已报销' ELSE '' END AS bx,
                CASE d.not_include WHEN 1 THEN '是' ELSE '' END AS not_include,
                CASE d.paid WHEN 0 THEN '未付' ELSE '已付' END AS paid
         FROM details d
         LEFT JOIN type_groups cg ON cg.id = d.group_id
         LEFT JOIN categories c ON c.id = d.category_id
         LEFT JOIN accounts a1 ON a1.id = d.account_id
         LEFT JOIN accounts a2 ON a2.id = d.target_account_id
         WHERE d.book_id = ?2 AND d.deleted = 0 AND d.detail_type = ?3
           AND d.is_pre = ?4",
    );
    let mut next_param = 5usize;
    if start_ms > 0 {
        sql.push_str(&format!(" AND d.time_ms >= ?{next_param}"));
        next_param += 1;
    }
    if end_ms > 0 {
        sql.push_str(&format!(" AND d.time_ms < ?{next_param}"));
    }
    sql.push_str(" ORDER BY d.time_ms, d.id");

    let mut stmt = conn.prepare(&sql)?;
    let mut params: Vec<Box<dyn rusqlite::ToSql>> = vec![
        Box::new(offset_sec),
        Box::new(book_id),
        Box::new(kind),
        Box::new(i64::from(pre)),
    ];
    if start_ms > 0 {
        params.push(Box::new(start_ms));
    }
    if end_ms > 0 {
        params.push(Box::new(end_ms));
    }
    let refs: Vec<&dyn rusqlite::ToSql> = params.iter().map(|p| p.as_ref()).collect();
    let rows = stmt.query_map(refs.as_slice(), |r| {
        Ok((
            r.get(0)?,
            r.get(1)?,
            r.get(2)?,
            r.get(3)?,
            r.get(4)?,
            r.get(5)?,
            r.get(6)?,
            r.get(7)?,
            r.get(8)?,
            r.get(9)?,
        ))
    })?;
    Ok(rows.collect::<Result<Vec<_>, _>>()?)
}

fn sheet_xml(name: &str, rows: &[Row]) -> String {
    let headers = [
        "日期",
        "金额",
        "一级分类",
        "二级分类",
        "账户",
        "对方账户",
        "备注",
        "报销",
        "不计收支",
        "收付",
    ];
    let mut xml = String::from(
        r#"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>"#,
    );
    xml.push_str(r#"<row r="1">"#);
    for (index, h) in headers.iter().enumerate() {
        xml.push_str(&inline_cell(index, 1, h));
    }
    xml.push_str("</row>");
    for (ri, row) in rows.iter().enumerate() {
        let r = ri + 2;
        xml.push_str(&format!(r#"<row r="{r}">"#));
        xml.push_str(&text_cell(0, r, &row.0));
        xml.push_str(&number_cell(1, r, &money(row.1)));
        for (ci, value) in [
            &row.2, &row.3, &row.4, &row.5, &row.6, &row.7, &row.8, &row.9,
        ]
        .iter()
        .enumerate()
        {
            xml.push_str(&text_cell(ci + 2, r, value));
        }
        xml.push_str("</row>");
    }
    xml.push_str("</sheetData></worksheet>");
    let _ = name;
    xml
}

fn col_name(index: usize) -> String {
    let mut n = index + 1;
    let mut s = String::new();
    while n > 0 {
        let rem = (n - 1) % 26;
        s.insert(0, (b'A' + rem as u8) as char);
        n = (n - 1) / 26;
    }
    s
}

fn inline_cell(index: usize, row: usize, value: &str) -> String {
    format!(
        r#"<c r="{}{}" t="inlineStr"><is><t xml:space="preserve">{}</t></is></c>"#,
        col_name(index),
        row,
        escape(value)
    )
}

fn text_cell(index: usize, row: usize, value: &str) -> String {
    if value.is_empty() {
        return String::new();
    }
    inline_cell(index, row, value)
}

fn money(cents: i64) -> String {
    let sign = if cents < 0 { "-" } else { "" };
    let abs = cents.unsigned_abs();
    format!("{sign}{}.{:02}", abs / 100, abs % 100)
}

fn number_cell(index: usize, row: usize, value: &str) -> String {
    format!(r#"<c r="{}{}"><v>{value}</v></c>"#, col_name(index), row)
}

fn escape(value: &str) -> String {
    let mut out = String::with_capacity(value.len());
    for c in value.chars() {
        match c {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&apos;"),
            c => out.push(c),
        }
    }
    out
}

fn content_types(sheets: usize) -> String {
    let mut overrides = String::new();
    for i in 1..=sheets {
        overrides.push_str(&format!(
            r#"<Override PartName="/xl/worksheets/sheet{i}.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>"#
        ));
    }
    format!(
        r#"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
<Default Extension="xml" ContentType="application/xml"/>
<Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>
{overrides}
</Types>"#
    )
}

const ROOT_RELS: &str = r#"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>
</Relationships>"#;

fn workbook_xml() -> String {
    let mut sheets = String::new();
    for (i, (name, _, _)) in SHEETS.iter().enumerate() {
        sheets.push_str(&format!(
            r#"<sheet name="{}" sheetId="{}" r:id="rId{}"/>"#,
            escape(name),
            i + 1,
            i + 1
        ));
    }
    format!(
        r#"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets>{sheets}</sheets></workbook>"#
    )
}

fn workbook_rels(sheets: usize) -> String {
    let mut rels = String::new();
    for i in 1..=sheets {
        rels.push_str(&format!(
            r#"<Relationship Id="rId{i}" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet{i}.xml"/>"#
        ));
    }
    format!(
        r#"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">{rels}</Relationships>"#
    )
}

#[cfg(test)]
#[allow(clippy::unwrap_used, clippy::expect_used)]
mod tests {
    use super::*;
    use crate::repo::detail::{Detail, DetailRepo};
    use crate::seed::{seed_default_data, DEFAULT_ACCOUNT_ID, DEFAULT_BOOK_ID};

    #[test]
    fn xlsx_has_six_sheets_and_amount() {
        let conn = rusqlite::Connection::open_in_memory().unwrap();
        crate::migrate::migrate(&conn).unwrap();
        seed_default_data(&conn).unwrap();
        DetailRepo::new(&conn)
            .insert(&Detail {
                book_id: DEFAULT_BOOK_ID,
                detail_type: 0,
                time_ms: 1_795_860_000_000,
                amount_cents: 1234,
                account_id: Some(DEFAULT_ACCOUNT_ID),
                remark: Some("午餐 & 咖啡".into()),
                ..Default::default()
            })
            .unwrap();
        let path = std::env::temp_dir().join(format!(
            "rstar-xlsx-{}-{}.xlsx",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let rows = export_book_xlsx(&conn, DEFAULT_BOOK_ID, 0, 0, 8 * 3600 * 1000, &path).unwrap();
        assert_eq!(rows, 1);
        let file = std::fs::File::open(&path).unwrap();
        let mut zip = zip::ZipArchive::new(file).unwrap();
        for i in 1..=6 {
            assert!(
                zip.by_name(&format!("xl/worksheets/sheet{i}.xml")).is_ok(),
                "缺少第 {i} 张表"
            );
        }
        let mut sheet = zip.by_name("xl/worksheets/sheet1.xml").unwrap();
        let mut xml = String::new();
        std::io::Read::read_to_string(&mut sheet, &mut xml).unwrap();
        assert!(xml.contains("12.34"), "金额应写成元：{xml}");
        assert!(xml.contains("午餐 &amp; 咖啡"), "XML 必须转义");
        std::fs::remove_file(&path).ok();
    }

    #[test]
    fn sheet_rows_handles_single_end_ms_and_i64_min_money() {
        let conn = crate::testutil::seeded_conn();
        let insert = |ts: i64, amount: i64| {
            conn.execute(
                "INSERT INTO details(book_id, detail_type, from_src, time_ms, amount_cents, account_id, is_pre, deleted)
                 VALUES (1, 0, 0, ?1, ?2, 1, 0, 0)",
                rusqlite::params![ts, amount],
            )
            .unwrap();
        };
        insert(1_000, 100);
        insert(2_000, 200);
        insert(3_000, 300);

        // 仅 end_ms > 0（动态占位符 ?5）
        let only_end = sheet_rows(&conn, 1, 0, false, 0, 2_500, 0).unwrap();
        assert_eq!(only_end.len(), 2);
        assert_eq!(only_end[0].1, 100);
        assert_eq!(only_end[1].1, 200);

        // 仅 start_ms > 0
        let only_start = sheet_rows(&conn, 1, 0, false, 2_000, 0, 0).unwrap();
        assert_eq!(only_start.len(), 2);
        assert_eq!(only_start[0].1, 200);
        assert_eq!(only_start[1].1, 300);

        // start_ms > 0 且 end_ms > 0
        let both = sheet_rows(&conn, 1, 0, false, 1_500, 2_500, 0).unwrap();
        assert_eq!(both.len(), 1);
        assert_eq!(both[0].1, 200);

        assert_eq!(money(i64::MIN), "-92233720368547758.08");
    }
}
