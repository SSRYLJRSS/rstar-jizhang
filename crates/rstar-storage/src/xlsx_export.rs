//! 标准单表 XLSX 导出（v1 18 列 / v2 29 列；ADR-0088 / ADR-0095）。
//!
//! 只写最小 OOXML（单工作表 `账单`、`inlineStr`），不引额外依赖；
//! 与 CSV 导出共用同一导出预检与行选择口径，100% 同构。

use std::io::{Cursor, Write};
use std::path::Path;

use rusqlite::Connection;
use zip::write::SimpleFileOptions;
use zip::{CompressionMethod, ZipWriter};

use crate::export_preflight::{
    build_v2_cells, prepare_export_selection, ExportPreflight, ExportScope,
};
use crate::tabular_import::{query_standard_export_rows, STANDARD_HEADERS};
use crate::tabular_v2::{STANDARD_V2_HEADERS, STANDARD_V2_MARKER};
use crate::StorageError;

/// 标准工作表名称。
const SHEET_NAME: &str = "账单";

/// XLSX 导出结果（含预检元数据）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct XlsxExportOutcome {
    /// 实际写出的数据行数。
    pub rows: usize,
    /// 导出预检结果。
    pub preflight: ExportPreflight,
}

/// 导出标准单表 xlsx 并返回含预检元数据的结果（先预检后写文件）。
pub fn export_book_xlsx_outcome(
    conn: &Connection,
    book_id: i64,
    start_ms: i64,
    end_ms: i64,
    utc_offset_ms: i64,
    path: &Path,
) -> Result<XlsxExportOutcome, StorageError> {
    let (preflight, selected, _sum) =
        prepare_export_selection(conn, book_id, start_ms, end_ms, ExportScope::Xlsx)?;
    let is_v2 = preflight.format_version == "v2";
    let (headers, rows): (Vec<&str>, Vec<Vec<String>>) = if is_v2 {
        let cells = build_v2_cells(conn, book_id, utc_offset_ms, &selected)?;
        (
            STANDARD_V2_HEADERS.to_vec(),
            cells.into_iter().map(|row| row.to_vec()).collect(),
        )
    } else {
        let start = (start_ms > 0).then_some(start_ms);
        let end = (end_ms > 0).then_some(end_ms);
        let (rows, _) = query_standard_export_rows(conn, book_id, start, end, utc_offset_ms)?;
        (
            STANDARD_HEADERS.to_vec(),
            rows.into_iter().map(|row| row.to_vec()).collect(),
        )
    };
    let xml = sheet_xml(&headers, &rows, is_v2);
    let mut cursor = Cursor::new(Vec::new());
    {
        let mut writer = ZipWriter::new(&mut cursor);
        let opts = SimpleFileOptions::default().compression_method(CompressionMethod::Deflated);
        write_static(&mut writer, opts, "xl/worksheets/sheet1.xml", &xml)?;
        write_static(&mut writer, opts, "[Content_Types].xml", CONTENT_TYPES)?;
        write_static(&mut writer, opts, "_rels/.rels", ROOT_RELS)?;
        write_static(&mut writer, opts, "xl/workbook.xml", &workbook_xml())?;
        write_static(
            &mut writer,
            opts,
            "xl/_rels/workbook.xml.rels",
            WORKBOOK_RELS,
        )?;
        writer
            .finish()
            .map_err(|e| StorageError::Invalid(format!("完成 xlsx 失败: {e}")))?;
    }
    std::fs::write(path, cursor.into_inner())?;
    Ok(XlsxExportOutcome {
        rows: rows.len(),
        preflight,
    })
}

/// 导出标准单表 xlsx，返回写入的数据行数（不含表头/版本标记）。
pub fn export_book_xlsx(
    conn: &Connection,
    book_id: i64,
    start_ms: i64,
    end_ms: i64,
    utc_offset_ms: i64,
    path: &Path,
) -> Result<usize, StorageError> {
    let outcome = export_book_xlsx_outcome(conn, book_id, start_ms, end_ms, utc_offset_ms, path)?;
    Ok(outcome.rows)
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

fn sheet_xml(headers: &[&str], rows: &[Vec<String>], is_v2: bool) -> String {
    let mut xml = String::from(
        r#"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>"#,
    );
    let mut row_num = 1usize;
    if is_v2 {
        xml.push_str(r#"<row r="1">"#);
        xml.push_str(&inline_cell(0, 1, STANDARD_V2_MARKER));
        xml.push_str("</row>");
        row_num = 2;
    }
    xml.push_str(&format!(r#"<row r="{row_num}">"#));
    for (index, h) in headers.iter().enumerate() {
        xml.push_str(&inline_cell(index, row_num, h));
    }
    xml.push_str("</row>");
    row_num += 1;
    for row in rows {
        xml.push_str(&format!(r#"<row r="{row_num}">"#));
        for (ci, value) in row.iter().enumerate() {
            if !value.is_empty() {
                xml.push_str(&inline_cell(ci, row_num, value));
            }
        }
        xml.push_str("</row>");
        row_num += 1;
    }
    xml.push_str("</sheetData></worksheet>");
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

const CONTENT_TYPES: &str = r#"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
<Default Extension="xml" ContentType="application/xml"/>
<Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>
<Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>
</Types>"#;

const ROOT_RELS: &str = r#"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>
</Relationships>"#;

fn workbook_xml() -> String {
    format!(
        r#"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="{}" sheetId="1" r:id="rId1"/></sheets></workbook>"#,
        escape(SHEET_NAME)
    )
}

const WORKBOOK_RELS: &str = r#"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>
</Relationships>"#;
