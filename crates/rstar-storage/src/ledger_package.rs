//! 统一标准账单包 `ledger-package-v1` 导入引擎与历史 `photo-package-v1/v2` 兼容入口。
//!
//! 分层：
//! 1. [`classify_package`] 严格按 6 步顺序完成 ZIP 安全壳与顶层分类；
//! 2. [`ledger_package_preflight`] 只读预检（统一包按 `manifest.kind` 隔离 `compat_mode`，
//!    历史图片包保持原严格语义与 `PHOTO_PKG_ERR:*`）；
//! 3. [`stage_ledger_package`] 锁外校验并写 `<photo_root>/.import-staging/<session>/`；
//! 4. [`apply_staged_ledger_package`] 单事务写入账户、账单、缺项确认与图片落位，
//!    任一步失败/取消/panic 回滚并清理本次新落位文件与 staging。

use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::fs::File;
use std::io::{BufReader, Read};
use std::path::{Path, PathBuf};

use rusqlite::{Connection, OptionalExtension};
use zip::ZipArchive;

use crate::account_init::{
    account_init_commit_bytes, account_init_preflight_bytes, parse_source_rows, AccountInitAction,
    AccountInitPreflight, MissingAccountKind,
};
use crate::csvio::{parse_csv_records_raw, parse_standard_csv_versioned};
use crate::import_preflight::{
    commit_unified_in_tx, unified_preflight_bytes, BlankFieldResolution, Container, ImportPreflight,
};
use crate::migrate::ensure_photo_supplement_schema;
use crate::photo_package::{
    analyze_img_json, canonical_photo_ext, encode_img_json, inspect_photo_package, is_lower_hex_64,
    magic_matches, parse_ascii_uint, probe_package_summary, stage_photo_package, strict_json,
    validate_entry_path, validate_photo_path, PhotoImportConflictRow, PhotoImportHooks,
    PhotoImportMode, PhotoImportOptions, PhotoImportProgress, SPACE_RESERVED_BYTES,
};
use crate::photo_sync::{
    current_generation_name, current_generation_state, ensure_current_photos_dir,
    lock_current_generation, place_staged_atomic, prune_import_orphans, stage_photo_from_reader,
    CurrentGenerationState, ImportOrphanProtection, PlaceOutcome, IMPORT_STAGING_DIR,
};
use crate::tabular_import::{
    cell, find_active_import_batch, sha256_hex, ImportReport, ERR_PREFIX_CSV, ERR_PREFIX_XLSX,
    MAX_DATA_ROWS,
};
use crate::tabular_v2::{validate_v2_header, LedgerVersion};
use crate::xlsx_import::parse_standard_xlsx_versioned;
use crate::StorageError;

/// 统一包错误前缀（桥接层按 `LEDGER_PKG_ERR:<code>` 映射稳定文案）。
pub const LEDGER_PKG_ERR_PREFIX: &str = "LEDGER_PKG_ERR:";

/// 58 个统一包稳定错误子码（不含前缀）。
pub const LEDGER_PACKAGE_ERROR_CODES: [&str; 58] = [
    // 容器/清单
    "invalid_zip",
    "encrypted_zip",
    "unsafe_path",
    "duplicate_entry",
    "file_too_large",
    "too_many_entries",
    "package_too_large",
    "compression_ratio",
    "missing_manifest",
    "invalid_manifest",
    "invalid_package_layout",
    "package_version_unsupported",
    "empty_package",
    "multiple_ledgers",
    // 图片/照片代
    "invalid_photos_header",
    "invalid_photos_row",
    "row_out_of_range",
    "invalid_order",
    "duplicate_mapping",
    "missing_photo",
    "orphan_photo",
    "hash_mismatch",
    "unsupported_photo_format",
    "too_many_photos",
    "photo_too_large",
    "photo_row_not_allowed",
    "invalid_current_generation",
    "current_generation_changed",
    "photo_storage_error",
    // 计划/TOCTOU
    "preflight_stale",
    "account_kind_unresolved",
    "blank_field_unresolved",
    "missing_item_unresolved",
    "missing_item_choice_invalid",
    "missing_item_ambiguous",
    "create_name_duplicate",
    "missing_item_conflict",
    "category_parent_unresolved",
    "too_many_missing_items",
    "skip_selection_invalid",
    "skip_line_not_invalid",
    "skip_group_incomplete",
    "too_many_invalid_rows",
    "no_valid_rows",
    // 补图/会话/IO
    "supplement_batch_not_found",
    "supplement_batch_modified",
    "supplement_target_has_photos",
    "insufficient_space",
    "canceled",
    "no_current_book",
    "book_not_found",
    "import_busy",
    "export_busy",
    "session_not_found",
    "export_limit_exceeded",
    "exported_at_mismatch",
    "export_write_error",
    "internal_error",
];

pub use crate::import_preflight::{
    BlankFieldItem, BlankFieldResolution as LedgerBlankFieldResolution,
};

const PHOTOS_HEADER: [&str; 4] = ["数据行号", "图片顺序", "图片路径", "SHA256"];
const MAX_PHOTO_BYTES: u64 = 8 * 1024 * 1024;
const MAX_PHOTOS: usize = 2_000;
const MAX_PHOTOS_TOTAL_BYTES: u64 = 128 * 1024 * 1024;
const MAX_ZIP_BYTES: u64 = 64 * 1024 * 1024;
const MAX_ZIP_ENTRIES: usize = 2_500;
const MAX_MANIFEST_BYTES: u64 = 1024 * 1024;
const MAX_PHOTOS_CSV_BYTES: u64 = 8 * 1024 * 1024;
const MAX_SKIP_ITEMS: usize = 5_000;
const MAX_LEDGER_BYTES: u64 = 64 * 1024 * 1024;
const RATIO_MIN_BYTES: u64 = 64 * 1024;
const RATIO_MAX: u64 = 100;
const MAX_PHOTO_PATH_CHARS: usize = 200;
const MAX_PHOTO_PATH_SEGMENTS: usize = 6;

/// 稳定错误构造：`LEDGER_PKG_ERR:<code>: <detail>`。
fn ledger_err(code: &str, detail: &str) -> StorageError {
    StorageError::Invalid(format!("{LEDGER_PKG_ERR_PREFIX}{code}: {detail}"))
}

/// 把历史图片包/照片落位错误映射为统一包稳定码。
fn map_photo_error(err: StorageError) -> StorageError {
    match err {
        StorageError::Invalid(msg) => {
            if let Some(rest) = msg.strip_prefix("PHOTO_PKG_ERR:") {
                let (code, detail) = match rest.split_once(':') {
                    Some((c, d)) => (c.trim(), d.trim()),
                    None => (rest.trim(), ""),
                };
                let mapped = match code {
                    "invalid_zip" => "invalid_zip",
                    "hash_mismatch" => "hash_mismatch",
                    "photo_too_large" => "photo_too_large",
                    "compression_ratio" => "compression_ratio",
                    "unsupported_photo_format" | "unsupported_format" => "unsupported_photo_format",
                    "photo_storage_error" => "photo_storage_error",
                    "insufficient_space" => "insufficient_space",
                    "canceled" => "canceled",
                    "current_generation_changed" => "current_generation_changed",
                    "invalid_current_generation" => "invalid_current_generation",
                    _ => "photo_storage_error",
                };
                ledger_err(
                    mapped,
                    if detail.is_empty() {
                        "照片处理失败"
                    } else {
                        detail
                    },
                )
            } else {
                ledger_err("photo_storage_error", &msg)
            }
        }
        StorageError::Io(_) | StorageError::Db(_) | StorageError::NotFound(..) => {
            ledger_err("photo_storage_error", "照片存储失败")
        }
        StorageError::PreviewChanged => ledger_err("photo_storage_error", "照片存储失败"),
    }
}

/// 统一包转换审计段（对应 `LedgerPackageConversionDto`）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LedgerPackageConversion {
    /// 转换工具版本（短串）。
    pub tool_version: String,
    /// 源数据类型标识。
    pub source_kind: String,
    /// 源文件 SHA-256（64 位小写 hex）。
    pub source_file_sha256: String,
    /// 转换阶段显式声明的缺失字段枚举。
    pub missing_fields_declared: Vec<String>,
    /// 仅确定性归一计数。
    pub inferred_count: i64,
    /// 被排除的源行数。
    pub excluded_rows_count: i64,
}

/// 账户初始化成员缺类型条目（`kind=import` 兼容模式）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LedgerPackageMissingAccountKind {
    /// 账户 CSV 行号。
    pub line: i64,
    /// 账户名称。
    pub name: String,
    /// 期初余额（分）。
    pub opening_balance_cents: i64,
    /// 是否计入净资产。
    pub include_in_net: bool,
}

/// 用户为缺类型账户行指定的 0..7 类型。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LedgerPackageAccountKindOverride {
    /// 账户名称。
    pub name: String,
    /// 账户类型 0..7。
    pub kind: i64,
}

/// 统一包预检结果（字段与 `LedgerPackagePreflightDto` 对齐）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LedgerPackagePreflight {
    /// 目标账本 id。
    pub book_id: i64,
    /// 目标账本名。
    pub book_name: String,
    /// `rstar-ledger-package-v1` 或历史 `photo-package-v1/v2`。
    pub package_format: String,
    /// 整个包文件字节 SHA-256（TOCTOU 绑定）。
    pub source_sha256: String,
    /// 是否含 `accounts.csv`。
    pub has_accounts: bool,
    /// 是否含 `ledger.csv`/`ledger.xlsx`。
    pub has_ledger: bool,
    /// 是否含随包图片。
    pub has_photos: bool,
    /// 账户成员预检（无账户成员为 None）。
    pub accounts: Option<AccountInitPreflight>,
    /// `kind=import` 缺类型账户待选择项。
    pub missing_account_kinds: Vec<LedgerPackageMissingAccountKind>,
    /// 账单成员预检（无账单成员为 None）。
    pub ledger: Option<ImportPreflight>,
    /// 仅日期行数（`kind=import` 兼容模式）。
    pub date_only_rows: i64,
    /// 缺大类/缺账户待确认项。
    pub blank_field_items: Vec<BlankFieldItem>,
    /// 随包图片总数。
    pub total_photos: i64,
    /// 随包图片原始字节合计。
    pub total_photo_uncompressed_bytes: i64,
    /// 导入所需空间（图片字节 + 40 MiB）。
    pub required_import_bytes: i64,
    /// 可补图的既有活跃批次 id（无则 0）。
    pub supplement_target_batch_id: i64,
    /// 目标批次明细行数。
    pub supplement_target_row_count: i64,
    /// 目标批次源文件名。
    pub supplement_target_file_name: String,
    /// 目标批次导入时间。
    pub supplement_target_imported_at_ms: i64,
    /// 目标批次已有有效图片引用的行数。
    pub conflict_rows: i64,
    /// 冲突行摘要（最多 200 条）。
    pub conflict_items: Vec<PhotoImportConflictRow>,
    /// 含损坏/非法引用的行数。
    pub invalid_img_rows: i64,
    /// 转换审计段（仅统一包 `kind=import` 可选）。
    pub conversion: Option<LedgerPackageConversion>,
}

/// 导入确认计划（字段与 `LedgerPackageImportPlanDto` 对齐）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LedgerPackageImportPlan {
    /// 预检时整个 ZIP 文件 SHA-256。
    pub expected_source_sha256: String,
    /// 新导入或补图。
    pub mode: PhotoImportMode,
    /// 重复指纹是否作为新批次导入。
    pub allow_duplicate: bool,
    /// 已有账户显式更新名单。
    pub update_existing_account_names: Vec<String>,
    /// 缺类型账户类型选择。
    pub account_kind_overrides: Vec<LedgerPackageAccountKindOverride>,
    /// Q2 缺项确认。
    pub item_resolutions: Vec<crate::import_preflight::ImportItemResolution>,
    /// 缺大类/缺账户确认。
    pub blank_field_resolutions: Vec<BlankFieldResolution>,
    /// 用户确认跳过的坏行（物理行号升序）。
    pub skipped_lines: Vec<i64>,
}

/// 导入参数。
#[derive(Debug, Clone)]
pub struct LedgerPackageImportOptions {
    /// 用户选择的包文件名（落库前清洗为 basename）。
    pub source_file_name: String,
    /// 照片根目录（与 CURRENT 同卷）。
    pub photo_root: PathBuf,
    /// 导入会话编号（staging 目录名）。
    pub session_id: i64,
    /// 当前 UTC 毫秒。
    pub now_ms: i64,
    /// 本地时区相对 UTC 偏移毫秒。
    pub utc_offset_ms: i64,
    /// 目标卷可用字节数。
    pub available_bytes: i64,
}

/// 导入进度快照。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct LedgerPackageImportProgress {
    /// 已处理图片数。
    pub processed_photos: i64,
    /// 随包图片总数。
    pub total_photos: i64,
    /// 已处理账单数据行数。
    pub processed_rows: i64,
    /// 账单数据行总数。
    pub total_rows: i64,
}

/// 导入回调。
#[derive(Default)]
pub struct LedgerPackageImportHooks<'a> {
    /// 返回 true 表示请求取消。
    pub is_canceled: Option<&'a (dyn Fn() -> bool + 'a)>,
    /// 进度回调。
    pub on_progress: Option<&'a dyn Fn(&LedgerPackageImportProgress)>,
    /// 每张新照片落位后的测试/观测回调（panic 时由 RAII 清理）。
    pub on_photo_placed: Option<&'a dyn Fn()>,
}

impl LedgerPackageImportHooks<'_> {
    fn canceled(&self) -> bool {
        self.is_canceled.is_some_and(|f| f())
    }

    fn progress(&self, progress: &LedgerPackageImportProgress) {
        if let Some(f) = self.on_progress {
            f(progress);
        }
    }

    fn photo_placed(&self) {
        if let Some(f) = self.on_photo_placed {
            f();
        }
    }
}

/// 导入结果（字段与 `LedgerPackageImportReportDto` 对齐）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LedgerPackageImportReport {
    /// 本次新建账户数（来自 accounts.csv）。
    pub accounts_created: i64,
    /// 本次显式更新账户数。
    pub accounts_updated: i64,
    /// 既有账户默认保持数。
    pub accounts_kept: i64,
    /// 账单导入报告（仅账户包或补图为 None）。
    pub ledger_report: Option<ImportReport>,
    /// 缺项确认新建账户数。
    pub created_accounts: i64,
    /// 缺项确认新建大类数。
    pub created_groups: i64,
    /// 缺项确认新建小类数。
    pub created_categories: i64,
    /// 缺项确认新建成员数。
    pub created_members: i64,
    /// 成功挂接的图片引用数。
    pub photos_linked: i64,
    /// 本次新写入唯一图片文件数。
    pub photos_written: i64,
    /// 复用既有唯一图片文件数。
    pub photos_reused: i64,
    /// 导入模式。
    pub mode: PhotoImportMode,
    /// 新导入 = imported；补图 = 被追加图片引用的明细行数。
    pub affected_rows: i64,
    /// 补图目标批次 id。
    pub supplemented_batch_id: i64,
    /// 补图操作 id。
    pub supplement_id: i64,
}

/// 统一包只读摘要（供调用方在预检前查看结构，不写文件/DB）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LedgerPackageInspection {
    /// `rstar-ledger-package-v1` 或历史 `photo-package-v1/v2`。
    pub package_format: String,
    /// 整个包文件 SHA-256。
    pub source_sha256: String,
    /// 是否含 `accounts.csv`。
    pub has_accounts: bool,
    /// 是否含 `ledger.csv`/`ledger.xlsx`。
    pub has_ledger: bool,
    /// 是否含随包图片。
    pub has_photos: bool,
    /// 账单标准版本（`standard-ledger-v1/v2`）。
    pub ledger_format: Option<String>,
    /// 实际账户数据行数。
    pub account_rows: i64,
    /// 实际账单业务数据行数。
    pub ledger_rows: i64,
    /// 随包图片条目数。
    pub photos_included: i64,
    /// 随包图片原始字节合计。
    pub photo_bytes: i64,
    /// 转换审计段。
    pub conversion: Option<LedgerPackageConversion>,
}

// ---------------------------------------------------------------------------
// ZIP 6 步基础：安全壳 + 分类
// ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
struct EntryMeta {
    name: String,
    is_dir: bool,
    size: u64,
    compressed_size: u64,
    symlink: bool,
}

struct ZipMeta {
    entries: Vec<EntryMeta>,
}

fn read_zip_meta(path: &Path) -> Result<ZipMeta, StorageError> {
    let meta =
        std::fs::metadata(path).map_err(|_| ledger_err("invalid_zip", "无法读取 ZIP 文件"))?;
    if !meta.is_file() {
        return Err(ledger_err("invalid_zip", "导入包不是普通文件"));
    }
    let file = File::open(path).map_err(|_| ledger_err("invalid_zip", "无法打开 ZIP 文件"))?;
    let mut archive = ZipArchive::new(BufReader::new(file))
        .map_err(|_| ledger_err("invalid_zip", "不是有效的 ZIP 文件"))?;
    let entry_count = archive.len();
    let mut entries = Vec::with_capacity(entry_count);
    for index in 0..entry_count {
        let entry = archive
            .by_index_raw(index)
            .map_err(|_| ledger_err("invalid_zip", "读取 ZIP 条目元数据失败"))?;
        if entry.encrypted() {
            return Err(ledger_err("encrypted_zip", "不支持加密 ZIP"));
        }
        let unix_mode = entry.unix_mode();
        let symlink = unix_mode.is_some_and(|mode| mode & 0o170000 == 0o120000);
        let name = entry.name().to_string();
        let is_dir = entry.is_dir() || name.ends_with('/');
        entries.push(EntryMeta {
            name,
            is_dir,
            size: entry.size(),
            compressed_size: entry.compressed_size(),
            symlink,
        });
    }
    if meta.len() > MAX_ZIP_BYTES {
        return Err(ledger_err("package_too_large", "ZIP 文件超过 64 MiB"));
    }
    if entries.len() > MAX_ZIP_ENTRIES {
        return Err(ledger_err("too_many_entries", "ZIP 条目数超过上限"));
    }
    for entry in &entries {
        if entry.symlink {
            return Err(ledger_err("unsafe_path", "ZIP 含符号链接条目"));
        }
        if !validate_entry_path(&entry.name) {
            return Err(ledger_err("unsafe_path", "ZIP 条目路径不安全"));
        }
        let trimmed = entry.name.trim_end_matches('/');
        if trimmed.starts_with("photos/") {
            if entry.is_dir {
                let segments: Vec<&str> = trimmed.split('/').collect();
                if trimmed.chars().count() > MAX_PHOTO_PATH_CHARS
                    || segments.len() > MAX_PHOTO_PATH_SEGMENTS
                {
                    return Err(ledger_err("unsafe_path", "photos/ 目录层级超限"));
                }
            } else if !validate_photo_path(&entry.name) {
                return Err(ledger_err("unsafe_path", "photos/ 下路径不安全"));
            }
        }
    }
    let mut seen_lower: HashMap<String, bool> = HashMap::new();
    let mut file_paths_lower: BTreeSet<String> = BTreeSet::new();
    let mut dir_paths_lower: BTreeSet<String> = BTreeSet::new();
    for entry in &entries {
        let trimmed = entry.name.trim_end_matches('/');
        let lower = trimmed.to_lowercase();
        if seen_lower.insert(lower.clone(), entry.is_dir).is_some() {
            return Err(ledger_err(
                "duplicate_entry",
                "ZIP 存在重复或大小写冲突条目",
            ));
        }
        if entry.is_dir {
            dir_paths_lower.insert(lower);
        } else {
            file_paths_lower.insert(lower);
        }
    }
    for dir_lower in &dir_paths_lower {
        if file_paths_lower.contains(dir_lower) {
            return Err(ledger_err("duplicate_entry", "ZIP 存在文件与目录路径冲突"));
        }
    }
    for file_lower in &file_paths_lower {
        let mut cursor = file_lower.as_str();
        while let Some((parent, _)) = cursor.rsplit_once('/') {
            if file_paths_lower.contains(parent) {
                return Err(ledger_err("duplicate_entry", "ZIP 存在文件与目录路径冲突"));
            }
            if seen_lower.get(parent).is_some_and(|is_dir| !*is_dir) {
                return Err(ledger_err("duplicate_entry", "ZIP 存在文件与目录路径冲突"));
            }
            cursor = parent;
        }
    }
    Ok(ZipMeta { entries })
}

fn read_entry_bytes<R: Read + std::io::Seek>(
    archive: &mut ZipArchive<R>,
    index: usize,
    declared_size: u64,
    limit: u64,
    limit_code: &str,
) -> Result<Vec<u8>, StorageError> {
    if declared_size > limit {
        return Err(ledger_err(limit_code, "条目超过大小上限"));
    }
    let mut entry = archive
        .by_index(index)
        .map_err(|_| ledger_err("invalid_zip", "无法读取 ZIP 条目"))?;
    let cap = usize::try_from(declared_size.min(262_144)).unwrap_or(0);
    let mut out = Vec::with_capacity(cap);
    let mut buf = [0u8; 64 * 1024];
    let mut total = 0u64;
    loop {
        let n = entry
            .read(&mut buf)
            .map_err(|_| ledger_err("invalid_zip", "解压 ZIP 条目失败"))?;
        if n == 0 {
            break;
        }
        total = total.saturating_add(n as u64);
        if total > limit {
            return Err(ledger_err(limit_code, "条目超过大小上限"));
        }
        out.extend_from_slice(&buf[..n]);
    }
    if total != declared_size {
        return Err(ledger_err("invalid_zip", "条目声明大小与实际字节不符"));
    }
    Ok(out)
}

/// 步骤 4 的无账本 `photos.csv` 检查：流式读取并在看到表头后第一条非空记录时
/// 立即返回，避免大文件先落到步骤 6 的大小上限。
#[derive(Default)]
struct PhotosCsvRecordScanner {
    started: bool,
    invalid: bool,
    in_quotes: bool,
    pending_quote: bool,
    field_started_quoted: bool,
    field_nonempty: bool,
    record_nonempty: bool,
    skip_lf: bool,
    nonblank_records: usize,
}

impl PhotosCsvRecordScanner {
    fn end_record(&mut self) -> bool {
        if self.record_nonempty {
            self.nonblank_records = self.nonblank_records.saturating_add(1);
        }
        self.record_nonempty = false;
        self.field_nonempty = false;
        self.field_started_quoted = false;
        self.nonblank_records >= 2
    }

    fn feed_outside(&mut self, ch: char) -> bool {
        if self.skip_lf {
            self.skip_lf = false;
            if ch == '\n' {
                return false;
            }
        }
        if self.in_quotes {
            if self.pending_quote {
                if ch == '"' {
                    self.pending_quote = false;
                    self.field_nonempty = true;
                    self.record_nonempty = true;
                    return false;
                }
                self.in_quotes = false;
                self.pending_quote = false;
            } else if ch == '"' {
                self.pending_quote = true;
                return false;
            } else {
                self.field_nonempty = true;
                self.record_nonempty = true;
                return false;
            }
        }
        if self.field_started_quoted && !matches!(ch, ',' | '\r' | '\n') {
            self.invalid = true;
            return false;
        }
        match ch {
            '"' => {
                if self.field_nonempty || self.field_started_quoted {
                    self.invalid = true;
                } else {
                    self.in_quotes = true;
                    self.pending_quote = false;
                    self.field_started_quoted = true;
                }
                false
            }
            ',' => {
                self.field_nonempty = false;
                self.field_started_quoted = false;
                false
            }
            '\r' => {
                self.skip_lf = true;
                self.field_nonempty = false;
                self.field_started_quoted = false;
                self.end_record()
            }
            '\n' => {
                self.field_nonempty = false;
                self.field_started_quoted = false;
                self.end_record()
            }
            _ => {
                self.field_nonempty = true;
                self.record_nonempty = true;
                false
            }
        }
    }

    fn feed(&mut self, chunk: &str) -> bool {
        if self.invalid {
            return false;
        }
        for ch in chunk.chars() {
            if !self.started {
                self.started = true;
                if ch == '\u{FEFF}' {
                    continue;
                }
            }
            if self.feed_outside(ch) {
                return true;
            }
            if self.invalid {
                return false;
            }
        }
        false
    }

    fn finish(mut self) -> bool {
        if self.invalid {
            return false;
        }
        if self.in_quotes && !self.pending_quote {
            return false;
        }
        if self.pending_quote {
            self.in_quotes = false;
            self.pending_quote = false;
        }
        if self.record_nonempty {
            self.nonblank_records = self.nonblank_records.saturating_add(1);
        }
        self.nonblank_records >= 2
    }
}

fn photos_csv_has_mapping(path: &Path, index: usize) -> Result<bool, StorageError> {
    let file = File::open(path).map_err(|_| ledger_err("invalid_zip", "无法打开 ZIP 文件"))?;
    let mut archive = ZipArchive::new(BufReader::new(file))
        .map_err(|_| ledger_err("invalid_zip", "不是有效的 ZIP 文件"))?;
    let mut entry = archive
        .by_index(index)
        .map_err(|_| ledger_err("invalid_zip", "无法读取 ZIP 条目"))?;
    let mut scanner = PhotosCsvRecordScanner::default();
    let mut chunk = [0u8; 64 * 1024];
    let mut scanned: u64 = 0;
    let mut carry: Vec<u8> = Vec::new();
    loop {
        let n = entry
            .read(&mut chunk)
            .map_err(|_| ledger_err("invalid_zip", "解压 ZIP 条目失败"))?;
        if n == 0 {
            break;
        }
        scanned = scanned.saturating_add(n as u64);
        if scanned > MAX_ZIP_BYTES {
            return Ok(false);
        }
        carry.extend_from_slice(&chunk[..n]);
        let mut offset = 0usize;
        while offset < carry.len() {
            match std::str::from_utf8(&carry[offset..]) {
                Ok(text) => {
                    if scanner.feed(text) {
                        return Ok(true);
                    }
                    offset = carry.len();
                }
                Err(err) => {
                    let valid_up_to = err.valid_up_to();
                    if valid_up_to > 0 {
                        let Ok(text) = std::str::from_utf8(&carry[offset..offset + valid_up_to])
                        else {
                            return Ok(false);
                        };
                        if scanner.feed(text) {
                            return Ok(true);
                        }
                        offset += valid_up_to;
                    }
                    if err.error_len().is_some() {
                        return Ok(false);
                    }
                    break;
                }
            }
            if scanner.invalid {
                return Ok(false);
            }
        }
        if offset > 0 {
            carry.drain(..offset);
        }
    }
    if !carry.is_empty() {
        return Ok(false);
    }
    Ok(scanner.finish())
}

fn read_manifest_bytes(path: &Path) -> Result<Vec<u8>, StorageError> {
    let meta = read_zip_meta(path)?;
    let Some(entry) = meta
        .entries
        .iter()
        .position(|e| !e.is_dir && e.name == "manifest.json")
    else {
        return Err(ledger_err("missing_manifest", "缺少 manifest.json"));
    };
    if meta.entries[entry].size > MAX_MANIFEST_BYTES {
        return Err(ledger_err("invalid_manifest", "manifest.json 超过 1 MiB"));
    }
    let file = File::open(path).map_err(|_| ledger_err("invalid_zip", "无法打开 ZIP 文件"))?;
    let mut archive = ZipArchive::new(BufReader::new(file))
        .map_err(|_| ledger_err("invalid_zip", "不是有效的 ZIP 文件"))?;
    read_entry_bytes(
        &mut archive,
        entry,
        meta.entries[entry].size,
        MAX_MANIFEST_BYTES,
        "invalid_manifest",
    )
}

fn parse_manifest_format(bytes: &[u8]) -> Result<strict_json::Value, StorageError> {
    let text = std::str::from_utf8(bytes)
        .map_err(|_| ledger_err("invalid_manifest", "manifest.json 须为 UTF-8"))?;
    let value = strict_json::parse(text)
        .ok_or_else(|| ledger_err("invalid_manifest", "manifest.json 不是严格 JSON"))?;
    let strict_json::Value::Obj(fields) = &value else {
        return Err(ledger_err("invalid_manifest", "manifest.json 顶层须为对象"));
    };
    let format = fields
        .iter()
        .find(|(key, _)| key == "format")
        .and_then(|(_, value)| match value {
            strict_json::Value::Str(s) => Some(s.as_str()),
            _ => None,
        })
        .ok_or_else(|| ledger_err("invalid_manifest", "manifest.json 缺少 format"))?;
    if format.starts_with("rstar-ledger-package-") && format != "rstar-ledger-package-v1" {
        return Err(ledger_err(
            "package_version_unsupported",
            "包格式版本不受支持",
        ));
    }
    if format != "rstar-ledger-package-v1" {
        return Err(ledger_err("invalid_manifest", "manifest.json format 非法"));
    }
    Ok(value)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum PackageClass {
    Unified,
    Legacy,
}

fn classify_package(path: &Path) -> Result<PackageClass, StorageError> {
    let meta = read_zip_meta(path)?;
    let has_manifest = meta
        .entries
        .iter()
        .any(|e| !e.is_dir && e.name == "manifest.json");
    if has_manifest {
        let bytes = read_manifest_bytes(path)?;
        let _ = parse_manifest_format(&bytes)?;
        return Ok(PackageClass::Unified);
    }
    let ledger_count = meta
        .entries
        .iter()
        .filter(|e| !e.is_dir && (e.name == "ledger.csv" || e.name == "ledger.xlsx"))
        .count();
    let has_photos_csv = meta
        .entries
        .iter()
        .any(|e| !e.is_dir && e.name == "photos.csv");
    if ledger_count == 1 && has_photos_csv {
        return Ok(PackageClass::Legacy);
    }
    Err(ledger_err("missing_manifest", "缺少 manifest.json"))
}

// ---------------------------------------------------------------------------
// manifest 严格 schema 校验
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ManifestLedgerFile {
    Csv,
    Xlsx,
}

#[derive(Debug, Clone, Copy)]
struct ManifestStats {
    account_rows: i64,
    ledger_rows: i64,
    photos_included: i64,
    photo_bytes: i64,
}

struct Manifest {
    kind_import: bool,
    accounts_declared: bool,
    ledger_file: Option<ManifestLedgerFile>,
    ledger_version: Option<LedgerVersion>,
    photos_declared: bool,
    stats: ManifestStats,
    conversion: Option<LedgerPackageConversion>,
}

fn manifest_err() -> StorageError {
    ledger_err("invalid_manifest", "manifest.json 不符合规范")
}

fn as_obj(value: &strict_json::Value) -> Option<&Vec<(String, strict_json::Value)>> {
    match value {
        strict_json::Value::Obj(fields) => Some(fields),
        _ => None,
    }
}

fn field<'a>(
    fields: &'a [(String, strict_json::Value)],
    key: &str,
) -> Option<&'a strict_json::Value> {
    fields
        .iter()
        .find(|(name, _)| name == key)
        .map(|(_, value)| value)
}

fn only_keys(fields: &[(String, strict_json::Value)], allowed: &[&str]) -> bool {
    fields
        .iter()
        .all(|(key, _)| allowed.contains(&key.as_str()))
}

fn require_key(fields: &[(String, strict_json::Value)], key: &str) -> Result<(), StorageError> {
    if field(fields, key).is_some() {
        Ok(())
    } else {
        Err(manifest_err())
    }
}

fn opt_str<'a>(
    fields: &'a [(String, strict_json::Value)],
    key: &str,
) -> Result<Option<&'a str>, StorageError> {
    match field(fields, key) {
        None => Ok(None),
        Some(strict_json::Value::Str(s)) => Ok(Some(s.as_str())),
        Some(_) => Err(manifest_err()),
    }
}

fn req_str<'a>(
    fields: &'a [(String, strict_json::Value)],
    key: &str,
) -> Result<&'a str, StorageError> {
    opt_str(fields, key)?.ok_or_else(manifest_err)
}

fn req_nonneg_int(fields: &[(String, strict_json::Value)], key: &str) -> Result<i64, StorageError> {
    match field(fields, key) {
        Some(strict_json::Value::Int(n)) if *n >= 0 => Ok(*n),
        _ => Err(manifest_err()),
    }
}

fn validate_short_text(text: &str, max_chars: usize) -> bool {
    !text.is_empty()
        && text.chars().count() <= max_chars
        && !text.chars().any(|c| (c as u32) <= 0x1F || c == '\u{7F}')
}

fn validate_conversion(
    value: &strict_json::Value,
) -> Result<LedgerPackageConversion, StorageError> {
    let fields = as_obj(value).ok_or_else(manifest_err)?;
    const KEYS: [&str; 6] = [
        "tool_version",
        "source_kind",
        "source_file_sha256",
        "missing_fields_declared",
        "inferred_count",
        "excluded_rows_count",
    ];
    if fields.len() != KEYS.len() || !only_keys(fields, &KEYS) {
        return Err(manifest_err());
    }
    for key in KEYS {
        require_key(fields, key)?;
    }
    let tool_version = req_str(fields, "tool_version")?;
    let source_kind = req_str(fields, "source_kind")?;
    let source_sha = req_str(fields, "source_file_sha256")?;
    if !validate_short_text(tool_version, 64)
        || !validate_short_text(source_kind, 64)
        || !is_lower_hex_64(source_sha)
    {
        return Err(manifest_err());
    }
    let Some(strict_json::Value::Arr(raw_fields)) = field(fields, "missing_fields_declared") else {
        return Err(manifest_err());
    };
    if raw_fields.len() > 32 {
        return Err(manifest_err());
    }
    let mut missing_fields_declared = Vec::with_capacity(raw_fields.len());
    let mut seen = HashSet::new();
    for item in raw_fields {
        let strict_json::Value::Str(s) = item else {
            return Err(manifest_err());
        };
        if !validate_short_text(s, 64) || !seen.insert(s.clone()) {
            return Err(manifest_err());
        }
        missing_fields_declared.push(s.clone());
    }
    let inferred_count = req_nonneg_int(fields, "inferred_count")?;
    let excluded_rows_count = req_nonneg_int(fields, "excluded_rows_count")?;
    Ok(LedgerPackageConversion {
        tool_version: tool_version.to_string(),
        source_kind: source_kind.to_string(),
        source_file_sha256: source_sha.to_string(),
        missing_fields_declared,
        inferred_count,
        excluded_rows_count,
    })
}

fn validate_export_audit(value: &strict_json::Value, ledger_rows: i64) -> Result<(), StorageError> {
    let fields = as_obj(value).ok_or_else(manifest_err)?;
    const KEYS: [&str; 5] = [
        "missing_count",
        "unsupported_count",
        "missing_photos",
        "unsupported_photos",
        "invalid_refs",
    ];
    if fields.len() != KEYS.len() || !only_keys(fields, &KEYS) {
        return Err(manifest_err());
    }
    for key in KEYS {
        require_key(fields, key)?;
    }
    let missing_count = req_nonneg_int(fields, "missing_count")?;
    let unsupported_count = req_nonneg_int(fields, "unsupported_count")?;
    let mut row_counts: BTreeMap<i64, usize> = BTreeMap::new();
    let mut whole_row_invalid: BTreeMap<i64, usize> = BTreeMap::new();
    let check_items = |name: &str,
                       allowed_reasons: &[&str],
                       row_counts: &mut BTreeMap<i64, usize>,
                       whole_row_invalid: &mut BTreeMap<i64, usize>|
     -> Result<usize, StorageError> {
        let Some(strict_json::Value::Arr(items)) = field(fields, name) else {
            return Err(manifest_err());
        };
        for item in items {
            let item_fields = as_obj(item).ok_or_else(manifest_err)?;
            const ITEM_KEYS: [&str; 7] = [
                "data_row",
                "source_order",
                "source_index",
                "detail_id",
                "source_batch_id",
                "key",
                "reason",
            ];
            if item_fields.len() != ITEM_KEYS.len() || !only_keys(item_fields, &ITEM_KEYS) {
                return Err(manifest_err());
            }
            for key in ITEM_KEYS {
                require_key(item_fields, key)?;
            }
            let data_row = match field(item_fields, "data_row") {
                Some(strict_json::Value::Int(n)) => *n,
                _ => return Err(manifest_err()),
            };
            if data_row < 1 || data_row > ledger_rows {
                return Err(manifest_err());
            }
            let source_order = match field(item_fields, "source_order") {
                Some(strict_json::Value::Int(n)) if *n >= 1 => Some(*n),
                Some(strict_json::Value::Null) => None,
                _ => return Err(manifest_err()),
            };
            let source_index = match field(item_fields, "source_index") {
                Some(strict_json::Value::Int(n)) if *n >= 0 => Some(*n),
                Some(strict_json::Value::Null) => None,
                _ => return Err(manifest_err()),
            };
            for optional_key in ["detail_id", "source_batch_id"] {
                match field(item_fields, optional_key) {
                    Some(strict_json::Value::Int(n)) if *n >= 0 => {}
                    Some(strict_json::Value::Int(_)) if optional_key == "detail_id" => {}
                    Some(strict_json::Value::Null) => {}
                    _ => return Err(manifest_err()),
                }
            }
            let key = match field(item_fields, "key") {
                Some(strict_json::Value::Str(s)) => s.as_str(),
                _ => return Err(manifest_err()),
            };
            let reason = match field(item_fields, "reason") {
                Some(strict_json::Value::Str(s)) => s.as_str(),
                _ => return Err(manifest_err()),
            };
            if !allowed_reasons.contains(&reason) {
                return Err(manifest_err());
            }
            if name == "invalid_refs" {
                if !key.is_empty() {
                    return Err(manifest_err());
                }
                if reason == "invalid_img_json"
                    && (source_order.is_some() || source_index.is_some())
                {
                    return Err(manifest_err());
                }
            } else if key.is_empty() || !crate::photo_package::is_valid_manifest_key(key) {
                return Err(manifest_err());
            }
            *row_counts.entry(data_row).or_insert(0) += 1;
            if name == "invalid_refs"
                && reason == "invalid_img_json"
                && source_order.is_none()
                && source_index.is_none()
            {
                *whole_row_invalid.entry(data_row).or_insert(0) += 1;
            }
        }
        Ok(items.len())
    };
    let missing_len = check_items(
        "missing_photos",
        &["missing_file"],
        &mut row_counts,
        &mut whole_row_invalid,
    )?;
    let unsupported_len = check_items(
        "unsupported_photos",
        &["unsupported_format", "photo_too_large", "read_error"],
        &mut row_counts,
        &mut whole_row_invalid,
    )?;
    let invalid_len = check_items(
        "invalid_refs",
        &["invalid_img_json", "read_error", "unsupported_format"],
        &mut row_counts,
        &mut whole_row_invalid,
    )?;
    if i64::try_from(missing_len).unwrap_or(i64::MAX) != missing_count
        || i64::try_from(unsupported_len).unwrap_or(i64::MAX) != unsupported_count
    {
        return Err(manifest_err());
    }
    if missing_len
        .saturating_add(unsupported_len)
        .saturating_add(invalid_len)
        > MAX_SKIP_ITEMS
    {
        return Err(manifest_err());
    }
    for (data_row, count) in whole_row_invalid {
        if count != 1 || row_counts.get(&data_row).copied().unwrap_or(0) != 1 {
            return Err(manifest_err());
        }
    }
    Ok(())
}

fn parse_manifest_structure(value: &strict_json::Value) -> Result<Manifest, StorageError> {
    let fields = as_obj(value).ok_or_else(manifest_err)?;
    let kind_str = req_str(fields, "kind")?;
    let kind_import = match kind_str {
        "import" => true,
        "export" => false,
        _ => return Err(manifest_err()),
    };
    let mut allowed = vec!["format", "kind", "created_at_ms", "contents", "stats"];
    if kind_import {
        allowed.push("conversion");
    } else {
        allowed.push("export_audit");
    }
    if !only_keys(fields, &allowed) {
        return Err(manifest_err());
    }
    require_key(fields, "format")?;
    require_key(fields, "kind")?;
    require_key(fields, "created_at_ms")?;
    require_key(fields, "contents")?;
    require_key(fields, "stats")?;
    if req_str(fields, "format")? != "rstar-ledger-package-v1" {
        return Err(manifest_err());
    }
    let _ = req_nonneg_int(fields, "created_at_ms")?;

    let contents_value = field(fields, "contents").ok_or_else(manifest_err)?;
    let contents = as_obj(contents_value).ok_or_else(manifest_err)?;
    if !only_keys(
        contents,
        &[
            "accounts_file",
            "accounts_format",
            "ledger_file",
            "ledger_format",
            "photos_manifest",
        ],
    ) {
        return Err(manifest_err());
    }
    let accounts_file = opt_str(contents, "accounts_file")?;
    let accounts_format = opt_str(contents, "accounts_format")?;
    let accounts_declared = match (accounts_file, accounts_format) {
        (None, None) => false,
        (Some("accounts.csv"), Some("rstar-account-init-v1")) => true,
        _ => return Err(manifest_err()),
    };
    let ledger_file_raw = opt_str(contents, "ledger_file")?;
    let ledger_format_raw = opt_str(contents, "ledger_format")?;
    let (ledger_file, ledger_version) = match (ledger_file_raw, ledger_format_raw) {
        (None, None) => (None, None),
        (Some(file), Some(fmt)) => {
            let ledger_file = match file {
                "ledger.csv" => ManifestLedgerFile::Csv,
                "ledger.xlsx" if kind_import => ManifestLedgerFile::Xlsx,
                _ => return Err(manifest_err()),
            };
            let version = match fmt {
                "standard-ledger-v1" => LedgerVersion::V1,
                "standard-ledger-v2" => LedgerVersion::V2,
                _ => return Err(manifest_err()),
            };
            (Some(ledger_file), Some(version))
        }
        _ => return Err(manifest_err()),
    };
    let photos_manifest = opt_str(contents, "photos_manifest")?;
    let photos_declared = match photos_manifest {
        None => false,
        Some("photos.csv") => true,
        _ => return Err(manifest_err()),
    };

    let stats_value = field(fields, "stats").ok_or_else(manifest_err)?;
    let stats_fields = as_obj(stats_value).ok_or_else(manifest_err)?;
    const STAT_KEYS: [&str; 4] = [
        "account_rows",
        "ledger_rows",
        "photos_included",
        "photo_bytes",
    ];
    if stats_fields.len() != STAT_KEYS.len() || !only_keys(stats_fields, &STAT_KEYS) {
        return Err(manifest_err());
    }
    for key in STAT_KEYS {
        require_key(stats_fields, key)?;
    }
    let stats = ManifestStats {
        account_rows: req_nonneg_int(stats_fields, "account_rows")?,
        ledger_rows: req_nonneg_int(stats_fields, "ledger_rows")?,
        photos_included: req_nonneg_int(stats_fields, "photos_included")?,
        photo_bytes: req_nonneg_int(stats_fields, "photo_bytes")?,
    };

    if kind_import {
        if field(fields, "export_audit").is_some() {
            return Err(manifest_err());
        }
        let conversion = match field(fields, "conversion") {
            None => None,
            Some(value) => Some(validate_conversion(value)?),
        };
        Ok(Manifest {
            kind_import,
            accounts_declared,
            ledger_file,
            ledger_version,
            photos_declared,
            stats,
            conversion,
        })
    } else {
        if field(fields, "conversion").is_some() {
            return Err(manifest_err());
        }
        let audit = field(fields, "export_audit").ok_or_else(manifest_err)?;
        validate_export_audit(audit, stats.ledger_rows)?;
        Ok(Manifest {
            kind_import,
            accounts_declared,
            ledger_file,
            ledger_version,
            photos_declared,
            stats,
            conversion: None,
        })
    }
}

// ---------------------------------------------------------------------------
// 统一包完整检验（步骤 3-6）
// ---------------------------------------------------------------------------

struct UnifiedLedgerPart {
    container: Container,
    version: LedgerVersion,
    bytes: Vec<u8>,
    sha256: String,
    ordinary_rows: Option<Vec<i64>>,
    data_rows: i64,
}

struct UnifiedInspection {
    source_sha256: String,
    kind_import: bool,
    accounts_bytes: Option<Vec<u8>>,
    accounts_sha256: String,
    account_rows: i64,
    ledger: Option<UnifiedLedgerPart>,
    photos: Vec<crate::photo_package::PackagePhotoRef>,
    total_photos: i64,
    total_photo_bytes: i64,
    conversion: Option<LedgerPackageConversion>,
}

type LedgerMemberRows = Vec<(i64, Vec<String>)>;

fn parse_ledger_member(
    container: Container,
    bytes: &[u8],
) -> Result<(LedgerVersion, LedgerMemberRows), StorageError> {
    match container {
        Container::Csv => {
            let text = std::str::from_utf8(bytes).map_err(|_| {
                StorageError::Invalid(format!(
                    "{ERR_PREFIX_CSV}invalid_utf8: CSV 文件须为 UTF-8 编码"
                ))
            })?;
            let (version, (header, rows)) = parse_standard_csv_versioned(text)?;
            match version {
                LedgerVersion::V1 => {
                    crate::tabular_import::validate_header(&header, ERR_PREFIX_CSV)?
                }
                LedgerVersion::V2 => validate_v2_header(&header, ERR_PREFIX_CSV)?,
            }
            Ok((version, rows))
        }
        Container::Xlsx => {
            let (version, (header, rows)) = parse_standard_xlsx_versioned(bytes)?;
            match version {
                LedgerVersion::V1 => {
                    crate::tabular_import::validate_header(&header, ERR_PREFIX_XLSX)?
                }
                LedgerVersion::V2 => validate_v2_header(&header, ERR_PREFIX_XLSX)?,
            }
            Ok((version, rows))
        }
    }
}

fn check_photo_ratio(size: u64, compressed_size: u64) -> Result<(), StorageError> {
    if size > 0 && compressed_size == 0 {
        return Err(ledger_err("compression_ratio", "图片条目压缩字节为 0"));
    }
    if size > RATIO_MIN_BYTES && size > compressed_size.saturating_mul(RATIO_MAX) {
        return Err(ledger_err("compression_ratio", "图片条目压缩比超过 100"));
    }
    Ok(())
}

fn sha256_file(path: &Path) -> Result<String, StorageError> {
    let bytes = std::fs::read(path).map_err(|_| ledger_err("invalid_zip", "无法读取 ZIP 文件"))?;
    Ok(sha256_hex(&bytes))
}

fn inspect_unified(
    path: &Path,
    hooks: &LedgerPackageImportHooks<'_>,
) -> Result<UnifiedInspection, StorageError> {
    let meta = read_zip_meta(path)?;
    let manifest_bytes = read_manifest_bytes(path)?;
    let manifest_value = parse_manifest_format(&manifest_bytes)?;

    // 步骤 3：顶层布局白名单。
    let mut has_accounts_file = false;
    let mut has_photos_csv = false;
    let mut ledger_entries: Vec<(ManifestLedgerFile, usize)> = Vec::new();
    let mut photo_file_entries: BTreeMap<String, usize> = BTreeMap::new();
    let mut photos_csv_index: Option<usize> = None;
    for (index, entry) in meta.entries.iter().enumerate() {
        let trimmed = entry.name.trim_end_matches('/');
        if let Some((first, _rest)) = trimmed.split_once('/') {
            if first != "photos" {
                return Err(ledger_err("invalid_package_layout", "包含未允许的嵌套路径"));
            }
            if !entry.is_dir {
                photo_file_entries.insert(entry.name.clone(), index);
            }
            continue;
        }
        match trimmed {
            "manifest.json" => {
                if entry.is_dir {
                    return Err(ledger_err(
                        "invalid_package_layout",
                        "manifest.json 必须是文件",
                    ));
                }
            }
            "accounts.csv" => {
                if entry.is_dir {
                    return Err(ledger_err(
                        "invalid_package_layout",
                        "accounts.csv 必须是文件",
                    ));
                }
                has_accounts_file = true;
            }
            "ledger.csv" => {
                if entry.is_dir {
                    return Err(ledger_err(
                        "invalid_package_layout",
                        "ledger.csv 必须是文件",
                    ));
                }
                ledger_entries.push((ManifestLedgerFile::Csv, index));
            }
            "ledger.xlsx" => {
                if entry.is_dir {
                    return Err(ledger_err(
                        "invalid_package_layout",
                        "ledger.xlsx 必须是文件",
                    ));
                }
                ledger_entries.push((ManifestLedgerFile::Xlsx, index));
            }
            "photos.csv" => {
                if entry.is_dir {
                    return Err(ledger_err(
                        "invalid_package_layout",
                        "photos.csv 必须是文件",
                    ));
                }
                has_photos_csv = true;
                photos_csv_index = Some(index);
            }
            "photos" => {
                if !entry.is_dir {
                    return Err(ledger_err("invalid_package_layout", "photos 必须是目录"));
                }
            }
            _ => {
                return Err(ledger_err("invalid_package_layout", "包含未允许的顶层条目"));
            }
        }
    }
    if ledger_entries.len() > 1 {
        return Err(ledger_err(
            "multiple_ledgers",
            "不能同时包含 ledger.csv 与 ledger.xlsx",
        ));
    }
    let actual_ledger = ledger_entries.first().copied();
    let manifest = parse_manifest_structure(&manifest_value)?;

    // 步骤 4：contents/stats/export_audit/conversion 与固定成员一致性。
    if manifest.accounts_declared != has_accounts_file {
        return Err(manifest_err());
    }
    let declared_ledger_kind = manifest.ledger_file;
    let actual_ledger_kind = actual_ledger.map(|(kind, _)| match kind {
        ManifestLedgerFile::Csv => ManifestLedgerFile::Csv,
        ManifestLedgerFile::Xlsx => ManifestLedgerFile::Xlsx,
    });
    if declared_ledger_kind != actual_ledger_kind {
        return Err(manifest_err());
    }
    if manifest.photos_declared != has_photos_csv {
        return Err(manifest_err());
    }
    if !photo_file_entries.is_empty() && !manifest.photos_declared {
        return Err(manifest_err());
    }
    let photo_entries_bytes: u64 = photo_file_entries.values().fold(0u64, |total, index| {
        total.saturating_add(meta.entries[*index].size)
    });
    if i64::try_from(photo_entries_bytes).unwrap_or(i64::MAX) != manifest.stats.photo_bytes {
        return Err(manifest_err());
    }
    if !has_photos_csv
        && (manifest.stats.photos_included != 0
            || manifest.stats.photo_bytes != 0
            || !photo_file_entries.is_empty())
    {
        return Err(manifest_err());
    }
    if actual_ledger.is_none() && has_photos_csv {
        let index = photos_csv_index.ok_or_else(manifest_err)?;
        if photos_csv_has_mapping(path, index)? {
            return Err(manifest_err());
        }
    }

    // 步骤 5：非空检查。
    if (!manifest.accounts_declared && manifest.ledger_file.is_none())
        || manifest
            .stats
            .account_rows
            .saturating_add(manifest.stats.ledger_rows)
            == 0
    {
        return Err(ledger_err("empty_package", "包内没有可导入的账户或账单"));
    }

    // 步骤 6：成员解析与照片对账。
    let file = File::open(path).map_err(|_| ledger_err("invalid_zip", "无法打开 ZIP 文件"))?;
    let mut archive = ZipArchive::new(BufReader::new(file))
        .map_err(|_| ledger_err("invalid_zip", "不是有效的 ZIP 文件"))?;

    let mut accounts_bytes: Option<Vec<u8>> = None;
    let mut accounts_sha256 = String::new();
    let mut account_rows = 0i64;
    if has_accounts_file {
        let index = meta
            .entries
            .iter()
            .position(|e| !e.is_dir && e.name == "accounts.csv")
            .ok_or_else(manifest_err)?;
        let declared = meta.entries[index].size;
        let bytes = read_entry_bytes(
            &mut archive,
            index,
            declared,
            MAX_LEDGER_BYTES,
            "file_too_large",
        )?;
        let rows = parse_source_rows(&bytes)?;
        if i64::try_from(rows.len()).unwrap_or(i64::MAX) != manifest.stats.account_rows {
            return Err(manifest_err());
        }
        account_rows = i64::try_from(rows.len()).unwrap_or(i64::MAX);
        accounts_sha256 = sha256_hex(&bytes);
        accounts_bytes = Some(bytes);
    } else if manifest.stats.account_rows != 0 {
        return Err(manifest_err());
    }

    let mut ledger_part: Option<UnifiedLedgerPart> = None;
    if let Some((ledger_kind, ledger_index)) = actual_ledger {
        let declared = meta.entries[ledger_index].size;
        let bytes = read_entry_bytes(
            &mut archive,
            ledger_index,
            declared,
            MAX_LEDGER_BYTES,
            "file_too_large",
        )?;
        let container = match ledger_kind {
            ManifestLedgerFile::Csv => Container::Csv,
            ManifestLedgerFile::Xlsx => Container::Xlsx,
        };
        let (version, rows) = parse_ledger_member(container, &bytes)?;
        if manifest.ledger_version != Some(version) {
            return Err(manifest_err());
        }
        if i64::try_from(rows.len()).unwrap_or(i64::MAX) != manifest.stats.ledger_rows {
            return Err(manifest_err());
        }
        if rows.len() > MAX_DATA_ROWS {
            let prefix = match container {
                Container::Csv => ERR_PREFIX_CSV,
                Container::Xlsx => ERR_PREFIX_XLSX,
            };
            return Err(StorageError::Invalid(format!(
                "{prefix}too_many_rows: 标准账单数据行超过上限"
            )));
        }
        let ordinary_rows = match version {
            LedgerVersion::V1 => None,
            LedgerVersion::V2 => {
                let mut out = Vec::new();
                for (idx, (_line, cells)) in rows.iter().enumerate() {
                    if cell(cells, 18).trim() == "普通" {
                        out.push(i64::try_from(idx + 1).unwrap_or(i64::MAX));
                    }
                }
                Some(out)
            }
        };
        let sha256 = sha256_hex(&bytes);
        let data_rows = i64::try_from(rows.len()).unwrap_or(i64::MAX);
        ledger_part = Some(UnifiedLedgerPart {
            container,
            version,
            bytes,
            sha256,
            ordinary_rows,
            data_rows,
        });
    } else if manifest.stats.ledger_rows != 0 {
        return Err(manifest_err());
    }
    let ledger_rows = ledger_part.as_ref().map_or(0, |part| part.data_rows);
    let ordinary_set: Option<BTreeSet<i64>> = ledger_part.as_ref().and_then(|part| {
        if part.version == LedgerVersion::V2 {
            part.ordinary_rows
                .as_ref()
                .map(|rows| rows.iter().copied().collect())
        } else {
            None
        }
    });

    struct RawMapping {
        data_row: i64,
        order: i64,
        zip_path: String,
        sha256: String,
    }
    let mut mappings: Vec<RawMapping> = Vec::new();
    if let Some(index) = photos_csv_index {
        let declared = meta.entries[index].size;
        let bytes = read_entry_bytes(
            &mut archive,
            index,
            declared,
            MAX_PHOTOS_CSV_BYTES,
            "file_too_large",
        )?;
        let text = std::str::from_utf8(&bytes)
            .map_err(|_| ledger_err("invalid_photos_header", "photos.csv 须为 UTF-8"))?;
        let records = parse_csv_records_raw(text)
            .map_err(|_| ledger_err("invalid_photos_row", "photos.csv 记录格式非法"))?;
        let mut records_iter = records
            .into_iter()
            .filter(|(_, fields)| !fields.iter().all(|field| field.is_empty()));
        let Some((_, header_fields)) = records_iter.next() else {
            return Err(ledger_err("invalid_photos_header", "photos.csv 缺少表头"));
        };
        if header_fields.len() != PHOTOS_HEADER.len()
            || header_fields
                .iter()
                .zip(PHOTOS_HEADER.iter())
                .any(|(got, expected)| got != expected)
        {
            return Err(ledger_err(
                "invalid_photos_header",
                "photos.csv 表头必须精确为 4 列",
            ));
        }
        // 先整文件完成表头/行语法校验，避免后续语义错误抢先于更晚的坏行。
        for (_, fields) in records_iter {
            if fields.len() != 4 {
                return Err(ledger_err(
                    "invalid_photos_row",
                    "photos.csv 每行必须恰好 4 列",
                ));
            }
            let data_row: i64 = parse_ascii_uint(&fields[0])
                .ok_or_else(|| ledger_err("invalid_photos_row", "数据行号不是整数"))?;
            let order: i64 = parse_ascii_uint(&fields[1])
                .ok_or_else(|| ledger_err("invalid_photos_row", "图片顺序不是整数"))?;
            mappings.push(RawMapping {
                data_row,
                order,
                zip_path: fields[2].clone(),
                sha256: fields[3].clone(),
            });
            if hooks.canceled() {
                return Err(ledger_err("canceled", "导入已取消"));
            }
        }
        for mapping in &mappings {
            if mapping.data_row < 1 || mapping.data_row > ledger_rows {
                return Err(ledger_err("row_out_of_range", "photos.csv 数据行号越界"));
            }
        }
        if let Some(ordinary) = ordinary_set.as_ref() {
            for mapping in &mappings {
                if !ordinary.contains(&mapping.data_row) {
                    return Err(ledger_err(
                        "photo_row_not_allowed",
                        "photos.csv 映射到退款子单/退款差额行",
                    ));
                }
            }
        }
        for mapping in &mappings {
            if mapping.order < 1 {
                return Err(ledger_err("invalid_order", "图片顺序必须从 1 开始"));
            }
        }
        let mut unique_orders_by_row: BTreeMap<i64, BTreeSet<i64>> = BTreeMap::new();
        for mapping in &mappings {
            unique_orders_by_row
                .entry(mapping.data_row)
                .or_default()
                .insert(mapping.order);
        }
        for orders in unique_orders_by_row.values() {
            if orders
                .iter()
                .enumerate()
                .any(|(idx, order)| *order != i64::try_from(idx + 1).unwrap_or(i64::MAX))
            {
                return Err(ledger_err(
                    "invalid_order",
                    "同一行图片顺序必须从 1 连续递增",
                ));
            }
        }
        let mut seen_pairs: BTreeSet<(i64, i64)> = BTreeSet::new();
        let mut seen_paths_lower: BTreeSet<String> = BTreeSet::new();
        for mapping in &mappings {
            if !seen_pairs.insert((mapping.data_row, mapping.order)) {
                return Err(ledger_err(
                    "duplicate_mapping",
                    "photos.csv 存在重复 (数据行号, 图片顺序)",
                ));
            }
            if !seen_paths_lower.insert(mapping.zip_path.to_lowercase()) {
                return Err(ledger_err(
                    "duplicate_mapping",
                    "photos.csv 重复引用同一图片路径",
                ));
            }
        }
        for mapping in &mappings {
            if !validate_photo_path(&mapping.zip_path) {
                return Err(ledger_err("unsafe_path", "photos.csv 图片路径不安全"));
            }
        }
        if mappings.len() > MAX_PHOTOS {
            return Err(ledger_err("too_many_photos", "随包图片数超过 2000"));
        }
    }
    if i64::try_from(mappings.len()).unwrap_or(i64::MAX) != manifest.stats.photos_included {
        return Err(manifest_err());
    }
    for mapping in &mappings {
        if !photo_file_entries.contains_key(&mapping.zip_path) {
            return Err(ledger_err("missing_photo", "photos.csv 引用的图片不存在"));
        }
    }
    let referenced_lower: BTreeSet<String> = mappings
        .iter()
        .map(|mapping| mapping.zip_path.to_lowercase())
        .collect();
    for existing in photo_file_entries.keys() {
        if !referenced_lower.contains(&existing.to_lowercase()) {
            return Err(ledger_err(
                "orphan_photo",
                "photos/ 下存在未被清单引用的文件",
            ));
        }
    }
    let total_mapping_bytes: u64 = mappings
        .iter()
        .filter_map(|mapping| photo_file_entries.get(&mapping.zip_path))
        .fold(0u64, |total, index| {
            total.saturating_add(meta.entries[*index].size)
        });
    if i64::try_from(total_mapping_bytes).unwrap_or(i64::MAX) != manifest.stats.photo_bytes {
        return Err(manifest_err());
    }
    if total_mapping_bytes > MAX_PHOTOS_TOTAL_BYTES {
        return Err(ledger_err(
            "package_too_large",
            "图片解压总字节超过 128 MiB",
        ));
    }
    mappings.sort_by_key(|mapping| (mapping.data_row, mapping.order));
    let total_photos = i64::try_from(mappings.len()).unwrap_or(i64::MAX);
    let mut photos: Vec<crate::photo_package::PackagePhotoRef> = Vec::with_capacity(mappings.len());
    for mapping in mappings {
        if hooks.canceled() {
            return Err(ledger_err("canceled", "导入已取消"));
        }
        let Some(&entry_index) = photo_file_entries.get(&mapping.zip_path) else {
            return Err(ledger_err("missing_photo", "photos.csv 引用的图片不存在"));
        };
        let entry = &meta.entries[entry_index];
        check_photo_ratio(entry.size, entry.compressed_size)?;
        if entry.size > MAX_PHOTO_BYTES {
            return Err(ledger_err("photo_too_large", "单张图片超过 8 MiB"));
        }
        let ext = canonical_photo_ext(&mapping.zip_path)
            .ok_or_else(|| ledger_err("unsupported_photo_format", "仅接受 JPEG/PNG/WebP"))?;
        let bytes = read_entry_bytes(
            &mut archive,
            entry_index,
            entry.size,
            MAX_PHOTO_BYTES,
            "invalid_zip",
        )?;
        if !magic_matches(ext, &bytes) {
            return Err(ledger_err(
                "unsupported_photo_format",
                "图片格式不受支持或与扩展名不符",
            ));
        }
        if !is_lower_hex_64(&mapping.sha256) {
            return Err(ledger_err(
                "hash_mismatch",
                "SHA256 必须是 64 位小写十六进制",
            ));
        }
        if sha256_hex(&bytes) != mapping.sha256 {
            return Err(ledger_err("hash_mismatch", "图片 SHA-256 不匹配"));
        }
        photos.push(crate::photo_package::PackagePhotoRef {
            data_row: mapping.data_row,
            order: mapping.order,
            zip_path: mapping.zip_path,
            sha256: mapping.sha256,
            ext: ext.to_string(),
            size: entry.size,
        });
    }
    let source_sha256 = sha256_file(path)?;
    Ok(UnifiedInspection {
        source_sha256,
        kind_import: manifest.kind_import,
        accounts_bytes,
        accounts_sha256,
        account_rows,
        ledger: ledger_part,
        photos,
        total_photos,
        total_photo_bytes: i64::try_from(total_mapping_bytes).unwrap_or(i64::MAX),
        conversion: manifest.conversion,
    })
}

/// 校验全部通过并确认当前照片代合法后，再把已校验图片写入 staging。
fn stage_inspection_photos(
    path: &Path,
    inspection: &UnifiedInspection,
    staging_dir: &Path,
    hooks: &LedgerPackageImportHooks<'_>,
) -> Result<(), StorageError> {
    if inspection.photos.is_empty() {
        return Ok(());
    }
    let file = File::open(path).map_err(|_| ledger_err("invalid_zip", "无法打开 ZIP 文件"))?;
    let mut archive = ZipArchive::new(BufReader::new(file))
        .map_err(|_| ledger_err("invalid_zip", "不是有效的 ZIP 文件"))?;
    let total_rows = inspection.ledger.as_ref().map_or(0, |part| part.data_rows);
    for (processed_index, photo) in inspection.photos.iter().enumerate() {
        if hooks.canceled() {
            return Err(ledger_err("canceled", "导入已取消"));
        }
        let mut entry = archive
            .by_name(&photo.zip_path)
            .map_err(|_| ledger_err("invalid_zip", "无法读取 ZIP 条目"))?;
        let staged = stage_photo_from_reader(
            staging_dir,
            &photo.sha256,
            &photo.ext,
            &mut entry,
            photo.size,
        )
        .map_err(map_photo_error)?;
        let _ = staged;
        hooks.progress(&LedgerPackageImportProgress {
            processed_photos: i64::try_from(processed_index + 1).unwrap_or(i64::MAX),
            total_photos: inspection.total_photos,
            processed_rows: photo.data_row,
            total_rows,
        });
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// 只读预检
// ---------------------------------------------------------------------------

fn preflight_from_plan(
    plan: crate::import_preflight::ImportPreflightPlan,
) -> crate::import_preflight::ImportPreflight {
    crate::import_preflight::ImportPreflight {
        book_id: plan.book_id,
        book_name: plan.book_name,
        format_version: plan.format_version,
        source_sha256: plan.source_sha256,
        total: plan.total,
        valid_rows: plan.valid_rows,
        needs_mapping_rows: plan.needs_mapping_rows,
        invalid_rows: plan.invalid_rows,
        groups: plan.groups,
        duplicate_batch_id: plan.duplicate_batch_id,
        issues: plan.issues,
        issues_truncated: plan.issues_truncated,
        missing_items: plan.missing_items,
        missing_items_truncated: plan.missing_items_truncated,
    }
}

fn book_name_or_err(conn: &Connection, book_id: i64) -> Result<String, StorageError> {
    let name: Option<String> = conn
        .query_row(
            "SELECT name FROM books WHERE id = ?1 AND deleted = 0",
            [book_id],
            |row| row.get(0),
        )
        .optional()?;
    name.ok_or_else(|| ledger_err("book_not_found", "账本不存在或已删除"))
}

#[derive(Default)]
struct SupplementProbe {
    batch_id: i64,
    row_count: i64,
    file_name: String,
    imported_at_ms: i64,
    conflict_rows: i64,
    conflict_items: Vec<PhotoImportConflictRow>,
    invalid_img_rows: i64,
}

fn probe_supplement(
    conn: &Connection,
    book_id: i64,
    ledger_sha256: &str,
    ordinary_rows: Option<&[i64]>,
) -> Result<SupplementProbe, StorageError> {
    let fp_key = crate::tabular_import::fingerprint_key(book_id, ledger_sha256);
    let Some(batch_id) = find_active_import_batch(conn, book_id, &fp_key)? else {
        return Ok(SupplementProbe::default());
    };
    let batch_info: Option<(String, i64)> = conn
        .query_row(
            "SELECT file_name, created_ms FROM import_batches
             WHERE id = ?1 AND book_id = ?2 AND deleted = 0 AND status = 1",
            rusqlite::params![batch_id, book_id],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .optional()?;
    let Some((file_name, created_ms)) = batch_info else {
        return Ok(SupplementProbe::default());
    };
    let details = crate::photo_package::load_batch_details(conn, book_id, batch_id)?;
    let row_count = i64::try_from(details.len()).unwrap_or(i64::MAX);
    let mut conflict_rows = 0i64;
    let mut conflict_items = Vec::new();
    let mut invalid_img_rows = 0i64;
    let mut handle_conflict = |data_row: i64, img_json: Option<&str>| {
        let analysis = analyze_img_json(img_json);
        if analysis.valid_count > 0 {
            conflict_rows += 1;
            if conflict_items.len() < 200 {
                conflict_items.push(PhotoImportConflictRow {
                    data_row,
                    existing_photo_count: analysis.valid_count,
                });
            }
        }
        if analysis.invalid {
            invalid_img_rows += 1;
        }
    };
    match ordinary_rows {
        Some(ordinary) => {
            for (index, data_row) in ordinary.iter().enumerate() {
                let Some((_, img_json, _)) = details.get(index) else {
                    break;
                };
                handle_conflict(*data_row, img_json.as_deref());
            }
        }
        None => {
            for (index, (_, img_json, _)) in details.iter().enumerate() {
                let data_row = i64::try_from(index + 1).unwrap_or(i64::MAX);
                handle_conflict(data_row, img_json.as_deref());
            }
        }
    }
    Ok(SupplementProbe {
        batch_id,
        row_count,
        file_name,
        imported_at_ms: created_ms,
        conflict_rows,
        conflict_items,
        invalid_img_rows,
    })
}

/// 只读预检统一包或历史图片包（不写文件/DB）。
pub fn ledger_package_preflight(
    conn: &Connection,
    book_id: i64,
    package_path: &Path,
    now_ms: i64,
    utc_offset_ms: i64,
) -> Result<LedgerPackagePreflight, StorageError> {
    let book_name = book_name_or_err(conn, book_id)?;
    let class = classify_package(package_path)?;
    match class {
        PackageClass::Legacy => {
            let inspection = inspect_photo_package(package_path)?;
            let source_sha256 = sha256_file(package_path)?;
            let container = match inspection.ledger_kind {
                crate::photo_package::PhotoLedgerKind::Csv => Container::Csv,
                crate::photo_package::PhotoLedgerKind::Xlsx => Container::Xlsx,
            };
            let file_name = crate::photo_package::sanitize_source_file_name(
                package_path
                    .file_name()
                    .map(|name| name.to_string_lossy())
                    .as_deref()
                    .unwrap_or(""),
            );
            let ledger_pre = unified_preflight_bytes(
                conn,
                book_id,
                container,
                &file_name,
                inspection.ledger_bytes(),
                now_ms,
                utc_offset_ms,
                false,
                &[],
            )?;
            let probe = probe_package_summary(conn, book_id, &inspection)?;
            let total_photo_bytes = inspection.total_photo_bytes;
            let package_format = match inspection.ledger_version {
                LedgerVersion::V1 => "photo-package-v1",
                LedgerVersion::V2 => "photo-package-v2",
            };
            Ok(LedgerPackagePreflight {
                book_id,
                book_name,
                package_format: package_format.to_string(),
                source_sha256,
                has_accounts: false,
                has_ledger: true,
                has_photos: inspection.total_photos > 0,
                accounts: None,
                missing_account_kinds: Vec::new(),
                ledger: Some(preflight_from_plan(ledger_pre.plan)),
                date_only_rows: ledger_pre.date_only_rows,
                blank_field_items: Vec::new(),
                total_photos: inspection.total_photos,
                total_photo_uncompressed_bytes: total_photo_bytes,
                required_import_bytes: total_photo_bytes.saturating_add(SPACE_RESERVED_BYTES),
                supplement_target_batch_id: probe.supplement_target_batch_id,
                supplement_target_row_count: probe.supplement_target_row_count,
                supplement_target_file_name: probe.supplement_target_file_name,
                supplement_target_imported_at_ms: probe.supplement_target_imported_at_ms,
                conflict_rows: probe.conflict_rows,
                conflict_items: probe.conflict_items,
                invalid_img_rows: probe.invalid_img_rows,
                conversion: None,
            })
        }
        PackageClass::Unified => {
            let hooks = LedgerPackageImportHooks::default();
            let inspection = inspect_unified(package_path, &hooks)?;
            let compat = inspection.kind_import;
            let (accounts, missing_account_kinds, virtual_accounts) =
                if let Some(accounts_bytes) = &inspection.accounts_bytes {
                    let (pre, missing) =
                        account_init_preflight_bytes(conn, book_id, accounts_bytes, compat)?;
                    let virtual_accounts: Vec<String> = pre
                        .items
                        .iter()
                        .filter(|item| item.action == AccountInitAction::Create)
                        .map(|item| item.name.clone())
                        .collect();
                    let missing_dto: Vec<LedgerPackageMissingAccountKind> =
                        missing.iter().map(missing_account_kind_to_dto).collect();
                    (Some(pre), missing_dto, virtual_accounts)
                } else {
                    (None, Vec::new(), Vec::new())
                };
            let file_name = crate::photo_package::sanitize_source_file_name(
                package_path
                    .file_name()
                    .map(|name| name.to_string_lossy())
                    .as_deref()
                    .unwrap_or(""),
            );
            let (ledger, date_only_rows, blank_field_items) = if let Some(part) = &inspection.ledger
            {
                let pre = unified_preflight_bytes(
                    conn,
                    book_id,
                    part.container,
                    &file_name,
                    &part.bytes,
                    now_ms,
                    utc_offset_ms,
                    compat,
                    &virtual_accounts,
                )?;
                let date_only_rows = pre.date_only_rows;
                let blank_field_items = pre.blank_field_items;
                (
                    Some(preflight_from_plan(pre.plan)),
                    date_only_rows,
                    blank_field_items,
                )
            } else {
                (None, 0, Vec::new())
            };
            let probe = if let Some(part) = &inspection.ledger {
                probe_supplement(conn, book_id, &part.sha256, part.ordinary_rows.as_deref())?
            } else {
                SupplementProbe::default()
            };
            let total_photo_bytes = inspection.total_photo_bytes;
            Ok(LedgerPackagePreflight {
                book_id,
                book_name,
                package_format: "rstar-ledger-package-v1".to_string(),
                source_sha256: inspection.source_sha256,
                has_accounts: inspection.accounts_bytes.is_some(),
                has_ledger: inspection.ledger.is_some(),
                has_photos: inspection.total_photos > 0,
                accounts,
                missing_account_kinds,
                ledger,
                date_only_rows,
                blank_field_items,
                total_photos: inspection.total_photos,
                total_photo_uncompressed_bytes: total_photo_bytes,
                required_import_bytes: total_photo_bytes.saturating_add(SPACE_RESERVED_BYTES),
                supplement_target_batch_id: probe.batch_id,
                supplement_target_row_count: probe.row_count,
                supplement_target_file_name: probe.file_name,
                supplement_target_imported_at_ms: probe.imported_at_ms,
                conflict_rows: probe.conflict_rows,
                conflict_items: probe.conflict_items,
                invalid_img_rows: probe.invalid_img_rows,
                conversion: inspection.conversion,
            })
        }
    }
}

fn missing_account_kind_to_dto(item: &MissingAccountKind) -> LedgerPackageMissingAccountKind {
    LedgerPackageMissingAccountKind {
        line: item.line,
        name: item.name.clone(),
        opening_balance_cents: item.opening_balance_cents,
        include_in_net: item.include_in_net,
    }
}

/// 只读查看包摘要（不写文件/DB；仍会做完整安全与成员校验）。
pub fn inspect_ledger_package(path: &Path) -> Result<LedgerPackageInspection, StorageError> {
    match classify_package(path)? {
        PackageClass::Legacy => {
            let inspection = inspect_photo_package(path)?;
            let version = match inspection.ledger_version {
                LedgerVersion::V1 => "standard-ledger-v1",
                LedgerVersion::V2 => "standard-ledger-v2",
            };
            Ok(LedgerPackageInspection {
                package_format: match inspection.ledger_version {
                    LedgerVersion::V1 => "photo-package-v1",
                    LedgerVersion::V2 => "photo-package-v2",
                }
                .to_string(),
                source_sha256: sha256_file(path)?,
                has_accounts: false,
                has_ledger: true,
                has_photos: inspection.total_photos > 0,
                ledger_format: Some(version.to_string()),
                account_rows: 0,
                ledger_rows: inspection.ledger_rows,
                photos_included: inspection.total_photos,
                photo_bytes: inspection.total_photo_bytes,
                conversion: None,
            })
        }
        PackageClass::Unified => {
            let hooks = LedgerPackageImportHooks::default();
            let inspection = inspect_unified(path, &hooks)?;
            let ledger_format = inspection.ledger.as_ref().map(|part| match part.version {
                LedgerVersion::V1 => "standard-ledger-v1",
                LedgerVersion::V2 => "standard-ledger-v2",
            });
            let ledger_rows = inspection.ledger.as_ref().map_or(0, |part| part.data_rows);
            Ok(LedgerPackageInspection {
                package_format: "rstar-ledger-package-v1".to_string(),
                source_sha256: inspection.source_sha256,
                has_accounts: inspection.accounts_bytes.is_some(),
                has_ledger: inspection.ledger.is_some(),
                has_photos: inspection.total_photos > 0,
                ledger_format: ledger_format.map(str::to_string),
                account_rows: inspection.account_rows,
                ledger_rows,
                photos_included: inspection.total_photos,
                photo_bytes: inspection.total_photo_bytes,
                conversion: inspection.conversion,
            })
        }
    }
}

// ---------------------------------------------------------------------------
// 锁外 staging
// ---------------------------------------------------------------------------

struct UnifiedStaged {
    package_path: PathBuf,
    inspection: UnifiedInspection,
    staging_dir: PathBuf,
    generation_snapshot: Option<String>,
    session_id: i64,
    defused: bool,
}

impl Drop for UnifiedStaged {
    fn drop(&mut self) {
        if !self.defused {
            let _ = std::fs::remove_dir_all(&self.staging_dir);
        }
    }
}

enum StagedLedgerKind {
    Unified(UnifiedStaged),
    Legacy {
        photo: crate::photo_package::StagedPhotoPackage,
        package_path: PathBuf,
        source_sha256: String,
    },
}

/// 锁外 staging 完成后的待落位包；未进入 apply 即析构时自动清理 staging。
pub struct StagedLedgerPackage {
    kind: Option<StagedLedgerKind>,
}

/// 锁外校验并写 staging（不触碰 DB/写门）。
pub fn stage_ledger_package(
    package_path: &Path,
    opts: &LedgerPackageImportOptions,
    hooks: &LedgerPackageImportHooks<'_>,
) -> Result<StagedLedgerPackage, StorageError> {
    if opts.session_id <= 0 {
        return Err(ledger_err("session_not_found", "导入会话编号非法"));
    }
    let class = classify_package(package_path)?;
    match class {
        PackageClass::Legacy => {
            let source_sha256 = sha256_file(package_path)?;
            let photo_opts = PhotoImportOptions {
                source_file_name: opts.source_file_name.clone(),
                photo_root: opts.photo_root.clone(),
                session_id: opts.session_id,
                now_ms: opts.now_ms,
                utc_offset_ms: opts.utc_offset_ms,
                allow_duplicate: false,
                mode: PhotoImportMode::New,
                available_bytes: opts.available_bytes,
            };
            let canceled = || hooks.canceled();
            let on_progress = |progress: &PhotoImportProgress| {
                hooks.progress(&LedgerPackageImportProgress {
                    processed_photos: progress.processed_photos,
                    total_photos: progress.total_photos,
                    processed_rows: progress.processed_rows,
                    total_rows: progress.total_rows,
                });
            };
            let photo_hooks = PhotoImportHooks {
                is_canceled: Some(&canceled),
                on_progress: Some(&on_progress),
            };
            let photo = stage_photo_package(package_path, &photo_opts, &photo_hooks)?;
            Ok(StagedLedgerPackage {
                kind: Some(StagedLedgerKind::Legacy {
                    photo,
                    package_path: package_path.to_path_buf(),
                    source_sha256,
                }),
            })
        }
        PackageClass::Unified => {
            let staging_dir = opts
                .photo_root
                .join(IMPORT_STAGING_DIR)
                .join(opts.session_id.to_string());
            let inspection = inspect_unified(package_path, hooks)?;
            let generation_snapshot = match current_generation_state(&opts.photo_root) {
                CurrentGenerationState::Valid(name) => Some(name),
                CurrentGenerationState::Missing | CurrentGenerationState::Empty => None,
                CurrentGenerationState::Invalid => {
                    return Err(ledger_err(
                        "invalid_current_generation",
                        "CURRENT 照片代名非法",
                    ));
                }
            };
            let required = inspection
                .total_photo_bytes
                .saturating_add(SPACE_RESERVED_BYTES);
            if opts.available_bytes < required {
                return Err(ledger_err("insufficient_space", "可用空间不足"));
            }
            if staging_dir.exists() {
                std::fs::remove_dir_all(&staging_dir)
                    .map_err(|_| ledger_err("photo_storage_error", "清理旧 staging 目录失败"))?;
            }
            if let Err(err) =
                stage_inspection_photos(package_path, &inspection, &staging_dir, hooks)
            {
                let _ = std::fs::remove_dir_all(&staging_dir);
                return Err(err);
            }
            Ok(StagedLedgerPackage {
                kind: Some(StagedLedgerKind::Unified(UnifiedStaged {
                    package_path: package_path.to_path_buf(),
                    inspection,
                    staging_dir,
                    generation_snapshot,
                    session_id: opts.session_id,
                    defused: false,
                })),
            })
        }
    }
}

// ---------------------------------------------------------------------------
// 事务内落位与提交
// ---------------------------------------------------------------------------

struct PlacedFilesGuard {
    paths: Vec<PathBuf>,
    armed: bool,
}

impl PlacedFilesGuard {
    fn new() -> Self {
        Self {
            paths: Vec::new(),
            armed: true,
        }
    }

    fn track(&mut self, path: PathBuf) {
        self.paths.push(path);
    }

    fn disarm(&mut self) {
        self.armed = false;
    }
}

impl Drop for PlacedFilesGuard {
    fn drop(&mut self) {
        if self.armed {
            for path in &self.paths {
                let _ = std::fs::remove_file(path);
            }
        }
    }
}

fn unique_photo_files(photos: &[crate::photo_package::PackagePhotoRef]) -> Vec<(String, String)> {
    let mut seen: BTreeSet<(String, String)> = BTreeSet::new();
    let mut out = Vec::new();
    for photo in photos {
        let key = (photo.sha256.clone(), photo.ext.clone());
        if seen.insert(key.clone()) {
            out.push(key);
        }
    }
    out
}

fn place_photos_for_files(
    staging_dir: &Path,
    final_dir: &Path,
    files: &[(String, String)],
    hooks: &LedgerPackageImportHooks<'_>,
    placed: &mut PlacedFilesGuard,
    photos_written: &mut i64,
    photos_reused: &mut i64,
) -> Result<(), StorageError> {
    for (sha, ext) in files {
        if hooks.canceled() {
            return Err(ledger_err("canceled", "导入已取消"));
        }
        let final_name = format!("import_{sha}.{ext}");
        let staged_path = staging_dir.join(format!("{sha}.{ext}"));
        match place_staged_atomic(&staged_path, sha, final_dir, &final_name)
            .map_err(map_photo_error)?
        {
            PlaceOutcome::New => {
                *photos_written += 1;
                placed.track(final_dir.join(&final_name));
            }
            PlaceOutcome::Reused => {
                *photos_reused += 1;
            }
        }
        hooks.photo_placed();
    }
    Ok(())
}

/// 最终短临界区入口：调用方必须已持 `CONN` 与写门（单次短事务）。
pub fn apply_staged_ledger_package(
    conn: &Connection,
    book_id: i64,
    opts: &LedgerPackageImportOptions,
    plan: &LedgerPackageImportPlan,
    mut staged: StagedLedgerPackage,
    hooks: &LedgerPackageImportHooks<'_>,
) -> Result<LedgerPackageImportReport, StorageError> {
    let kind = staged
        .kind
        .take()
        .ok_or_else(|| ledger_err("internal_error", "导入会话已被使用"))?;
    match kind {
        StagedLedgerKind::Legacy {
            photo,
            package_path,
            source_sha256,
        } => {
            let current_sha = sha256_file(&package_path)?;
            if current_sha != plan.expected_source_sha256 || current_sha != source_sha256 {
                return Err(ledger_err(
                    "preflight_stale",
                    "包文件已变化，请重新预检后再提交",
                ));
            }
            let photo_opts = PhotoImportOptions {
                source_file_name: opts.source_file_name.clone(),
                photo_root: opts.photo_root.clone(),
                session_id: opts.session_id,
                now_ms: opts.now_ms,
                utc_offset_ms: opts.utc_offset_ms,
                allow_duplicate: plan.allow_duplicate,
                mode: plan.mode,
                available_bytes: opts.available_bytes,
            };
            let canceled = || hooks.canceled();
            let on_progress = |progress: &PhotoImportProgress| {
                hooks.progress(&LedgerPackageImportProgress {
                    processed_photos: progress.processed_photos,
                    total_photos: progress.total_photos,
                    processed_rows: progress.processed_rows,
                    total_rows: progress.total_rows,
                });
            };
            let photo_hooks = PhotoImportHooks {
                is_canceled: Some(&canceled),
                on_progress: Some(&on_progress),
            };
            let report = crate::photo_package::apply_staged_photo_package(
                conn,
                book_id,
                &photo_opts,
                photo,
                &photo_hooks,
            )?;
            let ledger_report = match plan.mode {
                PhotoImportMode::New => Some(ImportReport {
                    total: report.total,
                    imported: report.imported,
                    skipped: report.skipped,
                    batch_id: report.batch_id,
                    issues: report.issues,
                }),
                PhotoImportMode::SupplementExisting => None,
            };
            Ok(LedgerPackageImportReport {
                accounts_created: 0,
                accounts_updated: 0,
                accounts_kept: 0,
                ledger_report,
                created_accounts: 0,
                created_groups: 0,
                created_categories: 0,
                created_members: 0,
                photos_linked: report.photos_linked,
                photos_written: report.photos_written,
                photos_reused: report.photos_reused,
                mode: report.mode,
                affected_rows: report.affected_rows,
                supplemented_batch_id: report.supplemented_batch_id,
                supplement_id: report.supplement_id,
            })
        }
        StagedLedgerKind::Unified(mut unified) => {
            let result = apply_unified_staged(conn, book_id, opts, plan, &mut unified, hooks);
            if result.is_ok() {
                let _ = std::fs::remove_dir_all(&unified.staging_dir);
                unified.defused = true;
            }
            result
        }
    }
}

fn apply_unified_staged(
    conn: &Connection,
    book_id: i64,
    opts: &LedgerPackageImportOptions,
    plan: &LedgerPackageImportPlan,
    unified: &mut UnifiedStaged,
    hooks: &LedgerPackageImportHooks<'_>,
) -> Result<LedgerPackageImportReport, StorageError> {
    let inspection = &unified.inspection;
    let book = book_name_or_err(conn, book_id)?;
    let _ = book;
    let current_sha = sha256_file(&unified.package_path)?;
    if current_sha != plan.expected_source_sha256 || current_sha != inspection.source_sha256 {
        return Err(ledger_err(
            "preflight_stale",
            "包文件已变化，请重新预检后再提交",
        ));
    }
    if hooks.canceled() {
        return Err(ledger_err("canceled", "导入已取消"));
    }
    let source_name = crate::photo_package::sanitize_source_file_name(&opts.source_file_name);
    if plan.mode == PhotoImportMode::SupplementExisting {
        return apply_supplement_in_tx(conn, book_id, opts, unified, &source_name, hooks);
    }

    let compat = inspection.kind_import;
    let mut account_created = 0i64;
    let mut account_updated = 0i64;
    let mut account_kept = 0i64;
    let mut account_overrides: Vec<(String, i64)> = Vec::new();
    if let Some(accounts_bytes) = &inspection.accounts_bytes {
        let (pre, missing_kinds) =
            account_init_preflight_bytes(conn, book_id, accounts_bytes, compat)?;
        if pre.invalid_rows > 0 {
            let code = pre
                .issues
                .first()
                .map(|issue| issue.code.clone())
                .unwrap_or_else(|| "invalid_header".to_string());
            return Err(StorageError::Invalid(format!(
                "{ERR_PREFIX_CSV}{code}: 账户初始化包存在无效行"
            )));
        }
        let mut seen = HashSet::new();
        let mut override_map: HashMap<String, i64> = HashMap::new();
        for item in &plan.account_kind_overrides {
            let name = item.name.trim().to_string();
            if name.is_empty() || !(0..=7).contains(&item.kind) || !seen.insert(name.clone()) {
                return Err(ledger_err(
                    "missing_item_choice_invalid",
                    "账户类型选择非法或重复",
                ));
            }
            override_map.insert(name.clone(), item.kind);
            account_overrides.push((name, item.kind));
        }
        for missing in &missing_kinds {
            let covered = override_map
                .get(missing.name.trim())
                .is_some_and(|kind| (0..=7).contains(kind));
            if !covered {
                return Err(ledger_err(
                    "account_kind_unresolved",
                    "存在未指定类型的账户行",
                ));
            }
        }
    }

    let mut keys_by_data_row: HashMap<i64, Vec<String>> = HashMap::new();
    for photo in &inspection.photos {
        keys_by_data_row
            .entry(photo.data_row)
            .or_default()
            .push(format!(
                "book_{book_id}/import_{}.{}",
                photo.sha256, photo.ext
            ));
    }

    let tx = conn.unchecked_transaction()?;
    if let Some(accounts_bytes) = &inspection.accounts_bytes {
        let account_report = account_init_commit_bytes(
            &tx,
            book_id,
            accounts_bytes,
            &inspection.accounts_sha256,
            &plan.update_existing_account_names,
            compat,
            &account_overrides,
        )?;
        if account_report.invalid_rows > 0 {
            let code = account_report
                .issues
                .first()
                .map(|issue| issue.code.clone())
                .unwrap_or_else(|| "invalid_header".to_string());
            return Err(StorageError::Invalid(format!(
                "{ERR_PREFIX_CSV}{code}: 账户初始化包存在无效行"
            )));
        }
        account_created = account_report.created;
        account_updated = account_report.updated;
        account_kept = account_report.kept;
    }
    ensure_photo_supplement_schema(&tx)?;

    let mut photos_written = 0i64;
    let mut photos_reused = 0i64;
    let mut photos_linked = 0i64;
    let mut newly_placed = PlacedFilesGuard::new();
    let mut photos_dir: Option<PathBuf> = None;
    if !inspection.photos.is_empty() {
        if let Some(pinned) = &unified.generation_snapshot {
            match current_generation_state(&opts.photo_root) {
                CurrentGenerationState::Valid(current) if current == *pinned => {}
                _ => {
                    return Err(ledger_err(
                        "current_generation_changed",
                        "当前照片代在导入期间发生变化",
                    ));
                }
            }
        }
        let resolved = match ensure_current_photos_dir(&opts.photo_root, opts.now_ms) {
            Ok(dir) => dir,
            Err(StorageError::Invalid(msg)) if msg.contains("照片代名非法") => {
                return Err(ledger_err(
                    "invalid_current_generation",
                    "CURRENT 照片代名非法",
                ));
            }
            Err(_) => {
                return Err(ledger_err("photo_storage_error", "准备当前照片代失败"));
            }
        };
        let resolved_generation = resolved
            .parent()
            .and_then(|gen_dir| gen_dir.file_name())
            .map(|name| name.to_string_lossy().into_owned());
        if let Some(pinned) = &unified.generation_snapshot {
            if resolved_generation.as_deref() != Some(pinned.as_str()) {
                return Err(ledger_err(
                    "current_generation_changed",
                    "当前照片代在导入期间发生变化",
                ));
            }
        }
        let protection = ImportOrphanProtection {
            active_created_keys: BTreeSet::new(),
            active_staging_sessions: [unified.session_id].into_iter().collect(),
        };
        let _ = prune_import_orphans(&tx, &opts.photo_root, book_id, opts.now_ms, &protection)
            .map_err(map_photo_error)?;
        photos_dir = Some(resolved);
    }
    let generation_lock: Option<std::sync::MutexGuard<'static, ()>> = if photos_dir.is_some() {
        let guard = lock_current_generation();
        if let Some(dir) = &photos_dir {
            let expected = dir
                .parent()
                .and_then(|gen| gen.file_name())
                .map(|name| name.to_string_lossy().into_owned());
            if current_generation_name(&opts.photo_root) != expected {
                return Err(ledger_err(
                    "current_generation_changed",
                    "当前照片代在导入期间发生变化",
                ));
            }
        }
        Some(guard)
    } else {
        None
    };

    let ledger_report: Option<ImportReport>;
    let mut created_accounts = 0i64;
    let mut created_groups = 0i64;
    let mut created_categories = 0i64;
    let mut created_members = 0i64;
    let mut affected_rows = 0i64;
    if let Some(ledger) = &inspection.ledger {
        let staging_dir = unified.staging_dir.clone();
        let photo_root = photos_dir.clone();
        let hooks_ref = hooks;
        let mut before_write = |_tx_inner: &Connection, imported_rows: &[i64]| {
            let imported_set: HashSet<i64> = imported_rows.iter().copied().collect();
            let mut linked = 0i64;
            let mut needed: BTreeSet<(String, String)> = BTreeSet::new();
            for photo in &inspection.photos {
                if !imported_set.contains(&photo.data_row) {
                    continue;
                }
                linked += 1;
                needed.insert((photo.sha256.clone(), photo.ext.clone()));
            }
            photos_linked = linked;
            let needed_files: Vec<(String, String)> = needed.into_iter().collect();
            if !needed_files.is_empty() {
                let Some(dir) = photo_root.as_ref() else {
                    return Err(ledger_err("photo_storage_error", "照片代未准备"));
                };
                let final_dir = dir.join(format!("book_{book_id}"));
                place_photos_for_files(
                    &staging_dir,
                    &final_dir,
                    &needed_files,
                    hooks_ref,
                    &mut newly_placed,
                    &mut photos_written,
                    &mut photos_reused,
                )?;
            }
            Ok(())
        };
        let outcome = commit_unified_in_tx(
            &tx,
            book_id,
            ledger.container,
            &source_name,
            &ledger.bytes,
            opts.now_ms,
            opts.utc_offset_ms,
            plan.allow_duplicate,
            &ledger.sha256,
            compat,
            &plan.item_resolutions,
            &plan.blank_field_resolutions,
            &plan.skipped_lines,
            &keys_by_data_row,
            &mut before_write,
        )?;
        if outcome.report.total > 0 && outcome.report.batch_id == 0 && outcome.report.imported == 0
        {
            // 未确认跳过全部坏行：保持既有整单拒绝语义，回滚账户写入。
            drop(newly_placed);
            drop(generation_lock);
            drop(tx);
            return Ok(LedgerPackageImportReport {
                accounts_created: 0,
                accounts_updated: 0,
                accounts_kept: 0,
                ledger_report: Some(outcome.report),
                created_accounts: 0,
                created_groups: 0,
                created_categories: 0,
                created_members: 0,
                photos_linked: 0,
                photos_written: 0,
                photos_reused: 0,
                mode: PhotoImportMode::New,
                affected_rows: 0,
                supplemented_batch_id: 0,
                supplement_id: 0,
            });
        }
        ledger_report = Some(outcome.report);
        created_accounts = outcome.created_accounts;
        created_groups = outcome.created_groups;
        created_categories = outcome.created_categories;
        created_members = outcome.created_members;
        affected_rows = ledger_report.as_ref().map_or(0, |report| report.imported);
    } else {
        // 仅账户包：不写批次/指纹，不生成批次撤销入口。
        ledger_report = None;
    }
    if hooks.canceled() {
        return Err(ledger_err("canceled", "导入已取消"));
    }
    tx.commit()?;
    drop(generation_lock);
    newly_placed.disarm();
    Ok(LedgerPackageImportReport {
        accounts_created: account_created,
        accounts_updated: account_updated,
        accounts_kept: account_kept,
        ledger_report,
        created_accounts,
        created_groups,
        created_categories,
        created_members,
        photos_linked,
        photos_written,
        photos_reused,
        mode: PhotoImportMode::New,
        affected_rows,
        supplemented_batch_id: 0,
        supplement_id: 0,
    })
}

fn check_supplement_target_modified(
    tx: &Connection,
    book_id: i64,
    details: &[(i64, Option<String>, bool)],
) -> Result<(), StorageError> {
    if details.iter().any(|(_, _, deleted)| *deleted) {
        return Err(ledger_err(
            "supplement_batch_modified",
            "既有批次明细被软删/移入回收站",
        ));
    }
    let detail_ids: Vec<i64> = details.iter().map(|(id, _, _)| *id).collect();
    let mut modified = false;
    for id in &detail_ids {
        let row: Option<(Option<i64>, Option<i64>)> = tx
            .query_row(
                "SELECT split_parent_id, merged_into_id FROM details
                 WHERE id = ?1 AND book_id = ?2",
                rusqlite::params![id, book_id],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .optional()?;
        match row {
            Some((split, merged)) if split.is_none() && merged.is_none() => {}
            _ => {
                modified = true;
                break;
            }
        }
    }
    if !modified {
        let mut stmt = tx
            .prepare("SELECT 1 FROM details WHERE book_id = ?1 AND split_parent_id = ?2 LIMIT 1")?;
        for id in &detail_ids {
            let exists: Option<i64> = stmt
                .query_row(rusqlite::params![book_id, id], |row| row.get(0))
                .optional()?;
            if exists.is_some() {
                modified = true;
                break;
            }
        }
    }
    if !modified {
        let mut stmt =
            tx.prepare("SELECT 1 FROM details WHERE book_id = ?1 AND merged_into_id = ?2 LIMIT 1")?;
        for id in &detail_ids {
            let exists: Option<i64> = stmt
                .query_row(rusqlite::params![book_id, id], |row| row.get(0))
                .optional()?;
            if exists.is_some() {
                modified = true;
                break;
            }
        }
    }
    if modified {
        return Err(ledger_err(
            "supplement_batch_modified",
            "既有批次明细已被拆分/合并",
        ));
    }
    Ok(())
}

fn apply_supplement_in_tx(
    conn: &Connection,
    book_id: i64,
    opts: &LedgerPackageImportOptions,
    unified: &mut UnifiedStaged,
    source_name: &str,
    hooks: &LedgerPackageImportHooks<'_>,
) -> Result<LedgerPackageImportReport, StorageError> {
    let inspection = &unified.inspection;
    let Some(ledger) = &inspection.ledger else {
        return Err(ledger_err(
            "supplement_batch_not_found",
            "包内没有账单成员，无法补图",
        ));
    };
    let tx = conn.unchecked_transaction()?;
    ensure_photo_supplement_schema(&tx)?;
    let fp_key = crate::tabular_import::fingerprint_key(book_id, &ledger.sha256);
    let Some(batch_id) = find_active_import_batch(&tx, book_id, &fp_key)? else {
        return Err(ledger_err(
            "supplement_batch_not_found",
            "没有来源指纹一致的活跃既有批次",
        ));
    };
    let imported: i64 = tx
        .query_row(
            "SELECT imported FROM import_batches
             WHERE id = ?1 AND book_id = ?2 AND deleted = 0 AND status = 1",
            rusqlite::params![batch_id, book_id],
            |row| row.get(0),
        )
        .optional()?
        .ok_or_else(|| ledger_err("supplement_batch_not_found", "既有批次不存在或已撤销"))?;
    let details = crate::photo_package::load_batch_details(&tx, book_id, batch_id)?;
    if i64::try_from(details.len()).unwrap_or(i64::MAX) != imported
        || details.len() != usize::try_from(ledger.data_rows).unwrap_or(usize::MAX)
    {
        return Err(ledger_err(
            "supplement_batch_modified",
            "既有批次明细数与原导入不一致",
        ));
    }
    check_supplement_target_modified(&tx, book_id, &details)?;

    let ordinary_rows: Vec<i64> = match ledger.version {
        LedgerVersion::V1 => (1..=ledger.data_rows).collect(),
        LedgerVersion::V2 => ledger.ordinary_rows.clone().unwrap_or_default(),
    };
    let target_len = match ledger.version {
        LedgerVersion::V1 => details.len(),
        LedgerVersion::V2 => ordinary_rows.len().min(details.len()),
    };
    let target_details = &details[..target_len];
    for (_, img_json, _) in target_details {
        let analysis = analyze_img_json(img_json.as_deref());
        if analysis.valid_count > 0 || analysis.invalid {
            return Err(ledger_err(
                "supplement_target_has_photos",
                "目标批次已有图片或图片记录异常，不能补图",
            ));
        }
    }
    let mut keys_by_data_row: HashMap<i64, Vec<String>> = HashMap::new();
    for photo in &inspection.photos {
        keys_by_data_row
            .entry(photo.data_row)
            .or_default()
            .push(format!(
                "book_{book_id}/import_{}.{}",
                photo.sha256, photo.ext
            ));
    }
    let mut updates: Vec<(i64, String, Vec<String>)> = Vec::new();
    for (index, (detail_id, _old, _)) in target_details.iter().enumerate() {
        let data_row = match ledger.version {
            LedgerVersion::V1 => i64::try_from(index + 1).unwrap_or(i64::MAX),
            LedgerVersion::V2 => ordinary_rows[index],
        };
        let Some(keys) = keys_by_data_row.get(&data_row) else {
            continue;
        };
        if keys.is_empty() {
            continue;
        }
        let Some(new_json) = encode_img_json(keys) else {
            continue;
        };
        updates.push((*detail_id, new_json, keys.clone()));
    }
    let affected_rows = i64::try_from(updates.len()).unwrap_or(i64::MAX);
    let photos_linked: i64 = updates
        .iter()
        .map(|(_, _, keys)| i64::try_from(keys.len()).unwrap_or(i64::MAX))
        .sum();
    let unique_files = unique_photo_files(&inspection.photos);

    let mut newly_placed = PlacedFilesGuard::new();
    let mut photos_written = 0i64;
    let mut photos_reused = 0i64;
    let generation_lock: Option<std::sync::MutexGuard<'static, ()>> = if !unique_files.is_empty() {
        if let Some(pinned) = &unified.generation_snapshot {
            match current_generation_state(&opts.photo_root) {
                CurrentGenerationState::Valid(current) if current == *pinned => {}
                _ => {
                    return Err(ledger_err(
                        "current_generation_changed",
                        "当前照片代在导入期间发生变化",
                    ));
                }
            }
        }
        let resolved = match ensure_current_photos_dir(&opts.photo_root, opts.now_ms) {
            Ok(dir) => dir,
            Err(StorageError::Invalid(msg)) if msg.contains("照片代名非法") => {
                return Err(ledger_err(
                    "invalid_current_generation",
                    "CURRENT 照片代名非法",
                ));
            }
            Err(_) => {
                return Err(ledger_err("photo_storage_error", "准备当前照片代失败"));
            }
        };
        let resolved_generation = resolved
            .parent()
            .and_then(|gen_dir| gen_dir.file_name())
            .map(|name| name.to_string_lossy().into_owned());
        if let Some(pinned) = &unified.generation_snapshot {
            if resolved_generation.as_deref() != Some(pinned.as_str()) {
                return Err(ledger_err(
                    "current_generation_changed",
                    "当前照片代在导入期间发生变化",
                ));
            }
        }
        let protection = ImportOrphanProtection {
            active_created_keys: BTreeSet::new(),
            active_staging_sessions: [unified.session_id].into_iter().collect(),
        };
        let _ = prune_import_orphans(&tx, &opts.photo_root, book_id, opts.now_ms, &protection)
            .map_err(map_photo_error)?;
        let guard = lock_current_generation();
        if current_generation_name(&opts.photo_root) != resolved_generation {
            return Err(ledger_err(
                "current_generation_changed",
                "当前照片代在导入期间发生变化",
            ));
        }
        let final_dir = resolved.join(format!("book_{book_id}"));
        place_photos_for_files(
            &unified.staging_dir,
            &final_dir,
            &unique_files,
            hooks,
            &mut newly_placed,
            &mut photos_written,
            &mut photos_reused,
        )?;
        Some(guard)
    } else {
        None
    };
    if hooks.canceled() {
        return Err(ledger_err("canceled", "导入已取消"));
    }
    tx.execute(
        "INSERT INTO photo_supplement_ops
            (batch_id, book_id, created_at_ms, affected_rows, source_file_name, undone_at_ms)
         VALUES (?1, ?2, ?3, ?4, ?5, NULL)",
        rusqlite::params![batch_id, book_id, opts.now_ms, affected_rows, source_name],
    )?;
    let supplement_id = tx.last_insert_rowid();
    for (detail_id, new_json, keys) in &updates {
        tx.execute(
            "UPDATE details SET img_json = ?1 WHERE id = ?2 AND book_id = ?3",
            rusqlite::params![new_json, detail_id, book_id],
        )?;
        for key in keys {
            tx.execute(
                "INSERT OR IGNORE INTO photo_supplement_items
                    (supplement_id, detail_id, photo_key) VALUES (?1, ?2, ?3)",
                rusqlite::params![supplement_id, detail_id, key],
            )?;
        }
    }
    tx.commit()?;
    drop(generation_lock);
    newly_placed.disarm();
    Ok(LedgerPackageImportReport {
        accounts_created: 0,
        accounts_updated: 0,
        accounts_kept: 0,
        ledger_report: None,
        created_accounts: 0,
        created_groups: 0,
        created_categories: 0,
        created_members: 0,
        photos_linked,
        photos_written,
        photos_reused,
        mode: PhotoImportMode::SupplementExisting,
        affected_rows,
        supplemented_batch_id: batch_id,
        supplement_id,
    })
}
