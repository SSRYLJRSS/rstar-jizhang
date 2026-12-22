//! 标准 18 列单表 XLSX 导入（基于既有 `zip = 7.4.0`，纯 Rust 零新依赖）。
//!
//! 安全红线（`docs/import/standard-ledger-v1.md` §1.2）：
//! - 拒绝路径穿越（`..`、绝对路径、反斜杠）的 ZIP 条目；
//! - 单 XML 条目解压上限 **16 MiB**（`.take(MAX_XML_BYTES + 1)`）；
//! - 拒绝外部 DTD / Entity 声明（`<!DOCTYPE` / `<!ENTITY`）；
//! - 单表上限 **50,000** 数据行（不含表头）；
//! - 数字单元格按原始十进制文本解析，严禁浮点转换；
//! - 与 CSV 共用 [`crate::tabular_import::commit_rows`]。

use std::collections::HashMap;
use std::io::{Cursor, Read};
use std::path::Path;

use rusqlite::Connection;
use zip::ZipArchive;

use crate::tabular_import::{
    commit_rows, is_blank_row, validate_header, ImportReport, ParsedTable, TabularImportOptions,
    ERR_PREFIX_XLSX, MAX_DATA_ROWS,
};
use crate::tabular_v2::{
    commit_v2_rows, validate_v2_header, LedgerVersion, STANDARD_V2_COLUMN_COUNT,
    STANDARD_V2_HEADERS, STANDARD_V2_MARKER,
};
use crate::StorageError;

/// 单 XML 条目解压字节上限（16 MiB）。
pub const MAX_XML_BYTES: usize = 16 * 1024 * 1024;

/// 累计解压 XML 字节上限（48 MiB），防止多 XML 条目累加超内存。
pub const MAX_TOTAL_XML_BYTES: usize = 48 * 1024 * 1024;

/// 输入 XLSX 文件原始字节上限（64 MiB）。
pub const MAX_FILE_BYTES: u64 = 64 * 1024 * 1024;

/// ZIP 文件最大条目数防护（防止巨量空条目攻击）。
const MAX_ZIP_ENTRIES: usize = 256;

/// 标准工作表优先名称。
const STANDARD_SHEET_NAME: &str = "账单";

/// 旧 6 表 XLSX 工作表名（用于识别并明确拒绝旧格式）。
const LEGACY_SIX_SHEETS: [&str; 6] = ["支出", "收入", "转账", "借贷", "应付", "应收"];

/// 读取并导入标准 XLSX 文件。
pub fn import_xlsx_path(
    conn: &Connection,
    book_id: i64,
    path: &Path,
    utc_offset_ms: i64,
    now_ms: i64,
    allow_duplicate: bool,
) -> Result<ImportReport, StorageError> {
    let meta = std::fs::metadata(path)
        .map_err(|e| StorageError::Invalid(format!("{ERR_PREFIX_XLSX}io: 读取 XLSX 失败: {e}")))?;
    if meta.len() > MAX_FILE_BYTES {
        return Err(StorageError::Invalid(format!(
            "{ERR_PREFIX_XLSX}size_limit: XLSX 文件超过 64 MiB 安全上限"
        )));
    }
    let bytes = std::fs::read(path)
        .map_err(|e| StorageError::Invalid(format!("{ERR_PREFIX_XLSX}io: 读取 XLSX 失败: {e}")))?;
    let file_name = path
        .file_name()
        .map(|n| n.to_string_lossy().to_string())
        .unwrap_or_else(|| "import.xlsx".to_string());
    let opts = TabularImportOptions {
        source: "xlsx",
        err_prefix: ERR_PREFIX_XLSX,
        file_name,
        utc_offset_ms,
        now_ms,
        allow_duplicate,
    };
    import_xlsx_bytes(conn, book_id, &bytes, &opts)
}

/// 解析并导入内存中的标准 XLSX 字节流（v1/v2 自动识别）。
pub fn import_xlsx_bytes(
    conn: &Connection,
    book_id: i64,
    bytes: &[u8],
    opts: &TabularImportOptions,
) -> Result<ImportReport, StorageError> {
    let (version, (header, rows)) = parse_standard_xlsx_versioned(bytes)?;
    match version {
        LedgerVersion::V1 => {
            validate_header(&header, ERR_PREFIX_XLSX)?;
            commit_rows(conn, book_id, bytes, rows, opts)
        }
        LedgerVersion::V2 => {
            validate_v2_header(&header, ERR_PREFIX_XLSX)?;
            commit_v2_rows(conn, book_id, bytes, rows, opts)
        }
    }
}

/// 解析标准 XLSX 字节流并识别 v1/v2 版本。
pub fn parse_standard_xlsx_versioned(
    bytes: &[u8],
) -> Result<(LedgerVersion, ParsedTable), StorageError> {
    parse_standard_xlsx_inner(bytes, true)
}

/// 解析标准 XLSX 字节流，返回 `(header, Vec<(excel_row_num, cells)>)`。
///
/// 保持旧版语义：首条非空记录作为表头（v2 标记会被旧调用方当成单格表头拒绝）。
pub fn parse_standard_xlsx_bytes(bytes: &[u8]) -> Result<ParsedTable, StorageError> {
    let (_, table) = parse_standard_xlsx_inner(bytes, false)?;
    Ok(table)
}

fn parse_standard_xlsx_inner(
    bytes: &[u8],
    versioned: bool,
) -> Result<(LedgerVersion, ParsedTable), StorageError> {
    let mut archive = ZipArchive::new(Cursor::new(bytes)).map_err(|e| {
        StorageError::Invalid(format!(
            "{ERR_PREFIX_XLSX}invalid_zip: 无法解析 XLSX 压缩包: {e}"
        ))
    })?;
    if archive.len() > MAX_ZIP_ENTRIES {
        return Err(StorageError::Invalid(format!(
            "{ERR_PREFIX_XLSX}zip_limit: 压缩包条目数超过安全上限 {MAX_ZIP_ENTRIES}"
        )));
    }
    for i in 0..archive.len() {
        let entry = archive.by_index(i).map_err(|e| {
            StorageError::Invalid(format!(
                "{ERR_PREFIX_XLSX}invalid_zip: 读取压缩包条目失败: {e}"
            ))
        })?;
        let name = entry.name();
        if !is_safe_zip_path(name) {
            return Err(StorageError::Invalid(format!(
                "{ERR_PREFIX_XLSX}unsafe_path: 压缩包包含非法路径条目"
            )));
        }
    }

    let mut total_xml_bytes = 0usize;
    let workbook_xml = read_entry_xml(&mut archive, "xl/workbook.xml", &mut total_xml_bytes)?
        .ok_or_else(|| {
            StorageError::Invalid(format!(
                "{ERR_PREFIX_XLSX}invalid_xlsx: 缺少 xl/workbook.xml"
            ))
        })?;
    let rels_xml = read_entry_xml(
        &mut archive,
        "xl/_rels/workbook.xml.rels",
        &mut total_xml_bytes,
    )?
    .unwrap_or_default();
    let rel_targets = parse_rels(&rels_xml);
    let sheets = parse_workbook_sheets(&workbook_xml, &rel_targets);
    if sheets.is_empty() {
        return Err(StorageError::Invalid(format!(
            "{ERR_PREFIX_XLSX}invalid_xlsx: 工作簿不包含任何工作表"
        )));
    }

    let chosen_target = if let Some((_, target)) =
        sheets.iter().find(|(n, _)| n == STANDARD_SHEET_NAME)
    {
        target.clone()
    } else {
        let all_legacy = LEGACY_SIX_SHEETS
            .iter()
            .all(|name| sheets.iter().any(|(n, _)| n == name));
        if all_legacy {
            return Err(StorageError::Invalid(format!(
                "{ERR_PREFIX_XLSX}invalid_header: 检测到旧 6 表 XLSX 格式，请先使用 Conversion Skill 转换为 18 列标准单表"
            )));
        }
        sheets[0].1.clone()
    };

    let shared_strings = if let Some(sst_xml) =
        read_entry_xml(&mut archive, "xl/sharedStrings.xml", &mut total_xml_bytes)?
    {
        parse_shared_strings(&sst_xml)?
    } else {
        Vec::new()
    };

    let sheet_xml = read_entry_xml(&mut archive, &chosen_target, &mut total_xml_bytes)?
        .ok_or_else(|| {
            StorageError::Invalid(format!(
                "{ERR_PREFIX_XLSX}invalid_xlsx: 找不到目标工作表 XML"
            ))
        })?;
    parse_worksheet_rows(&sheet_xml, &shared_strings, versioned)
}

fn is_safe_zip_path(name: &str) -> bool {
    if name.is_empty() || name.starts_with('/') || name.contains('\\') || name.contains('\0') {
        return false;
    }
    if name.contains(':') {
        return false;
    }
    for part in name.split('/') {
        if part == ".." {
            return false;
        }
    }
    true
}

fn read_entry_xml(
    archive: &mut ZipArchive<Cursor<&[u8]>>,
    name: &str,
    total_xml_bytes: &mut usize,
) -> Result<Option<String>, StorageError> {
    let entry = match archive.by_name(name) {
        Ok(f) => f,
        Err(zip::result::ZipError::FileNotFound) => return Ok(None),
        Err(e) => {
            return Err(StorageError::Invalid(format!(
                "{ERR_PREFIX_XLSX}invalid_zip: 读取 XML 条目失败: {e}"
            )));
        }
    };
    let mut buf = Vec::new();
    let mut limited = entry.take((MAX_XML_BYTES + 1) as u64);
    limited.read_to_end(&mut buf).map_err(|e| {
        StorageError::Invalid(format!("{ERR_PREFIX_XLSX}invalid_zip: 解压 XML 失败: {e}"))
    })?;
    if buf.len() > MAX_XML_BYTES {
        return Err(StorageError::Invalid(format!(
            "{ERR_PREFIX_XLSX}size_limit: XML 条目超过 16 MiB 安全上限"
        )));
    }
    *total_xml_bytes = total_xml_bytes.saturating_add(buf.len());
    if *total_xml_bytes > MAX_TOTAL_XML_BYTES {
        return Err(StorageError::Invalid(format!(
            "{ERR_PREFIX_XLSX}size_limit: XML 累计解压体积超过 48 MiB 安全上限"
        )));
    }
    let text = String::from_utf8(buf).map_err(|_| {
        StorageError::Invalid(format!("{ERR_PREFIX_XLSX}invalid_xml: XML 非合法 UTF-8"))
    })?;
    let upper = text.to_ascii_uppercase();
    if upper.contains("<!DOCTYPE") || upper.contains("<!ENTITY") {
        return Err(StorageError::Invalid(format!(
            "{ERR_PREFIX_XLSX}xml_forbidden: 检测到禁止的 DTD/Entity 声明"
        )));
    }
    Ok(Some(text))
}

fn local_name(tag: &str) -> &str {
    tag.rsplit_once(':').map(|(_, n)| n).unwrap_or(tag)
}

fn parse_attr(attrs: &str, wanted: &str) -> Option<String> {
    let mut rest = attrs;
    while !rest.is_empty() {
        rest = rest.trim_start();
        if rest.is_empty() {
            break;
        }
        let eq = rest.find('=')?;
        let name = rest[..eq].trim();
        rest = rest[eq + 1..].trim_start();
        let quote = rest.as_bytes().first().copied()?;
        if quote != b'"' && quote != b'\'' {
            return None;
        }
        rest = &rest[1..];
        let end = rest.find(quote as char)?;
        let val = &rest[..end];
        rest = &rest[end + 1..];
        if name == wanted {
            return Some(unescape_xml(val));
        }
    }
    None
}

fn unescape_xml(s: &str) -> String {
    if !s.contains('&') {
        return s.to_string();
    }
    let mut out = String::with_capacity(s.len());
    let mut rest = s;
    while let Some(amp) = rest.find('&') {
        out.push_str(&rest[..amp]);
        rest = &rest[amp + 1..];
        if let Some(semi) = rest.find(';') {
            let ent = &rest[..semi];
            let replaced = match ent {
                "lt" => Some('<'),
                "gt" => Some('>'),
                "amp" => Some('&'),
                "quot" => Some('"'),
                "apos" => Some('\''),
                _ if ent.starts_with("#x") || ent.starts_with("#X") => {
                    u32::from_str_radix(&ent[2..], 16)
                        .ok()
                        .and_then(char::from_u32)
                }
                _ if ent.starts_with('#') => ent[1..].parse::<u32>().ok().and_then(char::from_u32),
                _ => None,
            };
            if let Some(ch) = replaced {
                out.push(ch);
                rest = &rest[semi + 1..];
            } else {
                out.push('&');
            }
        } else {
            out.push('&');
            break;
        }
    }
    out.push_str(rest);
    out
}

/// 迭代 XML 元素事件（轻量纯扫描器，零外部依赖、无递归栈溢出风险）。
enum XmlTok<'a> {
    Open {
        name: &'a str,
        attrs: &'a str,
        self_closing: bool,
    },
    Close {
        name: &'a str,
    },
    Text(&'a str),
}

fn tokenize_xml(xml: &str) -> Vec<XmlTok<'_>> {
    let mut out = Vec::new();
    let bytes = xml.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'<' {
            if xml[i..].starts_with("<!--") {
                if let Some(end) = xml[i + 4..].find("-->") {
                    i += 4 + end + 3;
                    continue;
                }
                break;
            }
            if xml[i..].starts_with("<![CDATA[") {
                if let Some(end) = xml[i + 9..].find("]]>") {
                    out.push(XmlTok::Text(&xml[i + 9..i + 9 + end]));
                    i += 9 + end + 3;
                    continue;
                }
                break;
            }
            if xml[i..].starts_with("<?") {
                if let Some(end) = xml[i + 2..].find("?>") {
                    i += 2 + end + 2;
                    continue;
                }
                break;
            }
            let Some(rel_end) = find_tag_end(&xml[i + 1..]) else {
                break;
            };
            let inside = &xml[i + 1..i + 1 + rel_end];
            i += 1 + rel_end + 1;
            if let Some(rest) = inside.strip_prefix('/') {
                let name = rest.split_whitespace().next().unwrap_or("");
                out.push(XmlTok::Close { name });
            } else {
                let (body, self_closing) = match inside.strip_suffix('/') {
                    Some(b) => (b.trim_end(), true),
                    None => (inside, false),
                };
                let (name, attrs) = match body.find(|c: char| c.is_whitespace()) {
                    Some(pos) => (&body[..pos], body[pos..].trim_start()),
                    None => (body, ""),
                };
                out.push(XmlTok::Open {
                    name,
                    attrs,
                    self_closing,
                });
            }
        } else {
            let start = i;
            while i < bytes.len() && bytes[i] != b'<' {
                i += 1;
            }
            out.push(XmlTok::Text(&xml[start..i]));
        }
    }
    out
}

fn find_tag_end(s: &str) -> Option<usize> {
    let mut quote: Option<u8> = None;
    for (idx, b) in s.bytes().enumerate() {
        match quote {
            Some(q) if b == q => quote = None,
            Some(_) => {}
            None if b == b'"' || b == b'\'' => quote = Some(b),
            None if b == b'>' => return Some(idx),
            None => {}
        }
    }
    None
}

fn parse_rels(xml: &str) -> HashMap<String, String> {
    let mut out = HashMap::new();
    for tok in tokenize_xml(xml) {
        if let XmlTok::Open { name, attrs, .. } = tok {
            if local_name(name) == "Relationship" {
                if let (Some(id), Some(target)) =
                    (parse_attr(attrs, "Id"), parse_attr(attrs, "Target"))
                {
                    let normalized = normalize_zip_target(&target);
                    out.insert(id, normalized);
                }
            }
        }
    }
    out
}

fn normalize_zip_target(target: &str) -> String {
    let t = target.trim_start_matches('/');
    if t.starts_with("xl/") {
        t.to_string()
    } else {
        format!("xl/{t}")
    }
}

fn parse_workbook_sheets(xml: &str, rels: &HashMap<String, String>) -> Vec<(String, String)> {
    let mut out = Vec::new();
    for tok in tokenize_xml(xml) {
        if let XmlTok::Open { name, attrs, .. } = tok {
            if local_name(name) == "sheet" {
                let sheet_name = parse_attr(attrs, "name").unwrap_or_default();
                let rid = parse_attr(attrs, "r:id").or_else(|| parse_attr(attrs, "id"));
                if let Some(target) = rid.and_then(|id| rels.get(&id)) {
                    if is_safe_zip_path(target) {
                        out.push((sheet_name, target.clone()));
                    }
                }
            }
        }
    }
    out
}

fn parse_shared_strings(xml: &str) -> Result<Vec<String>, StorageError> {
    let mut strings = Vec::new();
    let mut in_si = false;
    let mut in_t = false;
    let mut cur = String::new();
    for tok in tokenize_xml(xml) {
        match tok {
            XmlTok::Open {
                name, self_closing, ..
            } => match local_name(name) {
                "si" => {
                    in_si = true;
                    cur.clear();
                    if self_closing {
                        strings.push(String::new());
                        in_si = false;
                    }
                }
                "t" if in_si && !self_closing => {
                    in_t = true;
                }
                _ => {}
            },
            XmlTok::Close { name } => match local_name(name) {
                "t" => in_t = false,
                "si" if in_si => {
                    strings.push(std::mem::take(&mut cur));
                    in_si = false;
                    in_t = false;
                }
                _ => {}
            },
            XmlTok::Text(txt) if in_si && in_t => {
                cur.push_str(&unescape_xml(txt));
            }
            _ => {}
        }
    }
    Ok(strings)
}

fn parse_col_index(cell_ref: &str) -> Option<usize> {
    let mut idx = 0usize;
    let mut seen = false;
    for b in cell_ref.bytes() {
        if b.is_ascii_alphabetic() {
            seen = true;
            let digit = (b.to_ascii_uppercase() - b'A') as usize + 1;
            idx = idx.checked_mul(26)?.checked_add(digit)?;
        } else {
            break;
        }
    }
    if seen {
        idx.checked_sub(1)
    } else {
        None
    }
}

fn parse_worksheet_rows(
    xml: &str,
    shared_strings: &[String],
    versioned: bool,
) -> Result<(LedgerVersion, ParsedTable), StorageError> {
    let mut version = LedgerVersion::V1;
    let mut awaiting_v2_header = false;
    let mut header: Option<Vec<String>> = None;
    let mut data_rows: Vec<(i64, Vec<String>)> = Vec::new();

    let mut in_row = false;
    let mut cur_row_num: i64 = 0;
    let mut next_row_num: i64 = 1;
    let mut cur_cells: Vec<String> = Vec::new();

    let mut in_cell = false;
    let mut cur_col_idx: usize = 0;
    let mut cur_cell_type = String::new();
    let mut in_v = false;
    let mut in_is = false;
    let mut in_t = false;
    let mut cell_buf = String::new();

    for tok in tokenize_xml(xml) {
        match tok {
            XmlTok::Open {
                name,
                attrs,
                self_closing,
            } => match local_name(name) {
                "row" => {
                    in_row = true;
                    cur_cells.clear();
                    cur_row_num = parse_attr(attrs, "r")
                        .and_then(|s| s.parse::<i64>().ok())
                        .unwrap_or(next_row_num);
                    next_row_num = cur_row_num + 1;
                    if self_closing {
                        in_row = false;
                    }
                }
                "c" if in_row => {
                    let col_idx = parse_attr(attrs, "r")
                        .and_then(|r| parse_col_index(&r))
                        .unwrap_or(cur_cells.len());
                    cur_col_idx = col_idx;
                    if col_idx >= MAX_ZIP_ENTRIES {
                        return Err(StorageError::Invalid(format!(
                            "{ERR_PREFIX_XLSX}invalid_xlsx: 列索引超出合理范围"
                        )));
                    }
                    cur_cell_type = parse_attr(attrs, "t").unwrap_or_default();
                    cell_buf.clear();
                    if self_closing {
                        if cur_cells.len() <= col_idx {
                            cur_cells.resize(col_idx + 1, String::new());
                        }
                        cur_cells[col_idx] = String::new();
                    } else {
                        in_cell = true;
                    }
                }
                "v" if in_cell && !self_closing => in_v = true,
                "is" if in_cell && !self_closing => in_is = true,
                "t" if in_is && !self_closing => in_t = true,
                _ => {}
            },
            XmlTok::Close { name } => match local_name(name) {
                "t" => in_t = false,
                "is" => in_is = false,
                "v" => in_v = false,
                "c" if in_cell => {
                    let resolved = if cur_cell_type == "s" {
                        let idx = cell_buf.trim().parse::<usize>().map_err(|_| {
                            StorageError::Invalid(format!(
                                "{ERR_PREFIX_XLSX}invalid_xlsx: 共享字符串索引非法"
                            ))
                        })?;
                        shared_strings.get(idx).cloned().ok_or_else(|| {
                            StorageError::Invalid(format!(
                                "{ERR_PREFIX_XLSX}invalid_xlsx: 共享字符串索引越界"
                            ))
                        })?
                    } else {
                        std::mem::take(&mut cell_buf)
                    };
                    if cur_cells.len() <= cur_col_idx {
                        cur_cells.resize(cur_col_idx + 1, String::new());
                    }
                    cur_cells[cur_col_idx] = resolved;
                    in_cell = false;
                    in_v = false;
                    in_is = false;
                    in_t = false;
                }
                "row" if in_row => {
                    let cells = std::mem::take(&mut cur_cells);
                    finalize_worksheet_row(
                        cur_row_num,
                        cells,
                        versioned,
                        &mut version,
                        &mut awaiting_v2_header,
                        &mut header,
                        &mut data_rows,
                    )?;
                    in_row = false;
                }
                _ => {}
            },
            XmlTok::Text(txt) if in_cell && (in_v || (in_is && in_t)) => {
                cell_buf.push_str(&unescape_xml(txt));
            }
            _ => {}
        }
    }

    let Some(header) = header else {
        if awaiting_v2_header {
            return Err(StorageError::Invalid(format!(
                "{ERR_PREFIX_XLSX}invalid_header: v2 标记后缺少 29 列表头"
            )));
        }
        return Err(StorageError::Invalid(format!(
            "{ERR_PREFIX_XLSX}invalid_header: 工作表为空，缺少标准表头"
        )));
    };
    Ok((version, (header, data_rows)))
}

fn finalize_worksheet_row(
    row_num: i64,
    cells: Vec<String>,
    versioned: bool,
    version: &mut LedgerVersion,
    awaiting_v2_header: &mut bool,
    header: &mut Option<Vec<String>>,
    data_rows: &mut Vec<(i64, Vec<String>)>,
) -> Result<(), StorageError> {
    if is_blank_row(&cells) {
        return Ok(());
    }
    if header.is_none() && !*awaiting_v2_header {
        if versioned {
            let mut marker_cells = cells.clone();
            while marker_cells.last().is_some_and(|s| s.is_empty()) {
                marker_cells.pop();
            }
            if marker_cells.len() == 1 && marker_cells[0] == STANDARD_V2_MARKER {
                *version = LedgerVersion::V2;
                *awaiting_v2_header = true;
                return Ok(());
            }
            if marker_cells
                .first()
                .map(|s| s.trim().starts_with("#rstar-standard-ledger-"))
                .unwrap_or(false)
            {
                return Err(StorageError::Invalid(format!(
                    "{ERR_PREFIX_XLSX}standard_ledger_version_unsupported: 此文件需新版 Rstar"
                )));
            }
            let candidate: Vec<String> = cells.iter().map(|s| s.trim().to_string()).collect();
            if candidate.len() == STANDARD_V2_COLUMN_COUNT
                && candidate
                    .iter()
                    .zip(STANDARD_V2_HEADERS.iter())
                    .all(|(got, expected)| got == expected)
            {
                return Err(StorageError::Invalid(format!(
                    "{ERR_PREFIX_XLSX}invalid_header: v2 表头前缺少版本标记"
                )));
            }
            *header = Some(candidate);
            return Ok(());
        }
        *header = Some(cells);
        return Ok(());
    }
    if *awaiting_v2_header {
        let candidate: Vec<String> = cells.iter().map(|s| s.trim().to_string()).collect();
        if candidate.len() != STANDARD_V2_COLUMN_COUNT
            || !candidate
                .iter()
                .zip(STANDARD_V2_HEADERS.iter())
                .all(|(got, expected)| got == expected)
        {
            return Err(StorageError::Invalid(format!(
                "{ERR_PREFIX_XLSX}invalid_header: v2 标记后必须紧跟精确 29 列表头"
            )));
        }
        *header = Some(candidate);
        *awaiting_v2_header = false;
        return Ok(());
    }
    if data_rows.len() >= MAX_DATA_ROWS {
        return Err(StorageError::Invalid(format!(
            "{ERR_PREFIX_XLSX}too_many_rows: 数据行数超过上限 {MAX_DATA_ROWS}"
        )));
    }
    // 标准表：若稀疏尾列为空，补齐至表头宽度（多出的列保留原长度以供报错）。
    let expected_len = header.as_ref().map_or(0, Vec::len);
    let mut cells = cells;
    if cells.len() < expected_len {
        cells.resize(expected_len, String::new());
    }
    data_rows.push((row_num, cells));
    Ok(())
}
