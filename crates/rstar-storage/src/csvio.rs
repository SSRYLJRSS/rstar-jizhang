//! 标准 18 列单表 CSV 导出/导入与导入批次撤销（ADR-0088 / standard-ledger-v1）。
//!
//! 已彻底移除旧版 v1/v2/v3/v4、自定义列映射与支付宝 CSV 预设导入路径；
//! CSV 与 XLSX 共用 [`crate::tabular_import`] 的校验与单事务入库引擎。

use std::path::Path;

use rusqlite::Connection;

use crate::export_preflight::{build_v2_cells, prepare_export_selection};
use crate::repo::account::AccountRepo;
use crate::repo::detail::DetailRepo;
use crate::tabular_import::{
    commit_rows, is_blank_row, query_standard_export_rows, validate_header, ParsedTable,
    TabularImportOptions, ERR_PREFIX_CSV, MAX_DATA_ROWS, STANDARD_HEADER_LINE,
};
use crate::tabular_v2::{
    commit_v2_rows, validate_v2_header, LedgerVersion, STANDARD_V2_COLUMN_COUNT,
    STANDARD_V2_HEADERS, STANDARD_V2_HEADER_LINE, STANDARD_V2_MARKER,
};
use crate::StorageError;

pub use crate::export_preflight::{export_preflight, ExportIssue, ExportPreflight, ExportScope};
pub use crate::tabular_import::{ImportReport, RowIssue};

/// 导出结果（含预检元数据，供 Bridge 加法字段使用）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CsvExportOutcome {
    /// 实际写出的数据行数。
    pub rows: usize,
    /// 范围内普通行金额合计（分）。
    pub amount_sum_cents: i64,
    /// 导出预检结果。
    pub preflight: ExportPreflight,
}

/// 标准 18 列 CSV 表头行。
pub const HEADER: &str = STANDARD_HEADER_LINE;

/// UTF-8 BOM（桌面表格软件识别中文）。
const BOM: char = '\u{FEFF}';

/// 数据行行尾（Excel 友好）。
const LINE_END: &str = "\r\n";

/// 读取 UTF-8 CSV 文本（容忍开头 UTF-8 BOM）。
pub fn read_csv_text(path: &Path) -> Result<String, StorageError> {
    let raw = std::fs::read_to_string(path).map_err(|e| {
        StorageError::Invalid(format!(
            "{ERR_PREFIX_CSV}io: 读取 CSV 失败（须为 UTF-8）: {e}"
        ))
    })?;
    Ok(raw)
}

/// 导出某账本标准 CSV 文本（v1 18 列或触发 v2 时 29 列，含 BOM 与表头；返回数据行数）。
pub fn export_book_to_string(
    conn: &Connection,
    book_id: i64,
    utc_offset_ms: i64,
) -> Result<(String, usize), StorageError> {
    let (content, n, _sum, _preflight) =
        render_csv_export(conn, book_id, 0, 0, utc_offset_ms, ExportScope::Csv)?;
    Ok((content, n))
}

/// 导出到文件并返回含预检元数据的结果（v1/v2 自动选择，先预检后写文件）。
pub fn export_book_to_path_outcome(
    conn: &Connection,
    book_id: i64,
    utc_offset_ms: i64,
    path: &Path,
) -> Result<CsvExportOutcome, StorageError> {
    let (content, rows, amount_sum_cents, preflight) =
        render_csv_export(conn, book_id, 0, 0, utc_offset_ms, ExportScope::Csv)?;
    std::fs::write(path, content)?;
    Ok(CsvExportOutcome {
        rows,
        amount_sum_cents,
        preflight,
    })
}

/// 按时间区间导出到文件并返回含预检元数据的结果。
pub fn export_book_range_to_path_outcome(
    conn: &Connection,
    book_id: i64,
    start_ms: i64,
    end_ms: i64,
    utc_offset_ms: i64,
    path: &Path,
) -> Result<CsvExportOutcome, StorageError> {
    let (content, rows, amount_sum_cents, preflight) = render_csv_export(
        conn,
        book_id,
        start_ms,
        end_ms,
        utc_offset_ms,
        ExportScope::Csv,
    )?;
    std::fs::write(path, content)?;
    Ok(CsvExportOutcome {
        rows,
        amount_sum_cents,
        preflight,
    })
}

fn render_csv_export(
    conn: &Connection,
    book_id: i64,
    start_ms: i64,
    end_ms: i64,
    utc_offset_ms: i64,
    scope: ExportScope,
) -> Result<(String, usize, i64, ExportPreflight), StorageError> {
    let (preflight, selected, amount_sum) =
        prepare_export_selection(conn, book_id, start_ms, end_ms, scope)?;
    if preflight.format_version == "v2" {
        let cells = build_v2_cells(conn, book_id, utc_offset_ms, &selected)?;
        let mut out = standard_v2_csv_prefix();
        for r in &cells {
            out.push_str(&standard_csv_row(r));
        }
        return Ok((out, cells.len(), amount_sum, preflight));
    }
    let start = (start_ms > 0).then_some(start_ms);
    let end = (end_ms > 0).then_some(end_ms);
    let (rows, sum) = query_standard_export_rows(conn, book_id, start, end, utc_offset_ms)?;
    let mut out = standard_csv_prefix();
    for r in &rows {
        out.push_str(&standard_csv_row(r));
    }
    Ok((out, rows.len(), sum, preflight))
}

/// 标准 18 列 CSV 文本前缀（UTF-8 BOM + 表头 + CRLF）。
///
/// 图文包导出的 `ledger.csv` 与标准 CSV 导出共用同一序列化口径。
pub(crate) fn standard_csv_prefix() -> String {
    let mut out = String::from(BOM);
    out.push_str(HEADER);
    out.push_str(LINE_END);
    out
}

pub(crate) fn standard_v2_csv_prefix() -> String {
    let mut out = String::from(BOM);
    out.push_str(STANDARD_V2_MARKER);
    out.push_str(LINE_END);
    out.push_str(STANDARD_V2_HEADER_LINE);
    out.push_str(LINE_END);
    out
}

/// 序列化一条标准 CSV 数据行（RFC 4180 转义 + CRLF；v1/v2 共用）。
pub(crate) fn standard_csv_row(fields: &[String]) -> String {
    let mut out = fields
        .iter()
        .map(|f| csv_escape(f))
        .collect::<Vec<_>>()
        .join(",");
    out.push_str(LINE_END);
    out
}

/// 导出到文件（UTF-8 带 BOM；返回数据行数）。
pub fn export_book_to_path(
    conn: &Connection,
    book_id: i64,
    utc_offset_ms: i64,
    path: &Path,
) -> Result<usize, StorageError> {
    let outcome = export_book_to_path_outcome(conn, book_id, utc_offset_ms, path)?;
    Ok(outcome.rows)
}

/// 按时间区间导出到文件（`start_ms`/`end_ms` 传 0 = 不限；返回 `(行数, 金额合计)`）。
pub fn export_book_range_to_path(
    conn: &Connection,
    book_id: i64,
    start_ms: i64,
    end_ms: i64,
    utc_offset_ms: i64,
    path: &Path,
) -> Result<(usize, i64), StorageError> {
    let outcome =
        export_book_range_to_path_outcome(conn, book_id, start_ms, end_ms, utc_offset_ms, path)?;
    Ok((outcome.rows, outcome.amount_sum_cents))
}

/// 从标准 18 列 CSV 文件导入（支持 `allow_duplicate`）。
pub fn import_book_from_path_with(
    conn: &Connection,
    book_id: i64,
    utc_offset_ms: i64,
    path: &Path,
    now_ms: i64,
    allow_duplicate: bool,
) -> Result<ImportReport, StorageError> {
    let raw_bytes = std::fs::read(path)
        .map_err(|e| StorageError::Invalid(format!("{ERR_PREFIX_CSV}io: 读取 CSV 失败: {e}")))?;
    let text = std::str::from_utf8(&raw_bytes).map_err(|_| {
        StorageError::Invalid(format!(
            "{ERR_PREFIX_CSV}invalid_utf8: CSV 文件须为 UTF-8 编码"
        ))
    })?;
    let file_name = path
        .file_name()
        .map(|n| n.to_string_lossy().to_string())
        .unwrap_or_else(|| "import.csv".to_string());
    let opts = TabularImportOptions {
        source: "csv",
        err_prefix: ERR_PREFIX_CSV,
        file_name,
        utc_offset_ms,
        now_ms,
        allow_duplicate,
    };
    let (version, (header, rows)) = parse_standard_csv_versioned(text)?;
    match version {
        LedgerVersion::V1 => {
            validate_header(&header, ERR_PREFIX_CSV)?;
            commit_rows(conn, book_id, &raw_bytes, rows, &opts)
        }
        LedgerVersion::V2 => {
            validate_v2_header(&header, ERR_PREFIX_CSV)?;
            commit_v2_rows(conn, book_id, &raw_bytes, rows, &opts)
        }
    }
}

/// 从标准 18 列 CSV 文本导入（兼容默认 `allow_duplicate = false`）。
pub fn import_book_from_str(
    conn: &Connection,
    book_id: i64,
    utc_offset_ms: i64,
    text: &str,
    now_ms: i64,
) -> Result<ImportReport, StorageError> {
    import_book_from_str_with(
        conn,
        book_id,
        utc_offset_ms,
        text,
        "import.csv",
        now_ms,
        false,
    )
}

/// 从标准 18 列 CSV 文本导入（可指定文件名与重复开关）。
pub fn import_book_from_str_with(
    conn: &Connection,
    book_id: i64,
    utc_offset_ms: i64,
    text: &str,
    file_name: &str,
    now_ms: i64,
    allow_duplicate: bool,
) -> Result<ImportReport, StorageError> {
    let opts = TabularImportOptions {
        source: "csv",
        err_prefix: ERR_PREFIX_CSV,
        file_name: file_name.to_string(),
        utc_offset_ms,
        now_ms,
        allow_duplicate,
    };
    let (version, (header, rows)) = parse_standard_csv_versioned(text)?;
    match version {
        LedgerVersion::V1 => {
            validate_header(&header, ERR_PREFIX_CSV)?;
            commit_rows(conn, book_id, text.as_bytes(), rows, &opts)
        }
        LedgerVersion::V2 => {
            validate_v2_header(&header, ERR_PREFIX_CSV)?;
            commit_v2_rows(conn, book_id, text.as_bytes(), rows, &opts)
        }
    }
}

/// RFC 4180 CSV 解析：跳过完全空记录，首条非空记录作为表头。
pub fn parse_standard_csv_text(text: &str) -> Result<ParsedTable, StorageError> {
    let body = text.strip_prefix(BOM).unwrap_or(text);
    let records = parse_csv_records(body)?;
    let mut header: Option<Vec<String>> = None;
    let mut rows = Vec::new();
    for (line, fields) in records {
        if is_blank_row(&fields) {
            continue;
        }
        if header.is_none() {
            header = Some(fields);
            continue;
        }
        if rows.len() >= MAX_DATA_ROWS {
            return Err(StorageError::Invalid(format!(
                "{ERR_PREFIX_CSV}too_many_rows: 数据行数超过上限 {MAX_DATA_ROWS}"
            )));
        }
        rows.push((line, fields));
    }
    let header = header.ok_or_else(|| {
        StorageError::Invalid(format!(
            "{ERR_PREFIX_CSV}invalid_header: CSV 为空，缺少标准表头"
        ))
    })?;
    Ok((header, rows))
}

/// RFC 4180 CSV 解析（v1/v2 版本识别）：跳过空记录，首条非空记录识别版本标记。
pub fn parse_standard_csv_versioned(
    text: &str,
) -> Result<(LedgerVersion, ParsedTable), StorageError> {
    let body = text.strip_prefix(BOM).unwrap_or(text);
    let records = parse_csv_records(body)?;
    let mut version = LedgerVersion::V1;
    let mut awaiting_v2_header = false;
    let mut header: Option<Vec<String>> = None;
    let mut rows = Vec::new();
    for (line, fields) in records {
        if is_blank_row(&fields) {
            continue;
        }
        if header.is_none() && !awaiting_v2_header {
            if fields.len() == 1 && fields[0] == STANDARD_V2_MARKER {
                version = LedgerVersion::V2;
                awaiting_v2_header = true;
                continue;
            }
            if fields
                .first()
                .map(|s| s.trim().starts_with("#rstar-standard-ledger-"))
                .unwrap_or(false)
            {
                return Err(StorageError::Invalid(format!(
                    "{ERR_PREFIX_CSV}standard_ledger_version_unsupported: 此文件需新版 Rstar"
                )));
            }
            let candidate: Vec<String> = fields.iter().map(|s| s.trim().to_string()).collect();
            if candidate.len() == STANDARD_V2_COLUMN_COUNT
                && candidate
                    .iter()
                    .zip(STANDARD_V2_HEADERS.iter())
                    .all(|(got, expected)| got == expected)
            {
                return Err(StorageError::Invalid(format!(
                    "{ERR_PREFIX_CSV}invalid_header: v2 表头前缺少版本标记"
                )));
            }
            header = Some(candidate);
            continue;
        }
        if awaiting_v2_header {
            let candidate: Vec<String> = fields.iter().map(|s| s.trim().to_string()).collect();
            if candidate.len() != STANDARD_V2_COLUMN_COUNT
                || !candidate
                    .iter()
                    .zip(STANDARD_V2_HEADERS.iter())
                    .all(|(got, expected)| got == expected)
            {
                return Err(StorageError::Invalid(format!(
                    "{ERR_PREFIX_CSV}invalid_header: v2 标记后必须紧跟精确 29 列表头"
                )));
            }
            header = Some(candidate);
            awaiting_v2_header = false;
            continue;
        }
        if rows.len() >= MAX_DATA_ROWS {
            return Err(StorageError::Invalid(format!(
                "{ERR_PREFIX_CSV}too_many_rows: 数据行数超过上限 {MAX_DATA_ROWS}"
            )));
        }
        rows.push((line, fields));
    }
    let Some(header) = header else {
        if awaiting_v2_header {
            return Err(StorageError::Invalid(format!(
                "{ERR_PREFIX_CSV}invalid_header: v2 标记后缺少 29 列表头"
            )));
        }
        return Err(StorageError::Invalid(format!(
            "{ERR_PREFIX_CSV}invalid_header: CSV 为空，缺少标准表头"
        )));
    };
    Ok((version, (header, rows)))
}

/// 按 RFC 4180 解析全部记录（容忍开头 UTF-8 BOM），返回 `(起始行号, 列值)`。
///
/// 不校验表头/列数，供 `photos.csv` 等非 18 列清单复用同一 CSV 语义。
pub fn parse_csv_records_raw(text: &str) -> Result<Vec<(i64, Vec<String>)>, StorageError> {
    let body = text.strip_prefix(BOM).unwrap_or(text);
    parse_csv_records(body)
}

fn parse_csv_records(input: &str) -> Result<Vec<(i64, Vec<String>)>, StorageError> {
    let mut records: Vec<(i64, Vec<String>)> = Vec::new();
    let mut current_row: Vec<String> = Vec::new();
    let mut field = String::new();
    let mut in_quotes = false;
    let mut field_started_quoted = false;
    let mut line_no: i64 = 1;
    let mut record_start_line: i64 = 1;
    let mut chars = input.chars().peekable();

    while let Some(ch) = chars.next() {
        if in_quotes {
            if ch == '"' {
                if chars.peek() == Some(&'"') {
                    let _ = chars.next();
                    field.push('"');
                } else {
                    in_quotes = false;
                }
            } else {
                if ch == '\n' {
                    line_no += 1;
                } else if ch == '\r' {
                    if chars.peek() == Some(&'\n') {
                        let _ = chars.next();
                    }
                    line_no += 1;
                    field.push('\n');
                    continue;
                }
                field.push(ch);
            }
            continue;
        }

        match ch {
            '"' => {
                if field.is_empty() && !field_started_quoted {
                    in_quotes = true;
                    field_started_quoted = true;
                } else {
                    return Err(StorageError::Invalid(format!(
                        "{ERR_PREFIX_CSV}invalid_csv: 第 {line_no} 行存在未转义引号"
                    )));
                }
            }
            ',' => {
                current_row.push(std::mem::take(&mut field));
                field_started_quoted = false;
            }
            '\r' => {
                if chars.peek() == Some(&'\n') {
                    let _ = chars.next();
                }
                current_row.push(std::mem::take(&mut field));
                records.push((record_start_line, std::mem::take(&mut current_row)));
                field_started_quoted = false;
                line_no += 1;
                record_start_line = line_no;
            }
            '\n' => {
                current_row.push(std::mem::take(&mut field));
                records.push((record_start_line, std::mem::take(&mut current_row)));
                field_started_quoted = false;
                line_no += 1;
                record_start_line = line_no;
            }
            _ => {
                if field_started_quoted {
                    return Err(StorageError::Invalid(format!(
                        "{ERR_PREFIX_CSV}invalid_csv: 第 {line_no} 行引号闭合后存在多余字符"
                    )));
                }
                field.push(ch);
            }
        }
    }

    if in_quotes {
        return Err(StorageError::Invalid(format!(
            "{ERR_PREFIX_CSV}invalid_csv: 第 {record_start_line} 行存在未闭合引号"
        )));
    }
    if !field.is_empty() || !current_row.is_empty() {
        current_row.push(field);
        records.push((record_start_line, current_row));
    }
    Ok(records)
}

pub(crate) fn csv_escape(field: &str) -> String {
    if field.contains([',', '"', '\n', '\r']) {
        let mut out = String::with_capacity(field.len() + 2);
        out.push('"');
        for ch in field.chars() {
            if ch == '"' {
                out.push('"');
            }
            out.push(ch);
        }
        out.push('"');
        out
    } else {
        field.to_string()
    }
}

#[derive(Default)]
struct UndoPlan {
    to_delete: Vec<i64>,
    to_restore: Vec<i64>,
}

impl UndoPlan {
    fn push_delete(&mut self, id: i64) {
        if !self.to_delete.contains(&id) {
            self.to_delete.push(id);
        }
    }

    fn push_restore(&mut self, id: i64) {
        if !self.to_restore.contains(&id) {
            self.to_restore.push(id);
        }
    }
}

fn plan_undo_batch(
    conn: &Connection,
    batch_id: i64,
    seed_ids: &[i64],
    book_id: i64,
) -> Result<UndoPlan, StorageError> {
    let d_repo = DetailRepo::new(conn);
    let mut plan = UndoPlan::default();
    let mut seen: Vec<i64> = Vec::new();
    let mut results_seen: Vec<i64> = Vec::new();
    let mut stack: Vec<i64> = seed_ids.to_vec();
    while let Some(id) = stack.pop() {
        if seen.contains(&id) {
            continue;
        }
        seen.push(id);
        let row = d_repo.get(id)?;
        if !row.deleted {
            plan.push_delete(id);
        }

        {
            let mut stmt = conn.prepare(
                "SELECT id FROM details
                 WHERE split_parent_id = ?1 AND deleted = 0 AND book_id = ?2",
            )?;
            let children = stmt
                .query_map(rusqlite::params![id, book_id], |r| r.get::<_, i64>(0))?
                .collect::<Result<Vec<_>, _>>()?;
            for child in children {
                plan.push_delete(child);
                stack.push(child);
            }
        }

        let Some(result_id) = row.merged_into_id else {
            continue;
        };
        if results_seen.contains(&result_id) {
            continue;
        }
        results_seen.push(result_id);
        let result = d_repo.get(result_id)?;
        let sources = d_repo.list_merge_sources(result_id)?;
        if sources.is_empty() {
            return Err(StorageError::Invalid(
                "合并结果缺少来源，无法撤销本次导入".into(),
            ));
        }
        let sum = sources
            .iter()
            .try_fold(0i64, |acc, s| acc.checked_add(s.amount_cents))
            .ok_or_else(|| StorageError::Invalid("合并金额溢出".into()))?;
        let all_from_batch = sources.iter().all(|s| s.import_batch_id == Some(batch_id));
        if all_from_batch {
            if !result.deleted {
                plan.push_delete(result_id);
                stack.push(result_id);
            }
            continue;
        }
        if result.deleted
            || sum != result.amount_cents
            || result.refund_amount_cents.unwrap_or(0) != 0
            || result.is_pre
            || !d_repo.list_refunds(result_id)?.is_empty()
            || !d_repo.list_combo_group(result_id)?.is_empty()
        {
            return Err(StorageError::Invalid(
                "合并结果已被修改，无法无损撤销本次导入".into(),
            ));
        }
        for s in &sources {
            if s.import_batch_id == Some(batch_id) {
                continue;
            }
            if s.deleted && s.merged_into_id == Some(result_id) && s.split_parent_id.is_none() {
                plan.push_restore(s.id);
            } else {
                return Err(StorageError::Invalid(
                    "合并来源不可无损拆回，无法撤销本次导入".into(),
                ));
            }
        }
        plan.push_delete(result_id);
        stack.push(result_id);
    }
    Ok(plan)
}

/// 撤销一次导入批次（软删该批次明细与其拆分/合并派生行，并重算余额）。
///
/// 历史 `source LIKE 'xxjz-%'` 批次为只读历史归档，明确拒绝撤销（ADR-0088）。
pub fn undo_import_batch(
    conn: &Connection,
    book_id: i64,
    batch_id: i64,
) -> Result<usize, StorageError> {
    let (batch_book, source): (i64, String) = conn
        .query_row(
            "SELECT book_id, source FROM import_batches WHERE id = ?1 AND deleted = 0",
            [batch_id],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .map_err(|_| StorageError::Invalid("导入批次不存在或已撤销".into()))?;
    if batch_book != book_id {
        return Err(StorageError::Invalid("导入批次不属于当前账本".into()));
    }
    if source.starts_with("xxjz-") {
        return Err(StorageError::Invalid(
            "历史小星导入批次为只读归档，不支持撤销".into(),
        ));
    }
    let seed_ids: Vec<i64> = {
        let mut stmt = conn.prepare(
            "SELECT id FROM details
             WHERE book_id = ?1 AND import_batch_id = ?2
             ORDER BY id",
        )?;
        let rows = stmt.query_map(rusqlite::params![book_id, batch_id], |row| {
            row.get::<_, i64>(0)
        })?;
        rows.collect::<Result<Vec<_>, _>>()?
    };
    if seed_ids.is_empty() {
        return Err(StorageError::Invalid("导入批次没有明细".into()));
    }
    let plan = plan_undo_batch(conn, batch_id, &seed_ids, book_id)?;

    let tx = conn.unchecked_transaction()?;
    let mut accounts: Vec<i64> = Vec::new();
    {
        let push_accounts = |id: i64, accounts: &mut Vec<i64>| -> Result<(), StorageError> {
            let row = DetailRepo::new(&tx).get(id)?;
            for a in [row.account_id, row.target_account_id, row.refund_account_id]
                .into_iter()
                .flatten()
            {
                if !accounts.contains(&a) {
                    accounts.push(a);
                }
            }
            Ok(())
        };
        for id in &plan.to_delete {
            push_accounts(*id, &mut accounts)?;
        }
        for id in &plan.to_restore {
            push_accounts(*id, &mut accounts)?;
        }
    }
    for id in &plan.to_delete {
        tx.execute(
            "UPDATE details SET deleted = 1 WHERE id = ?1 AND deleted = 0",
            [id],
        )?;
    }
    for id in &plan.to_restore {
        tx.execute(
            "UPDATE details SET deleted = 0, merged_into_id = NULL
             WHERE id = ?1 AND deleted = 1",
            [id],
        )?;
    }
    tx.execute(
        "UPDATE import_batches SET status = 2, deleted = 1 WHERE id = ?1",
        [batch_id],
    )?;
    let a_repo = AccountRepo::new(&tx);
    for id in accounts {
        a_repo.recalc_balance(id)?;
    }
    tx.commit()?;
    Ok(plan.to_delete.len())
}
