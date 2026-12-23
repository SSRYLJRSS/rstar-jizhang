//! `photo-package-v1` 导出引擎（ADR-0092 / docs/import/photo-package-v1.md）。
//!
//! 分层：
//! 1. [`build_photo_export_snapshot`]：调用方短连接内只读业务行、`detail_id`/
//!    `import_batch_id`/`img_json` 与当前照片代目录后释放 DB 锁。
//! 2. [`probe_photo_export_snapshot`] / [`scan_photo_export_snapshot`]：锁外只读
//!    stat/读取照片并按 `img_json` 原顺序汇总缺图、不可打包与损坏引用。
//! 3. [`run_photo_export`]：无锁 worker 流式写 `out_path.part`，flush/sync 后原子
//!    `rename` 为最终 ZIP；不写 DB、不取写门、不改既有照片。

use std::fs::File;
use std::io::{self, BufWriter, Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};

use rusqlite::{Connection, OptionalExtension};
use sha2::{Digest, Sha256};
use zip::write::SimpleFileOptions;
use zip::{CompressionMethod, ZipWriter};

use crate::csvio::{standard_csv_prefix, standard_csv_row, standard_v2_csv_prefix};
use crate::export_preflight::{build_v2_cells, prepare_export_selection, ExportScope};
use crate::photo_package::{
    MAX_MANIFEST_BYTES, MAX_PHOTOS, MAX_PHOTOS_TOTAL_BYTES, MAX_SKIP_ITEMS, MAX_ZIP_BYTES,
    MAX_ZIP_ENTRIES,
};
use crate::photo_sync::{current_generation_state, photo_key_of, CurrentGenerationState};
use crate::tabular_import::{
    query_standard_export_rows_with_meta, StandardExportRow, MAX_DATA_ROWS,
};
use crate::StorageError;

/// 导出稳定错误前缀（Bridge 按 `PHOTO_EXPORT_ERR:<code>` 映射稳定码/本地化文案）。
pub const PHOTO_EXPORT_ERR_PREFIX: &str = "PHOTO_EXPORT_ERR:";
/// 空间预检固定预留（8 MiB）。
pub const EXPORT_SPACE_RESERVE_BYTES: i64 = 8 * 1024 * 1024;

const MAX_PHOTO_BYTES: u64 = 8 * 1024 * 1024;
const PHOTOS_CSV_HEADER: &str = "数据行号,图片顺序,图片路径,SHA256\n";
const MAX_WRITE_RETRIES: u32 = 4;
const PHOTO_KEY_MAX_CHARS: usize = 200;
const PHOTO_KEY_MAX_SEGMENTS: usize = 6;

fn export_err(code: &str, detail: &str) -> StorageError {
    StorageError::Invalid(format!("{PHOTO_EXPORT_ERR_PREFIX}{code}: {detail}"))
}

fn write_err(detail: &str, error: impl std::fmt::Display) -> StorageError {
    export_err("export_write_error", &format!("{detail}: {error}"))
}

/// 只读导出预检结果（字段与冻结 `PhotoExportProbeDto` 对齐）。
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct PhotoExportProbe {
    /// 回显入参 `exported_at_ms`。
    pub exported_at_ms: i64,
    /// 业务流水行数。
    pub ledger_rows: i64,
    /// 有效图片引用数（含缺图/不可打包，不含非法元素）。
    pub referenced_photos: i64,
    /// 可随包图片数。
    pub included_photos: i64,
    /// 缺图跳过数。
    pub missing_photos: i64,
    /// 不可打包跳过数。
    pub unsupported_photos: i64,
    /// 损坏/非法引用跳过数。
    pub invalid_refs: i64,
    /// 最终写入 ZIP 的全部图片条目原始字节总和（含重复条目）。
    pub included_photo_bytes: i64,
    /// 标准 18 列 `ledger.csv` 的最终字节数。
    pub ledger_csv_bytes: i64,
    /// `ledger_csv_bytes + included_photo_bytes + 8 MiB`。
    pub required_export_bytes: i64,
    /// `export-manifest.json` 最终严格 JSON 字节数。
    pub manifest_bytes: i64,
}

/// 一条跳过项（缺图/不可打包/损坏引用共用）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PhotoExportSkipItem {
    /// 导出数据行号（1 起）。
    pub data_row: i64,
    /// 原 `img_json` 数组引用位置（1 起）；整行语法损坏为 `None`。
    pub source_order: Option<i64>,
    /// 非法元素可确定的原数组下标（0 起）；其余为 `None`。
    pub source_index: Option<i64>,
    /// 明细主键。
    pub detail_id: i64,
    /// 来源导入批次 id；无批次为 0。
    pub source_batch_id: i64,
    /// 合法相对键；损坏/非法引用固定空串。
    pub key: String,
    /// 固定原因枚举。
    pub reason: String,
}

/// 导出成功报告（字段与冻结 `PhotoExportReportDto` 对齐）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PhotoExportReport {
    /// 最终 ZIP 路径。
    pub path: String,
    /// 业务流水行数。
    pub ledger_rows: i64,
    /// 随包图片数。
    pub photos_included: i64,
    /// 缺图跳过数。
    pub photos_skipped_missing: i64,
    /// 不可打包跳过数。
    pub photos_skipped_unsupported: i64,
    /// 损坏/非法引用跳过数。
    pub photos_skipped_invalid: i64,
    /// 最终写入 ZIP 的全部图片条目原始字节总和（含重复条目）。
    pub photo_bytes: i64,
    /// 缺图清单。
    pub missing_photos: Vec<PhotoExportSkipItem>,
    /// 不可打包清单。
    pub unsupported_photos: Vec<PhotoExportSkipItem>,
    /// 损坏/非法引用清单。
    pub invalid_refs: Vec<PhotoExportSkipItem>,
}

/// 导出进度快照（与冻结 `PhotoExportProgressDto` 的进度字段对齐）。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct PhotoExportProgress {
    /// 已处理图片数。
    pub processed_photos: i64,
    /// 随包图片总数。
    pub total_photos: i64,
    /// 已处理账单数据行数。
    pub processed_rows: i64,
    /// 账单数据行总数。
    pub total_rows: i64,
}

/// 导出 worker 钩子：取消检查、进度回报与进入 Finalizing 前的状态切换。
#[derive(Default)]
pub struct PhotoExportHooks<'a> {
    /// 返回 true 表示已请求取消。
    pub is_canceled: Option<&'a dyn Fn() -> bool>,
    /// 进度回调。
    pub on_progress: Option<&'a dyn Fn(&PhotoExportProgress)>,
    /// 所有条目写完后、flush/sync/rename 前调用一次；返回 false 表示取消生效。
    pub enter_finalizing: Option<&'a dyn Fn() -> bool>,
}

impl PhotoExportHooks<'_> {
    fn canceled(&self) -> bool {
        self.is_canceled.is_some_and(|f| f())
    }

    fn progress(&self, progress: &PhotoExportProgress) {
        if let Some(on_progress) = self.on_progress {
            on_progress(progress);
        }
    }

    fn enter_finalizing(&self) -> bool {
        self.enter_finalizing.is_none_or(|f| f())
    }
}

/// 导出参数（Bridge `photo_export_begin` 传入；`out_path` 已由调用方校验为 App 临时目录）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PhotoExportOptions {
    /// 目标账本 id。
    pub book_id: i64,
    /// 调用方本地时区相对 UTC 的偏移毫秒。
    pub utc_offset_ms: i64,
    /// 导出时间（UTC 毫秒），写入 manifest 并参与确定性字节。
    pub exported_at_ms: i64,
    /// 照片根目录（含 `CURRENT`）。
    pub photo_root: PathBuf,
    /// 最终 ZIP 输出路径（worker 先写同路径 `.part` 再原子 rename）。
    pub out_path: PathBuf,
    /// 输出卷可用字节（预检与 `required_export_bytes` 比较）。
    pub available_bytes: i64,
}

/// 一条导出业务流水行（18/29 列 + 导出元数据）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PhotoExportRow {
    /// 导出数据行号（1 起，按完整导出账本计数）。
    pub data_row: i64,
    /// 明细主键。
    pub detail_id: i64,
    /// 来源导入批次 id；无批次为 0。
    pub source_batch_id: i64,
    /// 原始 `img_json`。
    pub img_json: Option<String>,
    /// 标准 18 列（v1）或 29 列（v2）值。
    pub cells: Vec<String>,
}

/// 快照时的当前照片代状态。
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PhotoExportGeneration {
    /// 当前代合法且 `photos/` 目录存在。
    Valid(PathBuf),
    /// `CURRENT` 缺失/非法或当前代 `photos/` 目录不存在。
    MissingOrInvalid,
}

/// 只读导出快照：业务行 + 当前代目录（在 DB 锁外使用）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PhotoExportSnapshot {
    /// 导出参数。
    pub opts: PhotoExportOptions,
    /// 包格式版本（`"v1"` 或 `"v2"`）。
    pub format_version: String,
    /// 按 `time_ms ASC, id ASC` 排序的业务行（v2 含退款行）。
    pub rows: Vec<PhotoExportRow>,
    /// 快照时的当前照片代。
    pub generation: PhotoExportGeneration,
}

/// 预检/begin 复用的扫描结果。
#[derive(Debug, Clone)]
pub struct PhotoExportScan {
    /// 业务流水行数。
    pub ledger_rows: i64,
    /// 有效图片引用数。
    pub referenced_photos: i64,
    /// 可随包图片数。
    pub included_photos: usize,
    /// 缺图跳过数。
    pub missing_photos: usize,
    /// 不可打包跳过数。
    pub unsupported_photos: usize,
    /// 损坏/非法引用跳过数。
    pub invalid_refs: usize,
    /// 随包图片原始字节合计（含重复条目）。
    pub included_photo_bytes: u64,
    /// `ledger.csv` 字节数。
    pub ledger_csv_bytes: u64,
    /// `export-manifest.json` 字节数。
    pub manifest_bytes: u64,
    /// 预测的最终 ZIP 字节数。
    pub zip_bytes: u64,
    /// `ledger_csv_bytes + included_photo_bytes + 8 MiB`。
    pub required_export_bytes: i64,
    manifest_text: String,
    photos_csv: String,
    plan: ExportPlan,
}

/// 只读构建导出快照：校验账本存在且未删、读取业务行与当前照片代状态。
///
/// 调用方应只在这一步持有 DB 连接/锁；后续扫描与写包都在锁外。
pub fn build_photo_export_snapshot(
    conn: &Connection,
    opts: PhotoExportOptions,
) -> Result<PhotoExportSnapshot, StorageError> {
    let exists: Option<i64> = conn
        .query_row(
            "SELECT id FROM books WHERE id = ?1 AND deleted = 0",
            [opts.book_id],
            |row| row.get(0),
        )
        .optional()?;
    if exists.is_none() {
        return Err(export_err("book_not_found", "账本不存在或已删除"));
    }
    // 同一内部预检：结构/引用/退款一致性阻塞在写文件前拒绝；v2 触发内容输出 v2 包。
    let (preflight, selected_rows, _sum) =
        prepare_export_selection(conn, opts.book_id, 0, 0, ExportScope::PhotoPackage)?;
    let (format_version, rows) = if preflight.needs_v2 {
        if selected_rows.len() > MAX_DATA_ROWS {
            return Err(export_err("export_limit_exceeded", "业务流水超过上限"));
        }
        let cells = build_v2_cells(conn, opts.book_id, opts.utc_offset_ms, &selected_rows)?;
        if cells.len() != selected_rows.len() {
            return Err(export_err("internal_error", "v2 导出序列化行数不一致"));
        }
        let mut rows = Vec::with_capacity(selected_rows.len());
        for (index, (row, cells)) in selected_rows.into_iter().zip(cells).enumerate() {
            let data_row = i64::try_from(index.saturating_add(1))
                .map_err(|_| export_err("export_limit_exceeded", "业务流水超过上限"))?;
            rows.push(PhotoExportRow {
                data_row,
                detail_id: row.detail.id,
                source_batch_id: row.detail.import_batch_id.unwrap_or(0),
                img_json: row.detail.img_json,
                cells: cells.to_vec(),
            });
        }
        ("v2".to_string(), rows)
    } else {
        let rows_meta = query_standard_export_rows_with_meta(
            conn,
            opts.book_id,
            None,
            None,
            opts.utc_offset_ms,
        )?;
        if rows_meta.len() > MAX_DATA_ROWS {
            return Err(export_err("export_limit_exceeded", "业务流水超过上限"));
        }
        let mut rows = Vec::with_capacity(rows_meta.len());
        for (index, row) in rows_meta.into_iter().enumerate() {
            let data_row = i64::try_from(index.saturating_add(1))
                .map_err(|_| export_err("export_limit_exceeded", "业务流水超过上限"))?;
            rows.push(export_row(data_row, row));
        }
        ("v1".to_string(), rows)
    };
    let generation = match current_generation_state(&opts.photo_root) {
        CurrentGenerationState::Valid(generation) => {
            let photos_dir = opts.photo_root.join(generation).join("photos");
            if photos_dir.is_dir() {
                PhotoExportGeneration::Valid(photos_dir)
            } else {
                PhotoExportGeneration::MissingOrInvalid
            }
        }
        _ => PhotoExportGeneration::MissingOrInvalid,
    };
    Ok(PhotoExportSnapshot {
        opts,
        format_version,
        rows,
        generation,
    })
}

fn export_row(data_row: i64, row: StandardExportRow) -> PhotoExportRow {
    PhotoExportRow {
        data_row,
        detail_id: row.detail_id,
        source_batch_id: row.import_batch_id,
        img_json: row.img_json,
        cells: row.cells.to_vec(),
    }
}

/// 存储层只读预检便捷入口（测试/连接级调用共用同一快照与扫描实现）。
pub fn photo_export_probe(
    conn: &Connection,
    photo_root: &Path,
    book_id: i64,
    utc_offset_ms: i64,
    exported_at_ms: i64,
) -> Result<PhotoExportProbe, StorageError> {
    let snapshot = build_photo_export_snapshot(
        conn,
        PhotoExportOptions {
            book_id,
            utc_offset_ms,
            exported_at_ms,
            photo_root: photo_root.to_path_buf(),
            out_path: PathBuf::new(),
            available_bytes: 0,
        },
    )?;
    probe_photo_export_snapshot(&snapshot)
}

/// 锁外只读预检快照：0 行返回全 0 且回显 `exported_at_ms`。
pub fn probe_photo_export_snapshot(
    snapshot: &PhotoExportSnapshot,
) -> Result<PhotoExportProbe, StorageError> {
    if snapshot.rows.is_empty() {
        return Ok(PhotoExportProbe {
            exported_at_ms: snapshot.opts.exported_at_ms,
            ..Default::default()
        });
    }
    let scan = scan_photo_export_snapshot(snapshot)?;
    Ok(PhotoExportProbe {
        exported_at_ms: snapshot.opts.exported_at_ms,
        ledger_rows: scan.ledger_rows,
        referenced_photos: scan.referenced_photos,
        included_photos: i64::try_from(scan.included_photos).unwrap_or(i64::MAX),
        missing_photos: i64::try_from(scan.missing_photos).unwrap_or(i64::MAX),
        unsupported_photos: i64::try_from(scan.unsupported_photos).unwrap_or(i64::MAX),
        invalid_refs: i64::try_from(scan.invalid_refs).unwrap_or(i64::MAX),
        included_photo_bytes: i64::try_from(scan.included_photo_bytes).unwrap_or(i64::MAX),
        ledger_csv_bytes: i64::try_from(scan.ledger_csv_bytes).unwrap_or(i64::MAX),
        required_export_bytes: scan.required_export_bytes,
        manifest_bytes: i64::try_from(scan.manifest_bytes).unwrap_or(i64::MAX),
    })
}

/// 锁外扫描并复检全部限额（probe 与 begin 预检共用）。
pub fn scan_photo_export_snapshot(
    snapshot: &PhotoExportSnapshot,
) -> Result<PhotoExportScan, StorageError> {
    if snapshot.rows.is_empty() {
        return Err(export_err("no_ledger_rows", "无业务流水可导出"));
    }
    let hooks = PhotoExportHooks::default();
    let plan = scan_plan(snapshot, &hooks)?;
    finalize_scan(snapshot, plan)
}

// ---------------------------------------------------------------------------
// `img_json` 严格解析（保留原数组下标，损坏/非法引用脱敏）
// ---------------------------------------------------------------------------

mod strict_json {
    /// 严格 JSON 值：仅整数（浮点不参与引用解析，单独占位以拒绝当作字符串）。
    #[derive(Debug, Clone, PartialEq, Eq)]
    pub enum Value {
        Null,
        Bool(bool),
        Int(i64),
        Float,
        Str(String),
        Arr(Vec<Value>),
        Obj(Vec<(String, Value)>),
    }

    const MAX_DEPTH: usize = 64;

    struct Parser<'a> {
        chars: std::iter::Peekable<std::str::Chars<'a>>,
        depth: usize,
    }

    impl<'a> Parser<'a> {
        fn new(text: &'a str) -> Self {
            Self {
                chars: text.chars().peekable(),
                depth: 0,
            }
        }

        fn peek(&mut self) -> Option<char> {
            self.chars.peek().copied()
        }

        fn next(&mut self) -> Option<char> {
            self.chars.next()
        }

        fn skip_ws(&mut self) {
            while matches!(self.peek(), Some(' ' | '\t' | '\n' | '\r')) {
                let _ = self.next();
            }
        }

        fn parse_value(&mut self) -> Option<Value> {
            self.skip_ws();
            match self.peek()? {
                'n' => {
                    self.literal("null")?;
                    Some(Value::Null)
                }
                't' => {
                    self.literal("true")?;
                    Some(Value::Bool(true))
                }
                'f' => {
                    self.literal("false")?;
                    Some(Value::Bool(false))
                }
                '"' => self.parse_string().map(Value::Str),
                '[' => self.parse_array(),
                '{' => self.parse_object(),
                '-' | '0'..='9' => self.parse_number(),
                _ => None,
            }
        }

        fn literal(&mut self, lit: &str) -> Option<()> {
            for expected in lit.chars() {
                if self.next()? != expected {
                    return None;
                }
            }
            Some(())
        }

        fn parse_string(&mut self) -> Option<String> {
            if self.next()? != '"' {
                return None;
            }
            let mut out = String::new();
            loop {
                let ch = self.next()?;
                match ch {
                    '"' => return Some(out),
                    '\\' => {
                        let esc = self.next()?;
                        match esc {
                            '"' => out.push('"'),
                            '\\' => out.push('\\'),
                            '/' => out.push('/'),
                            'b' => out.push('\u{08}'),
                            'f' => out.push('\u{0c}'),
                            'n' => out.push('\n'),
                            'r' => out.push('\r'),
                            't' => out.push('\t'),
                            'u' => {
                                let unit = self.parse_hex4()?;
                                if (0xD800..=0xDBFF).contains(&unit) {
                                    if self.next()? != '\\' || self.next()? != 'u' {
                                        return None;
                                    }
                                    let low = self.parse_hex4()?;
                                    if !(0xDC00..=0xDFFF).contains(&low) {
                                        return None;
                                    }
                                    let cp = 0x10000 + ((unit - 0xD800) << 10) + (low - 0xDC00);
                                    out.push(char::from_u32(cp)?);
                                } else if (0xDC00..=0xDFFF).contains(&unit) {
                                    return None;
                                } else {
                                    out.push(char::from_u32(unit)?);
                                }
                            }
                            _ => return None,
                        }
                    }
                    c if (c as u32) < 0x20 => return None,
                    c => out.push(c),
                }
            }
        }

        fn parse_hex4(&mut self) -> Option<u32> {
            let mut value = 0u32;
            for _ in 0..4 {
                let ch = self.next()?;
                let digit = ch.to_digit(16)?;
                value = value * 16 + digit;
            }
            Some(value)
        }

        fn parse_number(&mut self) -> Option<Value> {
            let mut raw = String::new();
            if self.peek() == Some('-') {
                raw.push(self.next()?);
            }
            match self.peek()? {
                '0' => {
                    raw.push(self.next()?);
                    if matches!(self.peek(), Some('0'..='9')) {
                        return None;
                    }
                }
                '1'..='9' => {
                    while matches!(self.peek(), Some('0'..='9')) {
                        raw.push(self.next()?);
                    }
                }
                _ => return None,
            }
            let mut is_float = false;
            if self.peek() == Some('.') {
                is_float = true;
                raw.push(self.next()?);
                let mut digits = 0;
                while matches!(self.peek(), Some('0'..='9')) {
                    raw.push(self.next()?);
                    digits += 1;
                }
                if digits == 0 {
                    return None;
                }
            }
            if matches!(self.peek(), Some('e' | 'E')) {
                is_float = true;
                raw.push(self.next()?);
                if matches!(self.peek(), Some('+' | '-')) {
                    raw.push(self.next()?);
                }
                let mut digits = 0;
                while matches!(self.peek(), Some('0'..='9')) {
                    raw.push(self.next()?);
                    digits += 1;
                }
                if digits == 0 {
                    return None;
                }
            }
            if is_float {
                Some(Value::Float)
            } else {
                raw.parse::<i64>().ok().map(Value::Int)
            }
        }

        fn parse_array(&mut self) -> Option<Value> {
            if self.next()? != '[' {
                return None;
            }
            self.depth += 1;
            if self.depth > MAX_DEPTH {
                return None;
            }
            let mut items = Vec::new();
            self.skip_ws();
            if self.peek() == Some(']') {
                let _ = self.next();
                self.depth -= 1;
                return Some(Value::Arr(items));
            }
            loop {
                items.push(self.parse_value()?);
                self.skip_ws();
                match self.next()? {
                    ',' => continue,
                    ']' => {
                        self.depth -= 1;
                        return Some(Value::Arr(items));
                    }
                    _ => return None,
                }
            }
        }

        fn parse_object(&mut self) -> Option<Value> {
            if self.next()? != '{' {
                return None;
            }
            self.depth += 1;
            if self.depth > MAX_DEPTH {
                return None;
            }
            let mut fields: Vec<(String, Value)> = Vec::new();
            self.skip_ws();
            if self.peek() == Some('}') {
                let _ = self.next();
                self.depth -= 1;
                return Some(Value::Obj(fields));
            }
            loop {
                self.skip_ws();
                let key = self.parse_string()?;
                if fields.iter().any(|(existing, _)| *existing == key) {
                    return None;
                }
                self.skip_ws();
                if self.next()? != ':' {
                    return None;
                }
                let value = self.parse_value()?;
                fields.push((key, value));
                self.skip_ws();
                match self.next()? {
                    ',' => continue,
                    '}' => {
                        self.depth -= 1;
                        return Some(Value::Obj(fields));
                    }
                    _ => return None,
                }
            }
        }
    }

    /// 解析严格 JSON（拒绝重复键、非法转义、控制字符与尾随垃圾）。
    pub fn parse(text: &str) -> Option<Value> {
        let mut parser = Parser::new(text);
        let value = parser.parse_value()?;
        parser.skip_ws();
        if parser.peek().is_some() {
            return None;
        }
        Some(value)
    }
}

enum RowRefs {
    NoPhotos,
    WholeRowInvalid,
    Items(Vec<ParsedRef>),
}

enum ParsedRef {
    Valid {
        key: String,
        source_order: i64,
    },
    Invalid {
        source_order: i64,
        source_index: i64,
        reason: &'static str,
    },
}

fn is_control_char(ch: char) -> bool {
    let code = ch as u32;
    code <= 0x1F || code == 0x7F
}

/// manifest `key` 字段允许的安全相对键（≤200 字符、≤6 层、无穿越/盘符/控制字符）。
fn is_valid_source_key(key: &str) -> bool {
    if key.is_empty() || key.chars().count() > PHOTO_KEY_MAX_CHARS {
        return false;
    }
    if key.starts_with('/') || key.contains('\\') || key.chars().any(is_control_char) {
        return false;
    }
    if key.len() >= 2 && key.as_bytes()[1] == b':' && key.as_bytes()[0].is_ascii_alphabetic() {
        return false;
    }
    let segments: Vec<&str> = key.split('/').collect();
    segments.len() <= PHOTO_KEY_MAX_SEGMENTS
        && segments
            .iter()
            .all(|seg| !seg.is_empty() && *seg != "." && *seg != "..")
}

fn parse_row_refs(img_json: Option<&str>) -> RowRefs {
    let Some(text) = img_json else {
        return RowRefs::NoPhotos;
    };
    if text.trim().is_empty() {
        return RowRefs::NoPhotos;
    }
    let Some(strict_json::Value::Obj(mut fields)) = strict_json::parse(text) else {
        return RowRefs::WholeRowInvalid;
    };
    if fields.len() != 1 {
        return RowRefs::WholeRowInvalid;
    }
    let (name, value) = fields.remove(0);
    if name != "s" {
        return RowRefs::WholeRowInvalid;
    }
    let strict_json::Value::Arr(items) = value else {
        return RowRefs::WholeRowInvalid;
    };
    let mut out = Vec::with_capacity(items.len());
    for (index, item) in items.into_iter().enumerate() {
        let source_index = i64::try_from(index).unwrap_or(i64::MAX);
        let source_order = source_index.saturating_add(1);
        match item {
            strict_json::Value::Str(raw) => {
                if raw.is_empty() {
                    continue;
                }
                match photo_key_of(&raw) {
                    Some(key) if is_valid_source_key(&key) => {
                        out.push(ParsedRef::Valid { key, source_order })
                    }
                    _ => out.push(ParsedRef::Invalid {
                        source_order,
                        source_index,
                        reason: "unsupported_format",
                    }),
                }
            }
            _ => out.push(ParsedRef::Invalid {
                source_order,
                source_index,
                reason: "read_error",
            }),
        }
    }
    RowRefs::Items(out)
}

// ---------------------------------------------------------------------------
// 照片探测与扫描
// ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
struct IncludedPhoto {
    data_row: i64,
    order: i64,
    rel_path: String,
    sha256: String,
    ext: &'static str,
    size: u64,
    source_path: PathBuf,
}

#[derive(Debug, Clone, Default)]
struct ExportPlan {
    included: Vec<IncludedPhoto>,
    missing: Vec<PhotoExportSkipItem>,
    unsupported: Vec<PhotoExportSkipItem>,
    invalid: Vec<PhotoExportSkipItem>,
    photo_bytes: u64,
    referenced_photos: i64,
}

enum PhotoProbe {
    Missing,
    Unsupported(&'static str),
    Included {
        ext: &'static str,
        size: u64,
        sha256: String,
    },
}

fn detect_magic(data: &[u8]) -> Option<&'static str> {
    if data.starts_with(&[0xFF, 0xD8, 0xFF]) {
        Some("jpg")
    } else if data.starts_with(&[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) {
        Some("png")
    } else if data.len() >= 12 && &data[0..4] == b"RIFF" && &data[8..12] == b"WEBP" {
        Some("webp")
    } else {
        None
    }
}

fn sha256_hex(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let digest = Sha256::digest(bytes);
    let mut out = String::with_capacity(64);
    for byte in digest {
        out.push(HEX[usize::from(byte >> 4)] as char);
        out.push(HEX[usize::from(byte & 0x0F)] as char);
    }
    out
}

fn inspect_photo(path: &Path) -> PhotoProbe {
    let meta = match std::fs::metadata(path) {
        Ok(meta) => meta,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return PhotoProbe::Missing,
        Err(_) => return PhotoProbe::Unsupported("read_error"),
    };
    if !meta.is_file() {
        return PhotoProbe::Unsupported("read_error");
    }
    if meta.len() > MAX_PHOTO_BYTES {
        return PhotoProbe::Unsupported("photo_too_large");
    }
    let mut file = match File::open(path) {
        Ok(file) => file,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return PhotoProbe::Missing,
        Err(_) => return PhotoProbe::Unsupported("read_error"),
    };
    let initial = usize::try_from(meta.len()).unwrap_or(0).min(64 * 1024);
    let mut data = Vec::with_capacity(initial);
    if let Err(error) = (&mut file)
        .take(MAX_PHOTO_BYTES.saturating_add(1))
        .read_to_end(&mut data)
    {
        if error.kind() == io::ErrorKind::NotFound {
            return PhotoProbe::Missing;
        }
        return PhotoProbe::Unsupported("read_error");
    }
    if data.len() as u64 > MAX_PHOTO_BYTES {
        return PhotoProbe::Unsupported("photo_too_large");
    }
    let Some(ext) = detect_magic(&data) else {
        return PhotoProbe::Unsupported("unsupported_format");
    };
    let sha256 = sha256_hex(&data);
    PhotoProbe::Included {
        ext,
        size: data.len() as u64,
        sha256,
    }
}

fn skip_item(
    row: &PhotoExportRow,
    source_order: Option<i64>,
    source_index: Option<i64>,
    key: &str,
    reason: &str,
) -> PhotoExportSkipItem {
    PhotoExportSkipItem {
        data_row: row.data_row,
        source_order,
        source_index,
        detail_id: row.detail_id,
        source_batch_id: row.source_batch_id,
        key: key.to_string(),
        reason: reason.to_string(),
    }
}

fn plan_skip_total(plan: &ExportPlan) -> usize {
    plan.missing
        .len()
        .saturating_add(plan.unsupported.len())
        .saturating_add(plan.invalid.len())
}

fn ensure_skip_room(plan: &ExportPlan) -> Result<(), StorageError> {
    if plan_skip_total(plan) >= MAX_SKIP_ITEMS {
        return Err(export_err(
            "export_limit_exceeded",
            "跳过清单合计超过 5,000 条",
        ));
    }
    Ok(())
}

fn export_row_allows_photos(snapshot: &PhotoExportSnapshot, row: &PhotoExportRow) -> bool {
    if snapshot.format_version == "v2" {
        row.cells.get(18).map(|c| c.trim()) == Some("普通")
    } else {
        true
    }
}

fn scan_plan(
    snapshot: &PhotoExportSnapshot,
    hooks: &PhotoExportHooks<'_>,
) -> Result<ExportPlan, StorageError> {
    let total_rows = i64::try_from(snapshot.rows.len()).unwrap_or(i64::MAX);
    let photos_dir: Option<&Path> = match &snapshot.generation {
        PhotoExportGeneration::Valid(dir) => Some(dir.as_path()),
        PhotoExportGeneration::MissingOrInvalid => None,
    };
    let mut plan = ExportPlan::default();
    for (index, row) in snapshot.rows.iter().enumerate() {
        if hooks.canceled() {
            return Err(export_err("canceled", "导出已取消"));
        }
        if export_row_allows_photos(snapshot, row) {
            match parse_row_refs(row.img_json.as_deref()) {
                RowRefs::NoPhotos => {}
                RowRefs::WholeRowInvalid => {
                    ensure_skip_room(&plan)?;
                    plan.invalid
                        .push(skip_item(row, None, None, "", "invalid_img_json"));
                }
                RowRefs::Items(items) => {
                    let mut order = 0i64;
                    for item in items {
                        if hooks.canceled() {
                            return Err(export_err("canceled", "导出已取消"));
                        }
                        match item {
                            ParsedRef::Invalid {
                                source_order,
                                source_index,
                                reason,
                            } => {
                                ensure_skip_room(&plan)?;
                                plan.invalid.push(skip_item(
                                    row,
                                    Some(source_order),
                                    Some(source_index),
                                    "",
                                    reason,
                                ));
                            }
                            ParsedRef::Valid {
                                key, source_order, ..
                            } => {
                                let Some(dir) = photos_dir else {
                                    return Err(export_err(
                                        "invalid_current_generation",
                                        "当前照片代不存在或非法",
                                    ));
                                };
                                plan.referenced_photos = plan.referenced_photos.saturating_add(1);
                                let source_path = dir.join(&key);
                                match inspect_photo(&source_path) {
                                    PhotoProbe::Missing => {
                                        ensure_skip_room(&plan)?;
                                        plan.missing.push(skip_item(
                                            row,
                                            Some(source_order),
                                            None,
                                            &key,
                                            "missing_file",
                                        ));
                                    }
                                    PhotoProbe::Unsupported(reason) => {
                                        ensure_skip_room(&plan)?;
                                        plan.unsupported.push(skip_item(
                                            row,
                                            Some(source_order),
                                            None,
                                            &key,
                                            reason,
                                        ));
                                    }
                                    PhotoProbe::Included { ext, size, sha256 } => {
                                        order = order.checked_add(1).ok_or_else(|| {
                                            export_err("export_limit_exceeded", "随包图片超过上限")
                                        })?;
                                        let rel_path = format!(
                                            "photos/r{}/{}_{}.{}",
                                            row.data_row, order, sha256, ext
                                        );
                                        plan.included.push(IncludedPhoto {
                                            data_row: row.data_row,
                                            order,
                                            rel_path,
                                            sha256,
                                            ext,
                                            size,
                                            source_path,
                                        });
                                        plan.photo_bytes = plan.photo_bytes.saturating_add(size);
                                        if plan.included.len() > MAX_PHOTOS
                                            || plan.photo_bytes > MAX_PHOTOS_TOTAL_BYTES
                                        {
                                            return Err(export_err(
                                                "export_limit_exceeded",
                                                "随包图片数量或字节超过上限",
                                            ));
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        hooks.progress(&PhotoExportProgress {
            processed_photos: 0,
            total_photos: 0,
            processed_rows: i64::try_from(index.saturating_add(1)).unwrap_or(i64::MAX),
            total_rows,
        });
    }
    if plan_skip_total(&plan) > MAX_SKIP_ITEMS {
        return Err(export_err(
            "export_limit_exceeded",
            "跳过清单合计超过 5,000 条",
        ));
    }
    Ok(plan)
}

// ---------------------------------------------------------------------------
// manifest / photos.csv 序列化（最终严格 JSON、与 probe/begin 共用）
// ---------------------------------------------------------------------------

fn push_json_string(out: &mut String, value: &str) {
    out.push('"');
    for ch in value.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\u{08}' => out.push_str("\\b"),
            '\u{0c}' => out.push_str("\\f"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => {
                out.push_str(&format!("\\u{:04x}", c as u32));
            }
            c => out.push(c),
        }
    }
    out.push('"');
}

fn push_option_i64(out: &mut String, value: Option<i64>) {
    match value {
        Some(number) => out.push_str(&number.to_string()),
        None => out.push_str("null"),
    }
}

fn push_skip_array(out: &mut String, items: &[PhotoExportSkipItem]) {
    out.push('[');
    for (index, item) in items.iter().enumerate() {
        if index > 0 {
            out.push(',');
        }
        out.push_str("{\"data_row\":");
        out.push_str(&item.data_row.to_string());
        out.push_str(",\"source_order\":");
        push_option_i64(out, item.source_order);
        out.push_str(",\"source_index\":");
        push_option_i64(out, item.source_index);
        out.push_str(",\"detail_id\":");
        out.push_str(&item.detail_id.to_string());
        out.push_str(",\"source_batch_id\":");
        out.push_str(&item.source_batch_id.to_string());
        out.push_str(",\"key\":");
        push_json_string(out, &item.key);
        out.push_str(",\"reason\":");
        push_json_string(out, &item.reason);
        out.push('}');
    }
    out.push(']');
}

fn serialize_manifest(snapshot: &PhotoExportSnapshot, plan: &ExportPlan) -> String {
    let manifest_format = if snapshot.format_version == "v2" {
        "photo-package-v2"
    } else {
        "photo-package-v1"
    };
    let mut out = String::new();
    out.push_str("{\"format\":\"");
    out.push_str(manifest_format);
    out.push_str("\",\"kind\":\"export\",\"exported_at_ms\":");
    out.push_str(&snapshot.opts.exported_at_ms.to_string());
    out.push_str(",\"ledger_file\":\"ledger.csv\",\"ledger_rows\":");
    out.push_str(&snapshot.rows.len().to_string());
    out.push_str(",\"photos_included\":");
    out.push_str(&plan.included.len().to_string());
    out.push_str(",\"photo_bytes\":");
    out.push_str(&plan.photo_bytes.to_string());
    out.push_str(",\"missing_count\":");
    out.push_str(&plan.missing.len().to_string());
    out.push_str(",\"unsupported_count\":");
    out.push_str(&plan.unsupported.len().to_string());
    out.push_str(",\"missing_photos\":");
    push_skip_array(&mut out, &plan.missing);
    out.push_str(",\"unsupported_photos\":");
    push_skip_array(&mut out, &plan.unsupported);
    out.push_str(",\"invalid_refs\":");
    push_skip_array(&mut out, &plan.invalid);
    out.push('}');
    out
}

fn serialize_photos_csv(included: &[IncludedPhoto]) -> String {
    let mut out = String::from(PHOTOS_CSV_HEADER);
    for photo in included {
        out.push_str(&format!(
            "{},{},{},{}\n",
            photo.data_row, photo.order, photo.rel_path, photo.sha256
        ));
    }
    out
}

fn ledger_csv_prefix(snapshot: &PhotoExportSnapshot) -> String {
    if snapshot.format_version == "v2" {
        standard_v2_csv_prefix()
    } else {
        standard_csv_prefix()
    }
}

fn ledger_csv_size(snapshot: &PhotoExportSnapshot) -> u64 {
    let mut total = ledger_csv_prefix(snapshot).len() as u64;
    for row in &snapshot.rows {
        total = total.saturating_add(standard_csv_row(&row.cells).len() as u64);
    }
    total
}

fn finalize_scan(
    snapshot: &PhotoExportSnapshot,
    plan: ExportPlan,
) -> Result<PhotoExportScan, StorageError> {
    if plan_skip_total(&plan) > MAX_SKIP_ITEMS {
        return Err(export_err(
            "export_limit_exceeded",
            "跳过清单合计超过 5,000 条",
        ));
    }
    let manifest_text = serialize_manifest(snapshot, &plan);
    if manifest_text.len() as u64 > MAX_MANIFEST_BYTES {
        return Err(export_err(
            "export_limit_exceeded",
            "export-manifest.json 超过 1 MiB",
        ));
    }
    let entries = 3usize.saturating_add(plan.included.len());
    if entries > MAX_ZIP_ENTRIES {
        return Err(export_err("export_limit_exceeded", "ZIP 条目数超过上限"));
    }
    let photos_csv = serialize_photos_csv(&plan.included);
    let ledger_csv_bytes = ledger_csv_size(snapshot);
    let zip_bytes = measure_zip_size(snapshot, &plan, &manifest_text, &photos_csv)?;
    if zip_bytes > MAX_ZIP_BYTES {
        return Err(export_err("export_limit_exceeded", "ZIP 文件超过 64 MiB"));
    }
    let included_photo_bytes = i64::try_from(plan.photo_bytes)
        .map_err(|_| export_err("export_limit_exceeded", "随包图片字节超过上限"))?;
    let ledger_csv_bytes_i64 = i64::try_from(ledger_csv_bytes)
        .map_err(|_| export_err("export_limit_exceeded", "账单字节超过上限"))?;
    let required_export_bytes = ledger_csv_bytes_i64
        .saturating_add(included_photo_bytes)
        .saturating_add(EXPORT_SPACE_RESERVE_BYTES);
    Ok(PhotoExportScan {
        ledger_rows: i64::try_from(snapshot.rows.len()).unwrap_or(i64::MAX),
        referenced_photos: plan.referenced_photos,
        included_photos: plan.included.len(),
        missing_photos: plan.missing.len(),
        unsupported_photos: plan.unsupported.len(),
        invalid_refs: plan.invalid.len(),
        included_photo_bytes: plan.photo_bytes,
        ledger_csv_bytes,
        manifest_bytes: manifest_text.len() as u64,
        zip_bytes,
        required_export_bytes,
        manifest_text,
        photos_csv,
        plan,
    })
}

// ---------------------------------------------------------------------------
// 流式 ZIP 写入与原子落位
// ---------------------------------------------------------------------------

fn text_options() -> SimpleFileOptions {
    SimpleFileOptions::default()
        .compression_method(CompressionMethod::Deflated)
        .last_modified_time(zip::DateTime::default())
        .unix_permissions(0o644)
}

fn photo_options() -> SimpleFileOptions {
    SimpleFileOptions::default()
        .compression_method(CompressionMethod::Stored)
        .last_modified_time(zip::DateTime::default())
        .unix_permissions(0o644)
}

#[derive(Default)]
struct CountingSink {
    pos: u64,
    len: u64,
}

impl Write for CountingSink {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        self.pos = self.pos.saturating_add(buf.len() as u64);
        self.len = self.len.max(self.pos);
        Ok(buf.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

impl Seek for CountingSink {
    fn seek(&mut self, style: SeekFrom) -> io::Result<u64> {
        let next: i128 = match style {
            SeekFrom::Start(offset) => i128::from(offset),
            SeekFrom::End(delta) => i128::from(self.len) + i128::from(delta),
            SeekFrom::Current(delta) => i128::from(self.pos) + i128::from(delta),
        };
        if next < 0 || next > i128::from(u64::MAX) {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "invalid seek position",
            ));
        }
        self.pos = next as u64;
        self.len = self.len.max(self.pos);
        Ok(self.pos)
    }
}

enum WriteMode<'a> {
    Measure,
    Real(&'a PhotoExportHooks<'a>),
}

enum WriteStop {
    Canceled,
    PhotoRace,
    Storage(StorageError),
}

impl From<StorageError> for WriteStop {
    fn from(error: StorageError) -> Self {
        WriteStop::Storage(error)
    }
}

fn zip_write_err(error: impl std::fmt::Display) -> WriteStop {
    WriteStop::Storage(write_err("写入 ZIP 失败", error))
}

fn check_cancel(mode: &WriteMode<'_>) -> Result<(), WriteStop> {
    if let WriteMode::Real(hooks) = mode {
        if hooks.canceled() {
            return Err(WriteStop::Canceled);
        }
    }
    Ok(())
}

fn read_photo_verified(photo: &IncludedPhoto) -> Result<Vec<u8>, ()> {
    let meta = std::fs::metadata(&photo.source_path).map_err(|_| ())?;
    if !meta.is_file() || meta.len() != photo.size || photo.size > MAX_PHOTO_BYTES {
        return Err(());
    }
    let capacity = usize::try_from(photo.size).map_err(|_| ())?;
    let mut data = Vec::with_capacity(capacity);
    File::open(&photo.source_path)
        .and_then(|mut file| file.read_to_end(&mut data))
        .map_err(|_| ())?;
    if data.len() as u64 != photo.size {
        return Err(());
    }
    if detect_magic(&data) != Some(photo.ext) {
        return Err(());
    }
    if sha256_hex(&data) != photo.sha256 {
        return Err(());
    }
    Ok(data)
}

fn write_zip_entries<W: Write + Seek>(
    zip: &mut ZipWriter<W>,
    snapshot: &PhotoExportSnapshot,
    scan: &PhotoExportScan,
    mode: WriteMode<'_>,
) -> Result<(), WriteStop> {
    let total_rows = i64::try_from(snapshot.rows.len()).unwrap_or(i64::MAX);
    let total_photos = i64::try_from(scan.plan.included.len()).unwrap_or(i64::MAX);
    let text_opts = text_options();
    let photo_opts = photo_options();

    check_cancel(&mode)?;
    zip.start_file("ledger.csv", text_opts)
        .map_err(zip_write_err)?;
    let prefix = ledger_csv_prefix(snapshot);
    zip.write_all(prefix.as_bytes()).map_err(zip_write_err)?;
    for (index, row) in snapshot.rows.iter().enumerate() {
        check_cancel(&mode)?;
        zip.write_all(standard_csv_row(&row.cells).as_bytes())
            .map_err(zip_write_err)?;
        if let WriteMode::Real(hooks) = &mode {
            hooks.progress(&PhotoExportProgress {
                processed_photos: 0,
                total_photos,
                processed_rows: i64::try_from(index.saturating_add(1)).unwrap_or(i64::MAX),
                total_rows,
            });
        }
    }

    check_cancel(&mode)?;
    zip.start_file("photos.csv", text_opts)
        .map_err(zip_write_err)?;
    zip.write_all(scan.photos_csv.as_bytes())
        .map_err(zip_write_err)?;

    let zeros = [0u8; 64 * 1024];
    for (index, photo) in scan.plan.included.iter().enumerate() {
        check_cancel(&mode)?;
        match &mode {
            WriteMode::Measure => {
                zip.start_file(photo.rel_path.as_str(), photo_opts)
                    .map_err(zip_write_err)?;
                let mut remaining = photo.size;
                while remaining > 0 {
                    let chunk =
                        usize::try_from(remaining.min(zeros.len() as u64)).unwrap_or(zeros.len());
                    zip.write_all(&zeros[..chunk]).map_err(zip_write_err)?;
                    remaining = remaining.saturating_sub(chunk as u64);
                }
            }
            WriteMode::Real(hooks) => {
                let Ok(bytes) = read_photo_verified(photo) else {
                    return Err(WriteStop::PhotoRace);
                };
                zip.start_file(photo.rel_path.as_str(), photo_opts)
                    .map_err(zip_write_err)?;
                zip.write_all(&bytes).map_err(zip_write_err)?;
                hooks.progress(&PhotoExportProgress {
                    processed_photos: i64::try_from(index.saturating_add(1)).unwrap_or(i64::MAX),
                    total_photos,
                    processed_rows: total_rows,
                    total_rows,
                });
            }
        }
    }

    check_cancel(&mode)?;
    zip.start_file("export-manifest.json", text_opts)
        .map_err(zip_write_err)?;
    zip.write_all(scan.manifest_text.as_bytes())
        .map_err(zip_write_err)?;
    Ok(())
}

fn measure_zip_size(
    snapshot: &PhotoExportSnapshot,
    plan: &ExportPlan,
    manifest_text: &str,
    photos_csv: &str,
) -> Result<u64, StorageError> {
    let scan = PhotoExportScan {
        ledger_rows: i64::try_from(snapshot.rows.len()).unwrap_or(i64::MAX),
        referenced_photos: plan.referenced_photos,
        included_photos: plan.included.len(),
        missing_photos: plan.missing.len(),
        unsupported_photos: plan.unsupported.len(),
        invalid_refs: plan.invalid.len(),
        included_photo_bytes: plan.photo_bytes,
        ledger_csv_bytes: 0,
        manifest_bytes: manifest_text.len() as u64,
        zip_bytes: 0,
        required_export_bytes: 0,
        manifest_text: manifest_text.to_string(),
        photos_csv: photos_csv.to_string(),
        plan: plan.clone(),
    };
    let mut sink = CountingSink::default();
    {
        let mut zip = ZipWriter::new(&mut sink);
        write_zip_entries(&mut zip, snapshot, &scan, WriteMode::Measure).map_err(
            |stop| match stop {
                WriteStop::Storage(error) => error,
                WriteStop::Canceled | WriteStop::PhotoRace => {
                    export_err("export_write_error", "ZIP 尺寸预检失败")
                }
            },
        )?;
        zip.finish()
            .map_err(|error| write_err("完成 ZIP 失败", error))?;
    }
    Ok(sink.len)
}

struct PartFileGuard {
    part_path: PathBuf,
    armed: bool,
}

impl PartFileGuard {
    fn arm(part_path: PathBuf) -> Self {
        Self {
            part_path,
            armed: true,
        }
    }

    fn disarm(&mut self) {
        self.armed = false;
    }
}

impl Drop for PartFileGuard {
    fn drop(&mut self) {
        if self.armed {
            let _ = std::fs::remove_file(&self.part_path);
        }
    }
}

fn part_path_for(out_path: &Path) -> PathBuf {
    let mut os = out_path.as_os_str().to_os_string();
    os.push(".part");
    PathBuf::from(os)
}

fn write_real_package(
    part_path: &Path,
    snapshot: &PhotoExportSnapshot,
    scan: &PhotoExportScan,
    hooks: &PhotoExportHooks<'_>,
) -> Result<File, WriteStop> {
    let file = File::create(part_path)
        .map_err(|error| WriteStop::Storage(write_err("创建导出临时文件失败", error)))?;
    let mut buffered = BufWriter::new(file);
    {
        let mut zip = ZipWriter::new(&mut buffered);
        write_zip_entries(&mut zip, snapshot, scan, WriteMode::Real(hooks))?;
        zip.finish().map_err(zip_write_err)?;
    }
    buffered
        .into_inner()
        .map_err(|error| WriteStop::Storage(write_err("刷新导出临时文件失败", error.into_error())))
}

fn build_report(snapshot: &PhotoExportSnapshot, scan: &PhotoExportScan) -> PhotoExportReport {
    PhotoExportReport {
        path: snapshot.opts.out_path.to_string_lossy().into_owned(),
        ledger_rows: scan.ledger_rows,
        photos_included: i64::try_from(scan.included_photos).unwrap_or(i64::MAX),
        photos_skipped_missing: i64::try_from(scan.missing_photos).unwrap_or(i64::MAX),
        photos_skipped_unsupported: i64::try_from(scan.unsupported_photos).unwrap_or(i64::MAX),
        photos_skipped_invalid: i64::try_from(scan.invalid_refs).unwrap_or(i64::MAX),
        photo_bytes: i64::try_from(scan.included_photo_bytes).unwrap_or(i64::MAX),
        missing_photos: scan.plan.missing.clone(),
        unsupported_photos: scan.plan.unsupported.clone(),
        invalid_refs: scan.plan.invalid.clone(),
    }
}

/// 无锁 worker 入口：流式写 `out_path.part`，进入 `Finalizing` 前可取消，随后
/// flush/sync 并原子 `rename` 为 `out_path`。
///
/// 快照后照片被清理/改写时按最新文件状态重扫（缺图/`read_error` 列入清单）；
/// 任何失败/取消/ panic 都通过 RAII 清理 `.part`，不改既有照片或数据库。
pub fn run_photo_export(
    snapshot: &PhotoExportSnapshot,
    hooks: &PhotoExportHooks<'_>,
) -> Result<PhotoExportReport, StorageError> {
    if snapshot.rows.is_empty() {
        return Err(export_err("no_ledger_rows", "无业务流水可导出"));
    }
    let out_path = snapshot.opts.out_path.clone();
    let part_path = part_path_for(&out_path);
    let mut attempts: u32 = 0;
    loop {
        if hooks.canceled() {
            return Err(export_err("canceled", "导出已取消"));
        }
        let plan = scan_plan(snapshot, hooks)?;
        let scan = finalize_scan(snapshot, plan)?;
        let mut guard = PartFileGuard::arm(part_path.clone());
        let file = match write_real_package(&part_path, snapshot, &scan, hooks) {
            Ok(file) => file,
            Err(WriteStop::PhotoRace) => {
                attempts = attempts.saturating_add(1);
                if attempts >= MAX_WRITE_RETRIES {
                    return Err(export_err("export_write_error", "照片在导出期间持续变化"));
                }
                continue;
            }
            Err(WriteStop::Canceled) => return Err(export_err("canceled", "导出已取消")),
            Err(WriteStop::Storage(error)) => return Err(error),
        };
        if !hooks.enter_finalizing() {
            return Err(export_err("canceled", "导出已取消"));
        }
        file.sync_all()
            .map_err(|error| write_err("同步导出文件失败", error))?;
        let written = file
            .metadata()
            .map_err(|error| write_err("读取导出文件大小失败", error))?
            .len();
        drop(file);
        if written > MAX_ZIP_BYTES {
            return Err(export_err("export_limit_exceeded", "ZIP 文件超过 64 MiB"));
        }
        std::fs::rename(&part_path, &out_path)
            .map_err(|error| write_err("原子落位导出文件失败", error))?;
        guard.disarm();
        return Ok(build_report(snapshot, &scan));
    }
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used, clippy::expect_used)]

    use super::*;
    use crate::csvio::export_book_to_string;
    use crate::photo_package::{
        apply_staged_photo_package, inspect_photo_package, probe_photo_package,
        stage_photo_package, PhotoImportHooks, PhotoImportMode, PhotoImportOptions,
    };
    use crate::repo::{Detail, DetailRepo};
    use crate::testutil::seeded_conn;
    use rusqlite::Connection;
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
    use zip::ZipArchive;

    const BOOK_ID: i64 = 1;
    const TZ_CN: i64 = 8 * 3_600_000;
    const EXPORTED_AT: i64 = 1_766_300_000_000;

    static SEQ: AtomicUsize = AtomicUsize::new(0);

    struct TestEnv {
        base: PathBuf,
        photo_root: PathBuf,
    }

    impl TestEnv {
        fn new(tag: &str) -> Self {
            let base = std::env::temp_dir().join(format!(
                "rstar-photo-export-{tag}-{}-{}",
                std::process::id(),
                SEQ.fetch_add(1, Ordering::Relaxed)
            ));
            let _ = std::fs::remove_dir_all(&base);
            let photo_root = base.join("rstar-photos");
            std::fs::create_dir_all(photo_root.join("gen-test").join("photos")).unwrap();
            std::fs::write(photo_root.join("CURRENT"), "gen-test").unwrap();
            Self { base, photo_root }
        }

        fn photos_dir(&self) -> PathBuf {
            self.photo_root.join("gen-test").join("photos")
        }

        fn write_photo(&self, key: &str, bytes: &[u8]) -> PathBuf {
            let path = self.photos_dir().join(key);
            if let Some(parent) = path.parent() {
                std::fs::create_dir_all(parent).unwrap();
            }
            std::fs::write(&path, bytes).unwrap();
            path
        }

        fn out(&self, name: &str) -> PathBuf {
            self.base.join(name)
        }
    }

    impl Drop for TestEnv {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.base);
        }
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

    fn sha256_hex_of(bytes: &[u8]) -> String {
        sha256_hex(bytes)
    }

    fn insert_detail(conn: &Connection, detail: Detail) -> i64 {
        DetailRepo::new(conn).insert(&detail).unwrap()
    }

    fn export_detail(time_ms: i64, img_json: Option<&str>) -> Detail {
        Detail {
            book_id: BOOK_ID,
            detail_type: 0,
            time_ms,
            amount_cents: 100,
            currency_id: 0,
            currency_rate_x1000: 1000,
            // 默认种子：餐饮/早餐（id=1）与现金账户（id=1），满足导出预检引用。
            group_id: Some(1),
            category_id: Some(1),
            account_id: Some(1),
            img_json: img_json.map(str::to_string),
            last_update_ms: time_ms,
            ..Default::default()
        }
    }

    fn options(
        env: &TestEnv,
        out_name: &str,
        exported_at_ms: i64,
        available: i64,
    ) -> PhotoExportOptions {
        PhotoExportOptions {
            book_id: BOOK_ID,
            utc_offset_ms: TZ_CN,
            exported_at_ms,
            photo_root: env.photo_root.clone(),
            out_path: env.out(out_name),
            available_bytes: available,
        }
    }

    fn snapshot_for(
        conn: &Connection,
        env: &TestEnv,
        out_name: &str,
        exported_at_ms: i64,
    ) -> PhotoExportSnapshot {
        build_photo_export_snapshot(conn, options(env, out_name, exported_at_ms, i64::MAX)).unwrap()
    }

    fn export_to(
        conn: &Connection,
        env: &TestEnv,
        out_name: &str,
        exported_at_ms: i64,
    ) -> PhotoExportReport {
        let snapshot = snapshot_for(conn, env, out_name, exported_at_ms);
        run_photo_export(&snapshot, &PhotoExportHooks::default()).unwrap()
    }

    fn zip_entries(path: &Path) -> Vec<(String, Vec<u8>)> {
        let mut archive = ZipArchive::new(File::open(path).unwrap()).unwrap();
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

    fn assert_code(result: Result<impl std::fmt::Debug, StorageError>, code: &str) {
        let error = result.expect_err("expected export error");
        let message = error.to_string();
        assert!(
            message.contains(&format!("{PHOTO_EXPORT_ERR_PREFIX}{code}")),
            "expected {code}, got {message}"
        );
    }

    #[test]
    fn exports_rows_photos_skips_manifest_and_is_deterministic() {
        let env = TestEnv::new("multi");
        let conn = seeded_conn();
        let a = jpeg(b"photo-a");
        let b = png(b"photo-b");
        let w = webp(b"photo-w");
        let sha_a = sha256_hex_of(&a);
        let sha_w = sha256_hex_of(&w);
        env.write_photo("book_1/a.jpg", &a);
        env.write_photo("book_1/b.png", &b);
        env.write_photo("book_1/c.webp", &w);
        env.write_photo("book_1/anim.gif", b"GIF89a-not-supported");
        let mut huge = jpeg(b"huge-photo");
        huge.resize(usize::try_from(MAX_PHOTO_BYTES).unwrap() + 1, 0);
        env.write_photo("book_1/huge.jpg", &huge);

        let mut row1 = export_detail(
            100,
            Some(r#"{"s":["book_1/missing.jpg","book_1/a.jpg","book_1/c.webp"]}"#),
        );
        row1.import_batch_id = Some(9);
        let id1 = insert_detail(&conn, row1);
        let _id2 = insert_detail(
            &conn,
            export_detail(
                200,
                Some(r#"{"s":["book_1/a.jpg","book_1/huge.jpg","book_1/anim.gif"]}"#),
            ),
        );
        let _id3 = insert_detail(
            &conn,
            Detail {
                book_id: BOOK_ID,
                detail_type: 2,
                time_ms: 300,
                amount_cents: 500,
                account_id: Some(1),
                target_account_id: Some(1),
                not_include: true,
                last_update_ms: 300,
                ..Default::default()
            },
        );
        let _id4 = insert_detail(&conn, {
            let (borrow_group_id, borrow_category_id): (i64, i64) = conn
                .query_row(
                    "SELECT g.id, c.id FROM type_groups g
                         JOIN categories c ON c.group_id = g.id
                         WHERE g.book_id = ?1 AND g.detail_type = 3
                         ORDER BY c.id LIMIT 1",
                    [BOOK_ID],
                    |row| Ok((row.get(0)?, row.get(1)?)),
                )
                .unwrap();
            Detail {
                book_id: BOOK_ID,
                detail_type: 3,
                time_ms: 400,
                amount_cents: 800,
                account_id: Some(1),
                group_id: Some(borrow_group_id),
                category_id: Some(borrow_category_id),
                last_update_ms: 400,
                ..Default::default()
            }
        });
        let _id5 = insert_detail(
            &conn,
            export_detail(500, Some(r#"{"s":["/sensitive/abs.jpg"]}"#)),
        );
        let _id6 = insert_detail(&conn, export_detail(600, Some(r#"{"s":["book_1/a.jpg""#)));
        let _id7 = insert_detail(&conn, export_detail(700, Some(r#"{"s":[]}"#)));
        // 系统/退款/软删行不在导出范围，也不判断缺图。
        let _sys = insert_detail(
            &conn,
            Detail {
                book_id: BOOK_ID,
                detail_type: 4,
                time_ms: 800,
                amount_cents: 0,
                img_json: Some(r#"{"s":["book_1/only-system.jpg"]}"#.to_string()),
                last_update_ms: 800,
                ..Default::default()
            },
        );
        let _refund = insert_detail(
            &conn,
            Detail {
                book_id: BOOK_ID,
                detail_type: 0,
                from_src: 5,
                time_ms: 900,
                amount_cents: 100,
                img_json: Some(r#"{"s":["book_1/only-refund.jpg"]}"#.to_string()),
                last_update_ms: 900,
                deleted: true,
                ..Default::default()
            },
        );
        let _deleted = insert_detail(
            &conn,
            Detail {
                book_id: BOOK_ID,
                detail_type: 0,
                time_ms: 1000,
                amount_cents: 100,
                deleted: true,
                img_json: Some(r#"{"s":["book_1/only-deleted.jpg"]}"#.to_string()),
                last_update_ms: 1000,
                ..Default::default()
            },
        );

        let probe =
            photo_export_probe(&conn, &env.photo_root, BOOK_ID, TZ_CN, EXPORTED_AT).unwrap();
        assert_eq!(probe.exported_at_ms, EXPORTED_AT);
        assert_eq!(probe.ledger_rows, 7);
        assert_eq!(probe.referenced_photos, 6);
        assert_eq!(probe.included_photos, 3);
        assert_eq!(probe.missing_photos, 1);
        assert_eq!(probe.unsupported_photos, 2);
        assert_eq!(probe.invalid_refs, 2);
        assert_eq!(
            probe.included_photo_bytes,
            i64::try_from(a.len() * 2 + w.len()).unwrap()
        );
        let (ledger_text, ledger_rows) = export_book_to_string(&conn, BOOK_ID, TZ_CN).unwrap();
        assert_eq!(ledger_rows, 7);
        assert_eq!(
            probe.ledger_csv_bytes,
            i64::try_from(ledger_text.len()).unwrap()
        );
        assert_eq!(
            probe.required_export_bytes,
            probe.ledger_csv_bytes + probe.included_photo_bytes + 8 * 1024 * 1024
        );
        assert!(probe.manifest_bytes > 0);

        let report = export_to(&conn, &env, "multi.zip", EXPORTED_AT);
        let out_path = env.out("multi.zip");
        assert_eq!(report.path, out_path.to_string_lossy());
        assert_eq!(report.ledger_rows, 7);
        assert_eq!(report.photos_included, 3);
        assert_eq!(report.photos_skipped_missing, 1);
        assert_eq!(report.photos_skipped_unsupported, 2);
        assert_eq!(report.photos_skipped_invalid, 2);
        assert_eq!(
            report.photo_bytes,
            i64::try_from(a.len() * 2 + w.len()).unwrap()
        );

        let entries = zip_entries(&out_path);
        let names: Vec<String> = entries.iter().map(|(name, _)| name.clone()).collect();
        assert_eq!(
            names,
            vec![
                "ledger.csv".to_string(),
                "photos.csv".to_string(),
                format!("photos/r1/1_{sha_a}.jpg"),
                format!("photos/r1/2_{sha_w}.webp"),
                format!("photos/r2/1_{sha_a}.jpg"),
                "export-manifest.json".to_string(),
            ]
        );
        assert_eq!(entries[0].1, ledger_text.as_bytes());
        let photos_csv = String::from_utf8(entries[1].1.clone()).unwrap();
        let expected_csv = format!(
            "数据行号,图片顺序,图片路径,SHA256\n1,1,photos/r1/1_{sha_a}.jpg,{sha_a}\n1,2,photos/r1/2_{sha_w}.webp,{sha_w}\n2,1,photos/r2/1_{sha_a}.jpg,{sha_a}\n"
        );
        assert_eq!(photos_csv, expected_csv);
        assert_eq!(entries[2].1, a);
        assert_eq!(entries[3].1, w);
        assert_eq!(entries[4].1, a);
        let manifest = String::from_utf8(entries[5].1.clone()).unwrap();
        assert_eq!(i64::try_from(manifest.len()).unwrap(), probe.manifest_bytes);
        assert!(manifest.contains("\"format\":\"photo-package-v1\""));
        assert!(manifest.contains("\"kind\":\"export\""));
        assert!(manifest.contains(&format!("\"exported_at_ms\":{EXPORTED_AT}")));
        assert!(manifest.contains("\"ledger_file\":\"ledger.csv\""));
        assert!(manifest.contains("\"ledger_rows\":7"));
        assert!(manifest.contains("\"photos_included\":3"));
        assert!(manifest.contains(&format!("\"photo_bytes\":{}", a.len() * 2 + w.len())));
        assert!(manifest.contains("\"missing_count\":1"));
        assert!(manifest.contains("\"unsupported_count\":2"));
        // 缺图项保留原顺序与合法相对键。
        assert!(
            manifest.contains(r#"{"data_row":1,"source_order":1,"source_index":null,"detail_id":"#)
        );
        assert!(manifest.contains(&format!(
            r#""detail_id":{id1},"source_batch_id":9,"key":"book_1/missing.jpg","reason":"missing_file""#
        )));
        assert!(manifest.contains(r#""key":"book_1/missing.jpg","reason":"missing_file"}"#));
        // 8 MiB 单张只跳过，不触发整包超限。
        assert!(manifest.contains(r#""key":"book_1/huge.jpg","reason":"photo_too_large"}"#));
        assert!(manifest.contains(r#""key":"book_1/anim.gif","reason":"unsupported_format"}"#));
        // 非法元素保留可确定的位置但脱敏 key；整行损坏固定 null/null/""/invalid_img_json。
        assert!(manifest.contains(r#""source_order":1,"source_index":0"#));
        assert!(manifest.contains(r#""reason":"invalid_img_json""#));
        assert!(manifest.contains(r#""source_order":null,"source_index":null"#));
        // 不回显原值/绝对路径/排除行图片。
        assert!(!manifest.contains("/sensitive/abs.jpg"));
        assert!(!manifest.contains("book_1/a.jpg\""));
        assert!(!manifest.contains("only-system"));
        assert!(!manifest.contains("only-refund"));
        assert!(!manifest.contains("only-deleted"));

        // 既有导入校验/预检路径可读（App 侧往返基础）。
        let inspection = inspect_photo_package(&out_path).unwrap();
        assert_eq!(inspection.ledger_rows, 7);
        assert_eq!(inspection.total_photos, 3);
        let probe_import = probe_photo_package(&conn, BOOK_ID, &out_path).unwrap();
        assert_eq!(probe_import.total_photos, 3);

        // 确定性：同一快照 + 同一 exported_at_ms 两次导出字节一致。
        let snapshot = snapshot_for(&conn, &env, "multi-2.zip", EXPORTED_AT);
        let _ = run_photo_export(&snapshot, &PhotoExportHooks::default()).unwrap();
        let first = std::fs::read(env.out("multi.zip")).unwrap();
        let second = std::fs::read(env.out("multi-2.zip")).unwrap();
        assert_eq!(first, second);

        // 不同 exported_at_ms 改变 manifest 字节数（位数不同）。
        let short = photo_export_probe(&conn, &env.photo_root, BOOK_ID, TZ_CN, 7).unwrap();
        let long =
            photo_export_probe(&conn, &env.photo_root, BOOK_ID, TZ_CN, 1_700_000_000_000).unwrap();
        assert_ne!(short.manifest_bytes, long.manifest_bytes);
        assert_eq!(short.exported_at_ms, 7);
    }

    #[test]
    fn zero_photo_and_all_skipped_packages_are_valid() {
        let env = TestEnv::new("zero");
        let conn = seeded_conn();
        let _id = insert_detail(&conn, export_detail(100, None));

        let probe =
            photo_export_probe(&conn, &env.photo_root, BOOK_ID, TZ_CN, EXPORTED_AT).unwrap();
        assert_eq!(probe.ledger_rows, 1);
        assert_eq!(probe.referenced_photos, 0);
        assert_eq!(probe.included_photos, 0);
        assert_eq!(probe.included_photo_bytes, 0);
        assert!(probe.ledger_csv_bytes > 0);
        assert!(probe.manifest_bytes > 0);
        assert_eq!(
            probe.required_export_bytes,
            probe.ledger_csv_bytes + 8 * 1024 * 1024
        );

        let report = export_to(&conn, &env, "zero.zip", EXPORTED_AT);
        assert_eq!(report.photos_included, 0);
        let out = env.out("zero.zip");
        let entries = zip_entries(&out);
        let names: Vec<&str> = entries.iter().map(|(name, _)| name.as_str()).collect();
        assert_eq!(
            names,
            vec!["ledger.csv", "photos.csv", "export-manifest.json"]
        );
        assert_eq!(
            entries[1].1,
            crate::photo_export_package::PHOTOS_CSV_HEADER.as_bytes()
        );
        let manifest = String::from_utf8(entries[2].1.clone()).unwrap();
        assert_eq!(i64::try_from(manifest.len()).unwrap(), probe.manifest_bytes);
        let inspection = inspect_photo_package(&out).unwrap();
        assert_eq!(inspection.total_photos, 0);
        assert_eq!(inspection.ledger_rows, 1);

        // 全部引用都被跳过时仍产出合法零图包，并列出缺图。
        conn.execute(
            "UPDATE details SET img_json = ?1 WHERE book_id = ?2",
            rusqlite::params![r#"{"s":["book_1/gone.jpg"]}"#, BOOK_ID],
        )
        .unwrap();
        let probe2 =
            photo_export_probe(&conn, &env.photo_root, BOOK_ID, TZ_CN, EXPORTED_AT).unwrap();
        assert_eq!(probe2.referenced_photos, 1);
        assert_eq!(probe2.included_photos, 0);
        assert_eq!(probe2.missing_photos, 1);
        let report2 = export_to(&conn, &env, "all-skipped.zip", EXPORTED_AT);
        assert_eq!(report2.photos_included, 0);
        assert_eq!(report2.photos_skipped_missing, 1);
        assert_eq!(report2.missing_photos.len(), 1);
        assert_eq!(report2.missing_photos[0].key, "book_1/gone.jpg");
        assert_eq!(report2.missing_photos[0].reason, "missing_file");
        assert_eq!(report2.missing_photos[0].source_order, Some(1));
        let out2 = env.out("all-skipped.zip");
        let inspection2 = inspect_photo_package(&out2).unwrap();
        assert_eq!(inspection2.total_photos, 0);
        assert_eq!(
            zip_entries(&out2).len(),
            3,
            "零图不写 photos/ 目录条目或图片条目"
        );
        assert!(!env.out("all-skipped.zip.part").exists());
    }

    #[test]
    fn empty_book_probe_is_zero_and_missing_book_or_no_rows_errors() {
        let env = TestEnv::new("empty");
        let conn = seeded_conn();
        let probe =
            photo_export_probe(&conn, &env.photo_root, BOOK_ID, TZ_CN, EXPORTED_AT).unwrap();
        assert_eq!(
            probe,
            PhotoExportProbe {
                exported_at_ms: EXPORTED_AT,
                ..Default::default()
            }
        );
        let snapshot = snapshot_for(&conn, &env, "empty.zip", EXPORTED_AT);
        assert_code(
            run_photo_export(&snapshot, &PhotoExportHooks::default()),
            "no_ledger_rows",
        );
        assert!(!env.out("empty.zip").exists());
        assert!(!env.out("empty.zip.part").exists());

        assert_code(
            photo_export_probe(&conn, &env.photo_root, 999, TZ_CN, EXPORTED_AT),
            "book_not_found",
        );
        conn.execute("UPDATE books SET deleted = 1 WHERE id = ?1", [BOOK_ID])
            .unwrap();
        assert_code(
            photo_export_probe(&conn, &env.photo_root, BOOK_ID, TZ_CN, EXPORTED_AT),
            "book_not_found",
        );
    }

    #[test]
    fn invalid_generation_only_required_when_photos_are_referenced() {
        let env = TestEnv::new("generation");
        let conn = seeded_conn();
        let _id = insert_detail(&conn, export_detail(100, None));
        // 0 引用无需照片代。
        std::fs::remove_file(env.photo_root.join("CURRENT")).unwrap();
        let probe =
            photo_export_probe(&conn, &env.photo_root, BOOK_ID, TZ_CN, EXPORTED_AT).unwrap();
        assert_eq!(probe.included_photos, 0);
        let report = export_to(&conn, &env, "no-gen-zero.zip", EXPORTED_AT);
        assert_eq!(report.photos_included, 0);

        // 有有效引用但 CURRENT 缺失 → invalid_current_generation。
        conn.execute(
            "UPDATE details SET img_json = ?1 WHERE book_id = ?2",
            rusqlite::params![r#"{"s":["book_1/x.jpg"]}"#, BOOK_ID],
        )
        .unwrap();
        assert_code(
            photo_export_probe(&conn, &env.photo_root, BOOK_ID, TZ_CN, EXPORTED_AT),
            "invalid_current_generation",
        );
        // CURRENT 非法名同样拒绝。
        std::fs::write(env.photo_root.join("CURRENT"), "../evil").unwrap();
        assert_code(
            photo_export_probe(&conn, &env.photo_root, BOOK_ID, TZ_CN, EXPORTED_AT),
            "invalid_current_generation",
        );
        // 合法 CURRENT 但当前代 photos/ 目录不存在同样视为非法代。
        std::fs::write(env.photo_root.join("CURRENT"), "gen-test").unwrap();
        std::fs::remove_dir_all(env.photo_root.join("gen-test").join("photos")).unwrap();
        assert_code(
            photo_export_probe(&conn, &env.photo_root, BOOK_ID, TZ_CN, EXPORTED_AT),
            "invalid_current_generation",
        );
    }

    #[test]
    fn img_json_shapes_classify_whole_row_elements_and_no_photos() {
        let env = TestEnv::new("shapes");
        let conn = seeded_conn();
        let a = jpeg(b"shape-photo");
        env.write_photo("book_1/a.jpg", &a);
        let _r1 = insert_detail(
            &conn,
            export_detail(
                100,
                Some(r#"{"s":["", 5, {"x":1}, true, null, "book_1/a.jpg"]}"#),
            ),
        );
        let _r2 = insert_detail(&conn, export_detail(200, Some(r#"{"s":[],"extra":1}"#)));
        let _r3 = insert_detail(&conn, export_detail(300, Some(r#"{"x":[]}"#)));
        let _r4 = insert_detail(
            &conn,
            export_detail(400, Some(r#"{"s":["book_1/a.jpg"]} junk"#)),
        );
        let _r5 = insert_detail(&conn, export_detail(500, Some(r#"{"s":[""]}"#)));
        let _r6 = insert_detail(&conn, export_detail(600, Some("")));

        let report = export_to(&conn, &env, "shapes.zip", EXPORTED_AT);
        assert_eq!(report.ledger_rows, 6);
        assert_eq!(report.photos_included, 1);
        assert_eq!(report.photos_skipped_invalid, 4 + 3);
        let invalid = &report.invalid_refs;
        assert_eq!(invalid.len(), 7);
        // row1: 4 个非字符串元素（下标 1..4）各记一条，位置可确定、key 为空。
        for (offset, index) in [1i64, 2, 3, 4].into_iter().enumerate() {
            assert_eq!(invalid[offset].data_row, 1);
            assert_eq!(invalid[offset].source_index, Some(index));
            assert_eq!(invalid[offset].source_order, Some(index + 1));
            assert_eq!(invalid[offset].key, "");
            assert_eq!(invalid[offset].reason, "read_error");
        }
        // row2/row3/row4: 整行结构/语法损坏固定 1 条。
        for item in &invalid[4..7] {
            assert_eq!(item.source_order, None);
            assert_eq!(item.source_index, None);
            assert_eq!(item.key, "");
            assert_eq!(item.reason, "invalid_img_json");
        }
        assert_eq!(
            invalid[4..7].iter().map(|i| i.data_row).collect::<Vec<_>>(),
            vec![2, 3, 4]
        );
        let out = env.out("shapes.zip");
        inspect_photo_package(&out).unwrap();
        let manifest = String::from_utf8(zip_entry(&out, "export-manifest.json")).unwrap();
        assert!(!manifest.contains("extra"));
        assert!(!manifest.contains("junk"));
    }

    #[test]
    fn skip_limit_5000_passes_and_5001_or_manifest_over_1mib_fails() {
        let env = TestEnv::new("limits-skip");
        let conn = seeded_conn();
        let refs_5000: Vec<String> = (0..5000)
            .map(|index| format!("\"book_1/m{index}.jpg\""))
            .collect();
        let json_5000 = format!("{{\"s\":[{}]}}", refs_5000.join(","));
        let id = insert_detail(&conn, export_detail(100, Some(&json_5000)));
        let probe =
            photo_export_probe(&conn, &env.photo_root, BOOK_ID, TZ_CN, EXPORTED_AT).unwrap();
        assert_eq!(probe.missing_photos, 5000);
        assert_eq!(probe.invalid_refs, 0);
        assert!(probe.manifest_bytes <= 1024 * 1024);
        let report = export_to(&conn, &env, "skip-5000.zip", EXPORTED_AT);
        assert_eq!(report.photos_skipped_missing, 5000);
        inspect_photo_package(&env.out("skip-5000.zip")).unwrap();

        // 5,001 条跳过 → export_limit_exceeded，不产包。
        let mut refs_5001 = refs_5000;
        refs_5001.push("\"book_1/extra.jpg\"".to_string());
        let json_5001 = format!("{{\"s\":[{}]}}", refs_5001.join(","));
        conn.execute(
            "UPDATE details SET img_json = ?1 WHERE id = ?2",
            rusqlite::params![json_5001, id],
        )
        .unwrap();
        assert_code(
            photo_export_probe(&conn, &env.photo_root, BOOK_ID, TZ_CN, EXPORTED_AT),
            "export_limit_exceeded",
        );
        let snapshot = snapshot_for(&conn, &env, "skip-5001.zip", EXPORTED_AT);
        assert_code(
            run_photo_export(&snapshot, &PhotoExportHooks::default()),
            "export_limit_exceeded",
        );
        assert!(!env.out("skip-5001.zip").exists());
        assert!(!env.out("skip-5001.zip.part").exists());

        // 3,600 条长键（<5,000）使最终严格 JSON > 1 MiB。
        let long_refs: Vec<String> = (0..3600)
            .map(|index| format!("\"book_1/{index:0>186}\""))
            .collect();
        let json_long = format!("{{\"s\":[{}]}}", long_refs.join(","));
        conn.execute(
            "UPDATE details SET img_json = ?1 WHERE id = ?2",
            rusqlite::params![json_long, id],
        )
        .unwrap();
        let error = photo_export_probe(&conn, &env.photo_root, BOOK_ID, TZ_CN, EXPORTED_AT)
            .unwrap_err()
            .to_string();
        assert!(
            error.contains("PHOTO_EXPORT_ERR:export_limit_exceeded"),
            "unexpected error: {error}"
        );
        assert!(error.contains("1 MiB"), "unexpected error: {error}");
    }

    #[test]
    fn photo_count_and_row_count_limits_fail() {
        let env = TestEnv::new("limits-count");
        let conn = seeded_conn();
        let a = jpeg(b"cap-photo");
        env.write_photo("book_1/cap.jpg", &a);

        // 2,001 张同内容引用（按条目计数）→ 超随包图片上限。
        let refs_2001: Vec<&str> = vec!["\"book_1/cap.jpg\""; 2001];
        let json_2001 = format!("{{\"s\":[{}]}}", refs_2001.join(","));
        let id = insert_detail(&conn, export_detail(100, Some(&json_2001)));
        assert_code(
            photo_export_probe(&conn, &env.photo_root, BOOK_ID, TZ_CN, EXPORTED_AT),
            "export_limit_exceeded",
        );
        conn.execute("DELETE FROM details WHERE id = ?1", [id])
            .unwrap();

        // 50,001 行业务流水 → 超行数上限。
        let conn2 = seeded_conn();
        conn2.execute_batch("BEGIN").unwrap();
        {
            let mut stmt = conn2
                .prepare(
                    "INSERT INTO details(book_id, detail_type, from_src, time_ms, amount_cents, currency_id, currency_rate_x1000, group_id, category_id, account_id, last_update_ms) VALUES (?1, 0, 0, ?2, 100, 0, 1000, 1, 1, 1, 0)",
                )
                .unwrap();
            for index in 0..50_001i64 {
                stmt.execute(rusqlite::params![BOOK_ID, index]).unwrap();
            }
        }
        conn2.execute_batch("COMMIT").unwrap();
        let error = photo_export_probe(&conn2, &env.photo_root, BOOK_ID, TZ_CN, EXPORTED_AT)
            .unwrap_err()
            .to_string();
        assert!(
            error.contains("PHOTO_EXPORT_ERR:export_limit_exceeded"),
            "unexpected error: {error}"
        );
    }

    #[test]
    fn single_photo_too_large_is_skipped_but_byte_and_zip_budgets_fail() {
        let env = TestEnv::new("limits-bytes");
        let conn = seeded_conn();
        let max = usize::try_from(MAX_PHOTO_BYTES).unwrap();
        let mut exactly_max = vec![0u8; max];
        exactly_max[0..3].copy_from_slice(&[0xFF, 0xD8, 0xFF]);
        env.write_photo("book_1/exact.jpg", &exactly_max);
        let mut over_max = vec![0u8; max + 1];
        over_max[0..3].copy_from_slice(&[0xFF, 0xD8, 0xFF]);
        env.write_photo("book_1/over.jpg", &over_max);

        // 恰好 8 MiB 可入包；>8 MiB 只跳过 photo_too_large。
        let id = insert_detail(
            &conn,
            export_detail(100, Some(r#"{"s":["book_1/exact.jpg","book_1/over.jpg"]}"#)),
        );
        let probe =
            photo_export_probe(&conn, &env.photo_root, BOOK_ID, TZ_CN, EXPORTED_AT).unwrap();
        assert_eq!(probe.included_photos, 1);
        assert_eq!(probe.included_photo_bytes, 8 * 1024 * 1024);
        assert_eq!(probe.unsupported_photos, 1);
        let report = export_to(&conn, &env, "exact.zip", EXPORTED_AT);
        assert_eq!(report.photos_included, 1);
        assert_eq!(report.photos_skipped_unsupported, 1);
        assert_eq!(report.unsupported_photos[0].reason, "photo_too_large");
        inspect_photo_package(&env.out("exact.zip")).unwrap();

        // 9 个 8 MiB 条目 → ZIP 预算超过 64 MiB。
        let refs_9: Vec<&str> = vec!["\"book_1/exact.jpg\""; 9];
        let json_9 = format!("{{\"s\":[{}]}}", refs_9.join(","));
        conn.execute(
            "UPDATE details SET img_json = ?1 WHERE id = ?2",
            rusqlite::params![json_9, id],
        )
        .unwrap();
        let error = photo_export_probe(&conn, &env.photo_root, BOOK_ID, TZ_CN, EXPORTED_AT)
            .unwrap_err()
            .to_string();
        assert!(
            error.contains("PHOTO_EXPORT_ERR:export_limit_exceeded"),
            "unexpected error: {error}"
        );
        assert!(error.contains("64 MiB"), "unexpected error: {error}");

        // 17 个 8 MiB 条目 → 解压总图字节超过 128 MiB。
        let refs_17: Vec<&str> = vec!["\"book_1/exact.jpg\""; 17];
        let json_17 = format!("{{\"s\":[{}]}}", refs_17.join(","));
        conn.execute(
            "UPDATE details SET img_json = ?1 WHERE id = ?2",
            rusqlite::params![json_17, id],
        )
        .unwrap();
        let error = photo_export_probe(&conn, &env.photo_root, BOOK_ID, TZ_CN, EXPORTED_AT)
            .unwrap_err()
            .to_string();
        assert!(
            error.contains("PHOTO_EXPORT_ERR:export_limit_exceeded"),
            "unexpected error: {error}"
        );
    }

    #[test]
    fn post_snapshot_deletes_retry_cancel_panic_and_failure_clean_part() {
        let env = TestEnv::new("resilience");
        let conn = seeded_conn();
        let p1 = jpeg(b"resilient-1");
        let p2 = png(b"resilient-2");
        let path1 = env.write_photo("book_1/p1.jpg", &p1);
        env.write_photo("book_1/p2.png", &p2);
        let _id = insert_detail(
            &conn,
            export_detail(100, Some(r#"{"s":["book_1/p1.jpg","book_1/p2.png"]}"#)),
        );

        // 快照后文件消失：按缺图跳过并产出合法零图/单图包。
        let snapshot = snapshot_for(&conn, &env, "vanished.zip", EXPORTED_AT);
        std::fs::remove_file(&path1).unwrap();
        let report = run_photo_export(&snapshot, &PhotoExportHooks::default()).unwrap();
        assert_eq!(report.photos_included, 1);
        assert_eq!(report.photos_skipped_missing, 1);
        assert_eq!(report.missing_photos[0].key, "book_1/p1.jpg");
        inspect_photo_package(&env.out("vanished.zip")).unwrap();

        // 扫描后、写入前文件被删：重扫后按缺图列入清单。
        env.write_photo("book_1/p1.jpg", &p1);
        let snapshot = snapshot_for(&conn, &env, "race.zip", EXPORTED_AT);
        let removed = AtomicBool::new(false);
        let path_clone = path1.clone();
        let on_progress = |progress: &PhotoExportProgress| {
            if progress.total_photos == 0
                && progress.processed_rows >= 1
                && !removed.swap(true, Ordering::SeqCst)
            {
                let _ = std::fs::remove_file(&path_clone);
            }
        };
        let hooks = PhotoExportHooks {
            on_progress: Some(&on_progress),
            ..Default::default()
        };
        let report = run_photo_export(&snapshot, &hooks).unwrap();
        assert_eq!(report.photos_included, 1);
        assert_eq!(report.photos_skipped_missing, 1);
        assert!(!env.out("race.zip.part").exists());
        inspect_photo_package(&env.out("race.zip")).unwrap();

        // 取消（扫描阶段）：不出最终文件、不留 .part。
        env.write_photo("book_1/p1.jpg", &p1);
        let seen_rows = AtomicUsize::new(0);
        let on_progress = |progress: &PhotoExportProgress| {
            if progress.total_photos == 0 {
                seen_rows.store(
                    usize::try_from(progress.processed_rows).unwrap_or(0),
                    Ordering::SeqCst,
                );
            }
        };
        let is_canceled = || seen_rows.load(Ordering::SeqCst) >= 1;
        let hooks = PhotoExportHooks {
            is_canceled: Some(&is_canceled),
            on_progress: Some(&on_progress),
            enter_finalizing: None,
        };
        let snapshot = snapshot_for(&conn, &env, "cancel-scan.zip", EXPORTED_AT);
        assert_code(run_photo_export(&snapshot, &hooks), "canceled");
        assert!(!env.out("cancel-scan.zip").exists());
        assert!(!env.out("cancel-scan.zip.part").exists());

        // 取消（写入照片阶段）：在第二个条目检查点取消并清理 .part。
        let seen_photos = AtomicUsize::new(0);
        let on_progress = |progress: &PhotoExportProgress| {
            if progress.processed_photos > 0 {
                seen_photos.store(
                    usize::try_from(progress.processed_photos).unwrap_or(0),
                    Ordering::SeqCst,
                );
            }
        };
        let is_canceled = || seen_photos.load(Ordering::SeqCst) >= 1;
        let hooks = PhotoExportHooks {
            is_canceled: Some(&is_canceled),
            on_progress: Some(&on_progress),
            enter_finalizing: None,
        };
        let snapshot = snapshot_for(&conn, &env, "cancel-write.zip", EXPORTED_AT);
        assert_code(run_photo_export(&snapshot, &hooks), "canceled");
        assert!(!env.out("cancel-write.zip").exists());
        assert!(!env.out("cancel-write.zip.part").exists());

        // Finalizing 拒绝取消：enter_finalizing 返回 false → 清理 .part 并返回 canceled。
        let enter = || false;
        let hooks = PhotoExportHooks {
            enter_finalizing: Some(&enter),
            ..Default::default()
        };
        let snapshot = snapshot_for(&conn, &env, "finalizing-cancel.zip", EXPORTED_AT);
        assert_code(run_photo_export(&snapshot, &hooks), "canceled");
        assert!(!env.out("finalizing-cancel.zip").exists());
        assert!(!env.out("finalizing-cancel.zip.part").exists());

        // worker panic：PartFileGuard 清理 .part。
        let snapshot = snapshot_for(&conn, &env, "panic.zip", EXPORTED_AT);
        let panicking = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            let on_progress = |progress: &PhotoExportProgress| {
                if progress.processed_photos >= 1 {
                    panic!("forced export panic");
                }
            };
            let hooks = PhotoExportHooks {
                on_progress: Some(&on_progress),
                ..Default::default()
            };
            let _ = run_photo_export(&snapshot, &hooks);
        }));
        assert!(panicking.is_err());
        assert!(!env.out("panic.zip").exists());
        assert!(!env.out("panic.zip.part").exists());

        // 输出目录不存在：export_write_error 且零残留。
        let mut bad_snapshot = snapshot_for(&conn, &env, "bad.zip", EXPORTED_AT);
        bad_snapshot.opts.out_path = env.base.join("missing-dir").join("bad.zip");
        assert_code(
            run_photo_export(&bad_snapshot, &PhotoExportHooks::default()),
            "export_write_error",
        );
        assert!(!env.base.join("missing-dir").join("bad.zip.part").exists());
    }

    #[test]
    fn exported_package_passes_existing_import_pipeline() {
        let env = TestEnv::new("roundtrip");
        let conn = seeded_conn();
        let p1 = jpeg(b"roundtrip-photo-1");
        let p2 = png(b"roundtrip-photo-2");
        env.write_photo("book_1/rt1.jpg", &p1);
        env.write_photo("book_1/rt2.png", &p2);
        let (group_id, category_id): (Option<i64>, Option<i64>) = conn
            .query_row(
                "SELECT g.id, c.id FROM type_groups g
                 JOIN categories c ON c.group_id = g.id
                 WHERE g.book_id = 1 AND g.name = '餐饮' AND c.name = '早餐' LIMIT 1",
                [],
                |row| Ok((Some(row.get(0)?), Some(row.get(1)?))),
            )
            .unwrap();
        let account_id: Option<i64> = conn
            .query_row(
                "SELECT id FROM accounts WHERE book_id = 1 AND name = '现金' LIMIT 1",
                [],
                |row| row.get(0),
            )
            .ok();
        let mut first = export_detail(100, Some(r#"{"s":["book_1/rt1.jpg"]}"#));
        first.group_id = group_id;
        first.category_id = category_id;
        first.account_id = account_id;
        let mut second = export_detail(200, Some(r#"{"s":["book_1/rt2.png"]}"#));
        second.group_id = group_id;
        second.category_id = category_id;
        second.account_id = account_id;
        let _id1 = insert_detail(&conn, first);
        let _id2 = insert_detail(&conn, second);

        let out = env.out("roundtrip.zip");
        let report = export_to(&conn, &env, "roundtrip.zip", EXPORTED_AT);
        assert_eq!(report.photos_included, 2);
        inspect_photo_package(&out).unwrap();

        // 用既有图文包导入引擎把导出包作为新批次再导入同一账本（生产导入路径）。
        let import_opts = PhotoImportOptions {
            source_file_name: "roundtrip.zip".to_string(),
            photo_root: env.photo_root.clone(),
            session_id: 1,
            now_ms: EXPORTED_AT,
            utc_offset_ms: TZ_CN,
            allow_duplicate: true,
            mode: PhotoImportMode::New,
            available_bytes: i64::MAX,
        };
        let staged = stage_photo_package(&out, &import_opts, &PhotoImportHooks::default()).unwrap();
        let imported = apply_staged_photo_package(
            &conn,
            1,
            &import_opts,
            staged,
            &PhotoImportHooks::default(),
        )
        .unwrap();
        assert_eq!(imported.imported, 2);
        assert_eq!(imported.skipped, 0);
        assert_eq!(imported.photos_written, 2);
        let detail_count: i64 = conn
            .query_row("SELECT COUNT(*) FROM details", [], |row| row.get(0))
            .unwrap();
        assert_eq!(detail_count, 4);
        let sha1 = sha256_hex_of(&p1);
        let sha2 = sha256_hex_of(&p2);
        let new_jsons: Vec<Option<String>> = {
            let mut stmt = conn
                .prepare("SELECT img_json FROM details WHERE import_batch_id = ?1 ORDER BY id ASC")
                .unwrap();
            let rows = stmt
                .query_map([imported.batch_id], |row| row.get::<_, Option<String>>(0))
                .unwrap();
            let mut values = Vec::new();
            for row in rows {
                values.push(row.unwrap());
            }
            values
        };
        assert_eq!(
            new_jsons,
            vec![
                Some(format!(r#"{{"s":["book_1/import_{sha1}.jpg"]}}"#)),
                Some(format!(r#"{{"s":["book_1/import_{sha2}.png"]}}"#)),
            ]
        );
        assert!(env
            .photos_dir()
            .join(format!("book_1/import_{sha1}.jpg"))
            .is_file());
        assert!(env
            .photos_dir()
            .join(format!("book_1/import_{sha2}.png"))
            .is_file());
        assert!(!env.out("roundtrip.zip.part").exists());
    }
}
