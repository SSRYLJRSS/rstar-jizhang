//! 统一标准账单包 `ledger-package-v1` 导出引擎（Q4-A 阻断顺序、确定性 ZIP、原子落盘）。

use std::fs::File;
use std::io::{self, BufWriter, Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};

use rusqlite::{Connection, OptionalExtension};
use sha2::{Digest, Sha256};
use zip::write::SimpleFileOptions;
use zip::{CompressionMethod, ZipWriter};

use crate::account_init::{
    account_init_csv, EXPORT_DUPLICATE_NAME, EXPORT_FOREIGN_CURRENCY,
    MAX_DATA_ROWS as MAX_ACCOUNT_ROWS,
};
use crate::csvio::{standard_csv_prefix, standard_csv_row, standard_v2_csv_prefix};
use crate::export_preflight::{
    book_currency_id, build_v2_cells, prepare_export_selection, ExportScope,
};
use crate::ledger_package::LEDGER_PKG_ERR_PREFIX;
use crate::photo_export_package::{
    PhotoExportGeneration, PhotoExportRow, PhotoExportSkipItem, EXPORT_SPACE_RESERVE_BYTES,
};
use crate::photo_package::{is_valid_manifest_key, strict_json};
use crate::photo_sync::{current_generation_state, photo_key_of, CurrentGenerationState};
use crate::tabular_import::{query_standard_export_rows_with_meta, MAX_DATA_ROWS};
use crate::StorageError;

const MAX_PHOTO_BYTES: u64 = 8 * 1024 * 1024;
const MAX_PHOTOS: usize = 2_000;
const MAX_PHOTOS_TOTAL_BYTES: u64 = 128 * 1024 * 1024;
const MAX_ZIP_BYTES: u64 = 64 * 1024 * 1024;
const MAX_ZIP_ENTRIES: usize = 2_500;
const MAX_MANIFEST_BYTES: u64 = 1024 * 1024;
const MAX_SKIP_ITEMS: usize = 5_000;
const MAX_WRITE_RETRIES: u32 = 4;
const PHOTO_KEY_MAX_CHARS: usize = 200;
const PHOTO_KEY_MAX_SEGMENTS: usize = 6;
const PHOTOS_CSV_HEADER: &str = "数据行号,图片顺序,图片路径,SHA256\n";

fn export_err(code: &str, detail: &str) -> StorageError {
    StorageError::Invalid(format!("{LEDGER_PKG_ERR_PREFIX}{code}: {detail}"))
}

fn write_err(detail: &str, error: impl std::fmt::Display) -> StorageError {
    export_err("export_write_error", &format!("{detail}: {error}"))
}

/// 统一包导出预检结果（字段与 `LedgerPackageExportProbeDto` 对齐）。
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct LedgerPackageExportProbe {
    /// 回显入参 `exported_at_ms`。
    pub exported_at_ms: i64,
    /// 存活账户数。
    pub account_rows: i64,
    /// 业务流水行数。
    pub ledger_rows: i64,
    /// 账单格式 `standard-ledger-v1/v2`。
    pub ledger_format: String,
    /// 触发 v2 的稳定原因。
    pub v2_reasons: Vec<String>,
    /// 预检 warning 码。
    pub warnings: Vec<String>,
    /// 有效图片引用数。
    pub referenced_photos: i64,
    /// 可随包图片数。
    pub included_photos: i64,
    /// 缺图跳过数。
    pub missing_photos: i64,
    /// 不可打包跳过数。
    pub unsupported_photos: i64,
    /// 损坏/非法引用跳过数。
    pub invalid_refs: i64,
    /// `accounts.csv` 最终字节数。
    pub accounts_csv_bytes: i64,
    /// `ledger.csv` 最终字节数。
    pub ledger_csv_bytes: i64,
    /// 随包图片原始字节合计。
    pub included_photo_bytes: i64,
    /// `manifest.json` 最终字节数。
    pub manifest_bytes: i64,
    /// `accounts_csv_bytes + ledger_csv_bytes + included_photo_bytes + manifest_bytes + 8 MiB`。
    pub required_export_bytes: i64,
}

/// 统一包导出报告（字段与 `LedgerPackageExportReportDto` 对齐）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LedgerPackageExportReport {
    /// 最终 ZIP 路径。
    pub path: String,
    /// 存活账户数。
    pub account_rows: i64,
    /// 业务流水行数。
    pub ledger_rows: i64,
    /// 账单格式 `standard-ledger-v1/v2`。
    pub ledger_format: String,
    /// 随包图片数。
    pub photos_included: i64,
    /// 随包图片原始字节合计。
    pub photo_bytes: i64,
    /// 缺图跳过数。
    pub photos_skipped_missing: i64,
    /// 不可打包跳过数。
    pub photos_skipped_unsupported: i64,
    /// 损坏/非法引用跳过数。
    pub photos_skipped_invalid: i64,
    /// 缺图清单。
    pub missing_photos: Vec<PhotoExportSkipItem>,
    /// 不可打包清单。
    pub unsupported_photos: Vec<PhotoExportSkipItem>,
    /// 损坏/非法引用清单。
    pub invalid_refs: Vec<PhotoExportSkipItem>,
}

/// 导出进度快照。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct LedgerPackageExportProgress {
    /// 已处理图片数。
    pub processed_photos: i64,
    /// 随包图片总数。
    pub total_photos: i64,
    /// 已处理账单数据行数。
    pub processed_rows: i64,
    /// 账单数据行总数。
    pub total_rows: i64,
}

/// 导出 worker 钩子。
#[derive(Default)]
pub struct LedgerPackageExportHooks<'a> {
    /// 返回 true 表示已请求取消。
    pub is_canceled: Option<&'a dyn Fn() -> bool>,
    /// 进度回调。
    pub on_progress: Option<&'a dyn Fn(&LedgerPackageExportProgress)>,
    /// 写完全部条目后、sync/rename 前调用；返回 false 表示取消生效。
    pub enter_finalizing: Option<&'a dyn Fn() -> bool>,
}

impl LedgerPackageExportHooks<'_> {
    fn canceled(&self) -> bool {
        self.is_canceled.is_some_and(|f| f())
    }

    fn progress(&self, progress: &LedgerPackageExportProgress) {
        if let Some(f) = self.on_progress {
            f(progress);
        }
    }

    fn enter_finalizing(&self) -> bool {
        self.enter_finalizing.is_none_or(|f| f())
    }
}

/// 导出参数。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LedgerPackageExportOptions {
    /// 目标账本 id。
    pub book_id: i64,
    /// 本地时区相对 UTC 偏移毫秒。
    pub utc_offset_ms: i64,
    /// 导出时间（UTC 毫秒），写入 manifest 并参与确定性字节。
    pub exported_at_ms: i64,
    /// 照片根目录（含 `CURRENT`）。
    pub photo_root: PathBuf,
    /// 最终 ZIP 输出路径。
    pub out_path: PathBuf,
    /// 输出卷可用字节数。
    pub available_bytes: i64,
}

/// 只读导出快照（锁外扫描/写包共用）。
#[derive(Debug, Clone)]
pub struct LedgerPackageExportSnapshot {
    /// 导出参数。
    pub opts: LedgerPackageExportOptions,
    /// `"v1"` 或 `"v2"`。
    pub format_version: String,
    /// `standard-ledger-v1/v2`。
    pub ledger_format: String,
    /// 存活账户数。
    pub account_rows: i64,
    accounts_csv: Option<String>,
    ledger_csv: Option<String>,
    /// 按 `time_ms ASC, id ASC` 排序的业务行。
    pub rows: Vec<PhotoExportRow>,
    /// 快照时的当前照片代状态。
    pub generation: PhotoExportGeneration,
    /// v2 原因。
    pub v2_reasons: Vec<String>,
    warnings: Vec<String>,
}

/// 导出扫描结果。
#[derive(Debug, Clone)]
pub struct LedgerPackageExportScan {
    /// 存活账户数。
    pub account_rows: i64,
    /// 业务流水行数。
    pub ledger_rows: i64,
    /// 账单格式。
    pub ledger_format: String,
    /// 有效引用数。
    pub referenced_photos: i64,
    /// 可随包图片数。
    pub included_photos: usize,
    /// 缺图数。
    pub missing_photos: usize,
    /// 不可打包数。
    pub unsupported_photos: usize,
    /// 损坏数。
    pub invalid_refs: usize,
    /// 随包图片字节。
    pub included_photo_bytes: u64,
    /// `accounts.csv` 字节数。
    pub accounts_csv_bytes: u64,
    /// `ledger.csv` 字节数。
    pub ledger_csv_bytes: u64,
    /// `manifest.json` 字节数。
    pub manifest_bytes: u64,
    /// 预测 ZIP 字节数。
    pub zip_bytes: u64,
    /// 所需空间。
    pub required_export_bytes: i64,
    manifest_text: String,
    photos_csv: Option<String>,
    plan: ExportPlan,
}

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
    PhotoProbe::Included {
        ext,
        size: data.len() as u64,
        sha256: sha256_hex(&data),
    }
}

fn is_valid_source_key(key: &str) -> bool {
    if key.is_empty() || key.chars().count() > PHOTO_KEY_MAX_CHARS {
        return false;
    }
    if key.starts_with('/')
        || key.contains('\\')
        || key.chars().any(|c| (c as u32) <= 0x1F || c == '\u{7F}')
    {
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
                    Some(key) if is_valid_source_key(&key) && is_valid_manifest_key(&key) => {
                        out.push(ParsedRef::Valid { key, source_order });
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

/// 构建只读导出快照（Q4-A ①-⑤ 阻断顺序，零文件）。
pub fn build_ledger_package_export_snapshot(
    conn: &Connection,
    opts: LedgerPackageExportOptions,
) -> Result<LedgerPackageExportSnapshot, StorageError> {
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
    // ② 既有 export_preflight。
    let (preflight, selected_rows, _sum) =
        prepare_export_selection(conn, opts.book_id, 0, 0, ExportScope::PhotoPackage)?;
    // ③ 行数/存活账户数限额。
    let live_account_count: i64 = conn.query_row(
        "SELECT COUNT(*) FROM accounts WHERE book_id = ?1 AND deleted = 0",
        [opts.book_id],
        |row| row.get(0),
    )?;
    if selected_rows.len() > MAX_DATA_ROWS
        || live_account_count > i64::try_from(MAX_ACCOUNT_ROWS).unwrap_or(i64::MAX)
    {
        return Err(export_err(
            "export_limit_exceeded",
            "超过导出行数或账户数上限",
        ));
    }
    // ④ 存活账户非主币/同名阻断（裸码）。
    let main_currency = book_currency_id(conn, opts.book_id)?;
    let account_rows: Vec<(i64, String)> = {
        let mut stmt = conn.prepare(
            "SELECT currency_id, name FROM accounts
             WHERE book_id = ?1 AND deleted = 0 ORDER BY id ASC",
        )?;
        let rows = stmt.query_map([opts.book_id], |row| {
            Ok((row.get::<_, i64>(0)?, row.get::<_, String>(1)?))
        })?;
        rows.collect::<Result<Vec<_>, _>>()?
    };
    if account_rows
        .iter()
        .any(|(currency_id, _)| *currency_id != main_currency)
    {
        return Err(StorageError::Invalid(EXPORT_FOREIGN_CURRENCY.to_string()));
    }
    let mut name_counts: std::collections::HashMap<&str, usize> = std::collections::HashMap::new();
    for (_, name) in &account_rows {
        let count = name_counts.entry(name.trim()).or_insert(0);
        *count += 1;
        if *count >= 2 {
            return Err(StorageError::Invalid(EXPORT_DUPLICATE_NAME.to_string()));
        }
    }
    // ⑤ 0 账户且 0 流水。
    if account_rows.is_empty() && selected_rows.is_empty() {
        return Err(export_err("empty_package", "没有可导出的账户或流水"));
    }

    let (accounts_csv, account_rows_count) = if account_rows.is_empty() {
        (None, 0i64)
    } else {
        let (csv, count) = account_init_csv(conn, opts.book_id)?;
        (Some(csv), i64::try_from(count).unwrap_or(i64::MAX))
    };

    let (format_version, ledger_format, rows, ledger_csv) = if selected_rows.is_empty() {
        (
            "v1".to_string(),
            "standard-ledger-v1".to_string(),
            Vec::new(),
            None,
        )
    } else if preflight.needs_v2 {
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
        let mut text = standard_v2_csv_prefix();
        for row in &rows {
            text.push_str(&standard_csv_row(&row.cells));
        }
        (
            "v2".to_string(),
            "standard-ledger-v2".to_string(),
            rows,
            Some(text),
        )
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
            rows.push(PhotoExportRow {
                data_row,
                detail_id: row.detail_id,
                source_batch_id: row.import_batch_id,
                img_json: row.img_json,
                cells: row.cells.to_vec(),
            });
        }
        let mut text = standard_csv_prefix();
        for row in &rows {
            text.push_str(&standard_csv_row(&row.cells));
        }
        (
            "v1".to_string(),
            "standard-ledger-v1".to_string(),
            rows,
            Some(text),
        )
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
    let warnings = preflight
        .issues
        .iter()
        .map(|issue| issue.code.clone())
        .collect();
    Ok(LedgerPackageExportSnapshot {
        opts,
        format_version,
        ledger_format,
        account_rows: account_rows_count,
        accounts_csv,
        ledger_csv,
        rows,
        generation,
        v2_reasons: preflight.v2_reasons,
        warnings,
    })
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

fn export_row_allows_photos(snapshot: &LedgerPackageExportSnapshot, row: &PhotoExportRow) -> bool {
    if snapshot.format_version == "v2" {
        row.cells.get(18).map(|c| c.trim()) == Some("普通")
    } else {
        true
    }
}

fn scan_plan(
    snapshot: &LedgerPackageExportSnapshot,
    hooks: &LedgerPackageExportHooks<'_>,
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
                            ParsedRef::Valid { key, source_order } => {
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
        hooks.progress(&LedgerPackageExportProgress {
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
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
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

fn serialize_manifest(snapshot: &LedgerPackageExportSnapshot, plan: &ExportPlan) -> String {
    let mut out = String::new();
    out.push_str("{\"format\":\"rstar-ledger-package-v1\",\"kind\":\"export\",\"created_at_ms\":");
    out.push_str(&snapshot.opts.exported_at_ms.to_string());
    out.push_str(",\"contents\":{");
    let mut first = true;
    if snapshot.accounts_csv.is_some() {
        out.push_str(
            "\"accounts_file\":\"accounts.csv\",\"accounts_format\":\"rstar-account-init-v1\"",
        );
        first = false;
    }
    if !snapshot.rows.is_empty() {
        if !first {
            out.push(',');
        }
        out.push_str("\"ledger_file\":\"ledger.csv\",\"ledger_format\":");
        push_json_string(&mut out, &snapshot.ledger_format);
        first = false;
    }
    if !plan.included.is_empty() {
        if !first {
            out.push(',');
        }
        out.push_str("\"photos_manifest\":\"photos.csv\"");
    }
    out.push_str("},\"stats\":{\"account_rows\":");
    out.push_str(&snapshot.account_rows.to_string());
    out.push_str(",\"ledger_rows\":");
    out.push_str(&snapshot.rows.len().to_string());
    out.push_str(",\"photos_included\":");
    out.push_str(&plan.included.len().to_string());
    out.push_str(",\"photo_bytes\":");
    out.push_str(&plan.photo_bytes.to_string());
    out.push_str("},\"export_audit\":{\"missing_count\":");
    out.push_str(&plan.missing.len().to_string());
    out.push_str(",\"unsupported_count\":");
    out.push_str(&plan.unsupported.len().to_string());
    out.push_str(",\"missing_photos\":");
    push_skip_array(&mut out, &plan.missing);
    out.push_str(",\"unsupported_photos\":");
    push_skip_array(&mut out, &plan.unsupported);
    out.push_str(",\"invalid_refs\":");
    push_skip_array(&mut out, &plan.invalid);
    out.push_str("}}");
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

fn sorted_included(plan: &ExportPlan) -> Vec<&IncludedPhoto> {
    let mut list: Vec<&IncludedPhoto> = plan.included.iter().collect();
    list.sort_by(|a, b| a.rel_path.cmp(&b.rel_path));
    list
}

fn finalize_scan(
    snapshot: &LedgerPackageExportSnapshot,
    plan: ExportPlan,
) -> Result<LedgerPackageExportScan, StorageError> {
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
            "manifest.json 超过 1 MiB",
        ));
    }
    let entries = 1usize
        .saturating_add(usize::from(snapshot.accounts_csv.is_some()))
        .saturating_add(usize::from(snapshot.ledger_csv.is_some()))
        .saturating_add(usize::from(!plan.included.is_empty()))
        .saturating_add(plan.included.len());
    if entries > MAX_ZIP_ENTRIES {
        return Err(export_err("export_limit_exceeded", "ZIP 条目数超过上限"));
    }
    let photos_csv = if plan.included.is_empty() {
        None
    } else {
        Some(serialize_photos_csv(&plan.included))
    };
    let accounts_csv_bytes = snapshot
        .accounts_csv
        .as_ref()
        .map_or(0u64, |csv| csv.len() as u64);
    let ledger_csv_bytes = snapshot
        .ledger_csv
        .as_ref()
        .map_or(0u64, |csv| csv.len() as u64);
    let included_photo_bytes = plan.photo_bytes;
    let accounts_i64 = i64::try_from(accounts_csv_bytes)
        .map_err(|_| export_err("export_limit_exceeded", "账户字节超过上限"))?;
    let ledger_i64 = i64::try_from(ledger_csv_bytes)
        .map_err(|_| export_err("export_limit_exceeded", "账单字节超过上限"))?;
    let photo_i64 = i64::try_from(included_photo_bytes)
        .map_err(|_| export_err("export_limit_exceeded", "图片字节超过上限"))?;
    let manifest_i64 = i64::try_from(manifest_text.len())
        .map_err(|_| export_err("export_limit_exceeded", "清单字节超过上限"))?;
    let required_export_bytes = accounts_i64
        .saturating_add(ledger_i64)
        .saturating_add(photo_i64)
        .saturating_add(manifest_i64)
        .saturating_add(EXPORT_SPACE_RESERVE_BYTES);
    let mut scan = LedgerPackageExportScan {
        account_rows: snapshot.account_rows,
        ledger_rows: i64::try_from(snapshot.rows.len()).unwrap_or(i64::MAX),
        ledger_format: snapshot.ledger_format.clone(),
        referenced_photos: plan.referenced_photos,
        included_photos: plan.included.len(),
        missing_photos: plan.missing.len(),
        unsupported_photos: plan.unsupported.len(),
        invalid_refs: plan.invalid.len(),
        included_photo_bytes,
        accounts_csv_bytes,
        ledger_csv_bytes,
        manifest_bytes: manifest_text.len() as u64,
        zip_bytes: 0,
        required_export_bytes,
        manifest_text,
        photos_csv,
        plan,
    };
    let zip_bytes = measure_zip_size(snapshot, &scan)?;
    if zip_bytes > MAX_ZIP_BYTES {
        return Err(export_err("export_limit_exceeded", "ZIP 文件超过 64 MiB"));
    }
    scan.zip_bytes = zip_bytes;
    Ok(scan)
}

/// 锁外扫描并校验全部限额（probe/begin 共用）。
pub fn scan_ledger_package_export_snapshot(
    snapshot: &LedgerPackageExportSnapshot,
) -> Result<LedgerPackageExportScan, StorageError> {
    let hooks = LedgerPackageExportHooks::default();
    let plan = scan_plan(snapshot, &hooks)?;
    finalize_scan(snapshot, plan)
}

/// 锁外只读预检快照。
pub fn probe_ledger_package_export_snapshot(
    snapshot: &LedgerPackageExportSnapshot,
) -> Result<LedgerPackageExportProbe, StorageError> {
    if snapshot.rows.is_empty() && snapshot.accounts_csv.is_none() {
        return Err(export_err("empty_package", "没有可导出的账户或流水"));
    }
    let scan = scan_ledger_package_export_snapshot(snapshot)?;
    Ok(LedgerPackageExportProbe {
        exported_at_ms: snapshot.opts.exported_at_ms,
        account_rows: scan.account_rows,
        ledger_rows: scan.ledger_rows,
        ledger_format: scan.ledger_format,
        v2_reasons: snapshot.v2_reasons.clone(),
        warnings: snapshot.warnings.clone(),
        referenced_photos: scan.referenced_photos,
        included_photos: i64::try_from(scan.included_photos).unwrap_or(i64::MAX),
        missing_photos: i64::try_from(scan.missing_photos).unwrap_or(i64::MAX),
        unsupported_photos: i64::try_from(scan.unsupported_photos).unwrap_or(i64::MAX),
        invalid_refs: i64::try_from(scan.invalid_refs).unwrap_or(i64::MAX),
        accounts_csv_bytes: i64::try_from(scan.accounts_csv_bytes).unwrap_or(i64::MAX),
        ledger_csv_bytes: i64::try_from(scan.ledger_csv_bytes).unwrap_or(i64::MAX),
        included_photo_bytes: i64::try_from(scan.included_photo_bytes).unwrap_or(i64::MAX),
        manifest_bytes: i64::try_from(scan.manifest_bytes).unwrap_or(i64::MAX),
        required_export_bytes: scan.required_export_bytes,
    })
}

/// 存储层只读预检便捷入口。
pub fn ledger_package_export_probe(
    conn: &Connection,
    photo_root: &Path,
    book_id: i64,
    utc_offset_ms: i64,
    exported_at_ms: i64,
) -> Result<LedgerPackageExportProbe, StorageError> {
    let snapshot = build_ledger_package_export_snapshot(
        conn,
        LedgerPackageExportOptions {
            book_id,
            utc_offset_ms,
            exported_at_ms,
            photo_root: photo_root.to_path_buf(),
            out_path: PathBuf::new(),
            available_bytes: i64::MAX,
        },
    )?;
    probe_ledger_package_export_snapshot(&snapshot)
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
    Real(&'a LedgerPackageExportHooks<'a>),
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

fn write_text_entry<W: Write + Seek>(
    zip: &mut ZipWriter<W>,
    name: &str,
    text: &str,
    opts: SimpleFileOptions,
) -> Result<(), WriteStop> {
    zip.start_file(name, opts).map_err(zip_write_err)?;
    zip.write_all(text.as_bytes()).map_err(zip_write_err)
}

fn write_zip_entries<W: Write + Seek>(
    zip: &mut ZipWriter<W>,
    snapshot: &LedgerPackageExportSnapshot,
    scan: &LedgerPackageExportScan,
    mode: WriteMode<'_>,
) -> Result<(), WriteStop> {
    let total_rows = i64::try_from(snapshot.rows.len()).unwrap_or(i64::MAX);
    let total_photos = i64::try_from(scan.plan.included.len()).unwrap_or(i64::MAX);
    let text_opts = text_options();
    let photo_opts = photo_options();

    check_cancel(&mode)?;
    write_text_entry(zip, "manifest.json", &scan.manifest_text, text_opts)?;

    if let Some(accounts_csv) = &snapshot.accounts_csv {
        check_cancel(&mode)?;
        write_text_entry(zip, "accounts.csv", accounts_csv, text_opts)?;
    }
    if !snapshot.rows.is_empty() && snapshot.ledger_csv.is_some() {
        // 逐行写入账单，便于进度回报与取消检查。
        check_cancel(&mode)?;
        zip.start_file("ledger.csv", text_opts)
            .map_err(zip_write_err)?;
        let prefix = if snapshot.format_version == "v2" {
            standard_v2_csv_prefix()
        } else {
            standard_csv_prefix()
        };
        zip.write_all(prefix.as_bytes()).map_err(zip_write_err)?;
        for (index, row) in snapshot.rows.iter().enumerate() {
            check_cancel(&mode)?;
            zip.write_all(standard_csv_row(&row.cells).as_bytes())
                .map_err(zip_write_err)?;
            if let WriteMode::Real(hooks) = &mode {
                hooks.progress(&LedgerPackageExportProgress {
                    processed_photos: 0,
                    total_photos,
                    processed_rows: i64::try_from(index.saturating_add(1)).unwrap_or(i64::MAX),
                    total_rows,
                });
            }
        }
    }
    if let Some(photos_csv) = &scan.photos_csv {
        check_cancel(&mode)?;
        write_text_entry(zip, "photos.csv", photos_csv, text_opts)?;
    }
    let zeros = [0u8; 64 * 1024];
    for (index, photo) in sorted_included(&scan.plan).into_iter().enumerate() {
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
                hooks.progress(&LedgerPackageExportProgress {
                    processed_photos: i64::try_from(index.saturating_add(1)).unwrap_or(i64::MAX),
                    total_photos,
                    processed_rows: total_rows,
                    total_rows,
                });
            }
        }
    }
    check_cancel(&mode)?;
    Ok(())
}

fn measure_zip_size(
    snapshot: &LedgerPackageExportSnapshot,
    scan: &LedgerPackageExportScan,
) -> Result<u64, StorageError> {
    let mut sink = CountingSink::default();
    {
        let mut zip = ZipWriter::new(&mut sink);
        write_zip_entries(&mut zip, snapshot, scan, WriteMode::Measure).map_err(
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
    snapshot: &LedgerPackageExportSnapshot,
    scan: &LedgerPackageExportScan,
    hooks: &LedgerPackageExportHooks<'_>,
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

fn build_report(
    snapshot: &LedgerPackageExportSnapshot,
    scan: &LedgerPackageExportScan,
) -> LedgerPackageExportReport {
    LedgerPackageExportReport {
        path: snapshot.opts.out_path.to_string_lossy().into_owned(),
        account_rows: scan.account_rows,
        ledger_rows: scan.ledger_rows,
        ledger_format: scan.ledger_format.clone(),
        photos_included: i64::try_from(scan.included_photos).unwrap_or(i64::MAX),
        photo_bytes: i64::try_from(scan.included_photo_bytes).unwrap_or(i64::MAX),
        photos_skipped_missing: i64::try_from(scan.missing_photos).unwrap_or(i64::MAX),
        photos_skipped_unsupported: i64::try_from(scan.unsupported_photos).unwrap_or(i64::MAX),
        photos_skipped_invalid: i64::try_from(scan.invalid_refs).unwrap_or(i64::MAX),
        missing_photos: scan.plan.missing.clone(),
        unsupported_photos: scan.plan.unsupported.clone(),
        invalid_refs: scan.plan.invalid.clone(),
    }
}

/// 无锁 worker 入口：流式写 `out_path.part`，flush/sync 后原子 `rename` 为最终 ZIP。
pub fn run_ledger_package_export(
    snapshot: &LedgerPackageExportSnapshot,
    hooks: &LedgerPackageExportHooks<'_>,
) -> Result<LedgerPackageExportReport, StorageError> {
    if snapshot.rows.is_empty() && snapshot.accounts_csv.is_none() {
        return Err(export_err("empty_package", "没有可导出的账户或流水"));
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
        if snapshot.opts.available_bytes < scan.required_export_bytes {
            return Err(export_err("insufficient_space", "可用空间不足"));
        }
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
