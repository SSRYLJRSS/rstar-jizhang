//! `photo-package-v1` 导入引擎（仅导入；ADR-0092 / docs/import/photo-package-v1.md）。
//!
//! 分层：
//! 1. 锁外阶段（不接触 DB/写门）：[`stage_photo_package`] 流式校验 ZIP 安全/限额/
//!    路径/清单/SHA-256/魔数，并把图片写入 `<photo_root>/.import-staging/<session>/`；
//!    [`probe_photo_package`] 只读校验并汇总补图冲突，不写任何文件。
//! 2. 最终短临界区（调用方已持 `CONN` + 写门，且只调用一次 gate）：
//!    [`apply_staged_photo_package`] 复用 [`crate::tabular_import::prepare_commit`] 一次，
//!    核对 `CURRENT` 代数，取照片代写锁后原子落位并在同一短事务提交；
//!    失败回滚并删除本次落位的新文件与 staging。
//! 3. 补图审计/撤销：[`list_photo_supplements`]（只读）、[`undo_photo_supplement`]
//!    （写门内单事务；提交后删除不再被任何明细/头像引用的本次新增文件）。

use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::fs::File;
use std::io::{BufReader, Cursor, Read};
use std::path::{Path, PathBuf};

use rusqlite::{Connection, OptionalExtension};
use sha2::{Digest, Sha256};
use zip::ZipArchive;

use crate::csvio::{parse_csv_records_raw, parse_standard_csv_versioned};
use crate::migrate::ensure_photo_supplement_schema;
use crate::photo_sync::{
    all_referenced_keys, current_generation_name, current_generation_state, current_photos_dir,
    ensure_current_photos_dir, lock_current_generation, parse_photo_refs, photo_key_of,
    place_staged_atomic, prune_import_orphans, stage_photo_from_reader, CurrentGenerationState,
    ImportOrphanProtection, PlaceOutcome, IMPORT_STAGING_DIR, MAX_IMPORT_PHOTO_BYTES,
};
use crate::tabular_import::{
    apply_prepared_commit_in_tx, find_active_import_batch, fingerprint_key, prepare_commit,
    sha256_hex, validate_header, PreparedImport, RowIssue, TabularImportOptions, ERR_PREFIX_CSV,
    ERR_PREFIX_XLSX,
};
use crate::tabular_v2::{
    apply_v2_commit_in_tx, prepare_v2_commit, prepare_v2_commit_for_photo_supplement,
    validate_v2_header, LedgerVersion, PreparedV2Import,
};
use crate::xlsx_import::parse_standard_xlsx_versioned;
use crate::StorageError;

/// 包级错误前缀（Bridge 按 `PHOTO_PKG_ERR:<code>` 映射稳定码/本地化文案）。
pub const PHOTO_PKG_ERR_PREFIX: &str = "PHOTO_PKG_ERR:";

/// 单张图片原始字节上限（8 MiB）。
pub const MAX_PHOTO_BYTES: u64 = MAX_IMPORT_PHOTO_BYTES;
/// 随包图片总数上限。
pub const MAX_PHOTOS: usize = 2_000;
/// `photos/**` 解压后总字节上限（128 MiB）。
pub const MAX_PHOTOS_TOTAL_BYTES: u64 = 128 * 1024 * 1024;
/// ZIP 文件大小上限（64 MiB）。
pub const MAX_ZIP_BYTES: u64 = 64 * 1024 * 1024;
/// ZIP 条目数上限（含目录）。
pub const MAX_ZIP_ENTRIES: usize = 2_500;
/// `export-manifest.json` 最终字节上限（1 MiB）。
pub const MAX_MANIFEST_BYTES: u64 = 1024 * 1024;
/// 三类跳过清单合计上限。
pub const MAX_SKIP_ITEMS: usize = 5_000;
/// `photos.csv` 解析字节防护上限（2,000 行清单的余量上限）。
pub const MAX_PHOTOS_CSV_BYTES: u64 = 8 * 1024 * 1024;
/// 补图冲突摘要最多返回的行数。
pub const MAX_CONFLICT_ITEMS: usize = 200;
/// 空间预检固定预留：8 MiB + 32 MiB。
pub const SPACE_RESERVED_BYTES: i64 = 8 * 1024 * 1024 + 32 * 1024 * 1024;

const PHOTOS_HEADER: [&str; 4] = ["数据行号", "图片顺序", "图片路径", "SHA256"];
const RATIO_MIN_BYTES: u64 = 64 * 1024;
const RATIO_MAX: u64 = 100;
const MAX_PHOTO_PATH_CHARS: usize = 200;
const MAX_PHOTO_PATH_SEGMENTS: usize = 6;
const MAX_LEDGER_BYTES: u64 = 64 * 1024 * 1024;

fn pkg_err(code: &str, detail: &str) -> StorageError {
    StorageError::Invalid(format!("{PHOTO_PKG_ERR_PREFIX}{code}: {detail}"))
}

/// 图文包导入模式（对应 Bridge `PhotoImportModeDto`）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PhotoImportMode {
    /// 作为新批次导入（`allow_duplicate=true` 仅表示再导入一份新明细）。
    New,
    /// 为同账本内来源指纹相同的活跃既有批次补图（不新增明细/批次）。
    SupplementExisting,
}

/// 内嵌账单类型。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PhotoLedgerKind {
    /// 内嵌 `ledger.csv`（`import_batches.source = "photo_csv"`）。
    Csv,
    /// 内嵌 `ledger.xlsx`（`import_batches.source = "photo_xlsx"`）。
    Xlsx,
}

impl PhotoLedgerKind {
    /// 标准错误前缀（行级校验 issues 沿用标准账本错误码）。
    pub fn err_prefix(self) -> &'static str {
        match self {
            PhotoLedgerKind::Csv => ERR_PREFIX_CSV,
            PhotoLedgerKind::Xlsx => ERR_PREFIX_XLSX,
        }
    }

    /// 写入 `import_batches.source` 的图文包专属来源值。
    pub fn source(self) -> &'static str {
        match self {
            PhotoLedgerKind::Csv => "photo_csv",
            PhotoLedgerKind::Xlsx => "photo_xlsx",
        }
    }
}

/// 导入选项（由 Bridge 传入；`photo_root` 为 `<app support>/rstar-photos`）。
#[derive(Debug, Clone)]
pub struct PhotoImportOptions {
    /// 系统文件选择器传入的文件名（仅展示/审计，落库前清洗为 basename）。
    pub source_file_name: String,
    /// 照片根目录（与 `CURRENT` 同卷）。
    pub photo_root: PathBuf,
    /// 导入会话编号（用于 `<photo_root>/.import-staging/<session_id>/`）。
    pub session_id: i64,
    /// 当前 UTC 毫秒（用于新建照片代与落库时间）。
    pub now_ms: i64,
    /// 调用方本地时区相对 UTC 的偏移毫秒数（账单日期列按本地日历解析）。
    pub utc_offset_ms: i64,
    /// 是否允许新批次的重复指纹（绝不用于补图）。
    pub allow_duplicate: bool,
    /// 导入模式。
    pub mode: PhotoImportMode,
    /// 目标卷可用字节数（`begin` 预检；不足时返回 `insufficient_space`）。
    pub available_bytes: i64,
}

/// 导入进度快照（会话 worker 按此更新 `PhotoImportProgressDto`）。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct PhotoImportProgress {
    /// 已处理图片数。
    pub processed_photos: i64,
    /// 随包图片总数。
    pub total_photos: i64,
    /// 已处理账单数据行数。
    pub processed_rows: i64,
    /// 账单数据行总数。
    pub total_rows: i64,
}

/// 导入回调：取消检查与进度上报（均可省略，默认不取消/不上报）。
#[derive(Default)]
pub struct PhotoImportHooks<'a> {
    /// 返回 true 表示请求取消（在条目/行边界检查）。
    pub is_canceled: Option<&'a (dyn Fn() -> bool + 'a)>,
    /// 进度回调。
    pub on_progress: Option<&'a dyn Fn(&PhotoImportProgress)>,
}

impl PhotoImportHooks<'_> {
    fn canceled(&self) -> bool {
        self.is_canceled.is_some_and(|f| f())
    }

    fn progress(&self, progress: &PhotoImportProgress) {
        if let Some(f) = self.on_progress {
            f(progress);
        }
    }
}

/// 补图冲突行摘要（仅结构元数据，不含任何账单文本）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PhotoImportConflictRow {
    /// 目标批次内数据行号（1 起，按明细插入顺序）。
    pub data_row: i64,
    /// 该行解析后的有效图片引用张数（损坏值不计入）。
    pub existing_photo_count: i64,
}

/// 导入预检结果（字段与冻结 `PhotoImportProbeDto` 对齐）。
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct PhotoImportProbe {
    /// 随包图片总数。
    pub total_photos: i64,
    /// `photos/**` 图片解压后总字节。
    pub total_uncompressed_bytes: i64,
    /// 命中当前书既有批次的 id；无则 0。
    pub supplement_target_batch_id: i64,
    /// 命中批次的明细行数；无则 0。
    pub supplement_target_row_count: i64,
    /// 命中批次的源文件名；无则空串。
    pub supplement_target_file_name: String,
    /// 命中批次的导入时间（UTC 毫秒）；无则 0。
    pub supplement_target_imported_at_ms: i64,
    /// 含 ≥1 个有效图片引用的目标行数（总数，可 >200）。
    pub conflict_rows: i64,
    /// 仅有效引用冲突行摘要，按 `data_row` 升序最多前 200 条。
    pub conflict_items: Vec<PhotoImportConflictRow>,
    /// 含 ≥1 个非法/损坏引用或结构的行数（可与 `conflict_rows` 重叠；只给总数）。
    pub invalid_img_rows: i64,
}

/// 导入结果（字段与冻结 `PhotoImportReportDto` 对齐）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PhotoImportReport {
    /// 数据区总行数。
    pub total: i64,
    /// 新导入成功入库笔数（补图为 0）。
    pub imported: i64,
    /// 行级拒绝行数（整单拒绝时为错误总数）。
    pub skipped: i64,
    /// 新建批次 id（补图为 0）。
    pub batch_id: i64,
    /// 行级校验问题（最多 200 条）。
    pub issues: Vec<RowIssue>,
    /// 成功挂到明细的图片引用数（含复用、同内容多行各计一次）。
    pub photos_linked: i64,
    /// 本次新写入的唯一图片文件数。
    pub photos_written: i64,
    /// 本次命中既有同内容文件的唯一图片数。
    pub photos_reused: i64,
    /// 导入模式。
    pub mode: PhotoImportMode,
    /// 新导入 = imported；补图 = 本次被追加图片引用的明细行数。
    pub affected_rows: i64,
    /// 仅补图模式为既有批次 id，否则 0。
    pub supplemented_batch_id: i64,
    /// 仅补图模式为新补图操作 id，否则 0。
    pub supplement_id: i64,
}

/// 补图审计记录（`list_photo_supplements`，含已撤销）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PhotoSupplementRecord {
    /// 补图操作 id。
    pub supplement_id: i64,
    /// 目标批次 id。
    pub batch_id: i64,
    /// 补图时间（UTC 毫秒）。
    pub created_at_ms: i64,
    /// 受影响明细行数。
    pub affected_rows: i64,
    /// 清洗后的源文件名。
    pub source_file_name: String,
    /// 撤销时间；`None` = 未撤销。
    pub undone_at_ms: Option<i64>,
}

/// 撤销补图结果（字段与冻结 `PhotoImportUndoReportDto` 对齐）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PhotoImportUndoReport {
    /// 被撤销的补图操作 id。
    pub supplement_id: i64,
    /// 实际移除图片引用的明细行数。
    pub affected_rows: i64,
    /// 从明细 `img_json` 移除的键数。
    pub removed_keys: i64,
    /// 提交后删除的无引用照片文件数。
    pub removed_files: i64,
}

/// 一张随包图片的映射（按 `(data_row, order)` 升序）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PackagePhotoRef {
    /// 标准账单数据行号（1 起）。
    pub data_row: i64,
    /// 行内图片顺序（1 起连续）。
    pub order: i64,
    /// 包内相对路径（`photos/...`）。
    pub zip_path: String,
    /// 原始字节 SHA-256（小写十六进制）。
    pub sha256: String,
    /// 规范扩展名（`jpg`/`png`/`webp`，由扩展名与魔数共同确定）。
    pub ext: String,
    /// 原始字节数。
    pub size: u64,
}

/// 只读校验后的包摘要（含锁外 staging 所需的已解析账单行）。
#[derive(Debug, Clone)]
pub struct PhotoPackageInspection {
    /// 内嵌账单类型。
    pub ledger_kind: PhotoLedgerKind,
    /// 内嵌账本标准版本（v1 → photo-package-v1；v2 → photo-package-v2）。
    pub ledger_version: LedgerVersion,
    /// `ledger.*` 原始字节 SHA-256（重复指纹与补图匹配键）。
    pub ledger_sha256: String,
    /// 标准账单数据行数。
    pub ledger_rows: i64,
    /// 随包图片总数。
    pub total_photos: i64,
    /// `photos/**` 解压总字节。
    pub total_photo_bytes: i64,
    ledger_bytes: Vec<u8>,
    rows: Vec<(i64, Vec<String>)>,
    photos: Vec<PackagePhotoRef>,
}

/// 轻量预检摘要：只读 ZIP 中央目录与唯一 ledger，不解压或哈希图片。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PhotoPackagePreinspection {
    /// 内嵌账单类型。
    pub ledger_kind: PhotoLedgerKind,
    /// 内嵌账本标准版本。
    pub ledger_version: LedgerVersion,
    /// `ledger.*` 原始字节 SHA-256（重复指纹与补图匹配键）。
    pub ledger_sha256: String,
    /// `photos/**` 文件条目数（来自中央目录）。
    pub total_photos: i64,
    /// `photos/**` 声明解压字节合计（不含 ledger/photos.csv/manifest）。
    pub total_uncompressed_bytes: i64,
    /// v2 普通行对应的数据行号（跳过版本标记/表头/空行后 1 起）；v1 为 None。
    ordinary_rows: Option<Vec<i64>>,
}

impl PhotoPackageInspection {
    /// 随包图片映射（按 `(data_row, order)` 升序）。
    pub fn photos(&self) -> &[PackagePhotoRef] {
        &self.photos
    }

    /// 内嵌账单原始字节（统一包入口预检复用）。
    pub(crate) fn ledger_bytes(&self) -> &[u8] {
        &self.ledger_bytes
    }
}

/// 锁外 staging 完成后的待落位包；析构时未收尾会自动清理 staging 目录。
pub struct StagedPhotoPackage {
    inspection: PhotoPackageInspection,
    session_id: i64,
    staging_dir: PathBuf,
    generation_snapshot: Option<String>,
    defused: bool,
}

impl Drop for StagedPhotoPackage {
    fn drop(&mut self) {
        if !self.defused {
            let _ = std::fs::remove_dir_all(&self.staging_dir);
        }
    }
}

// ---------------------------------------------------------------------------
// 严格 JSON（仅用于 export-manifest.json 校验；零新依赖）
// ---------------------------------------------------------------------------

pub(crate) mod strict_json {
    /// 严格 JSON 值：仅整数（不允许浮点/NaN/Infinity）。
    #[derive(Debug, Clone, PartialEq, Eq)]
    pub enum Value {
        Null,
        Bool(bool),
        Int(i64),
        Float(String),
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
                Some(Value::Float(raw))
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

    /// 解析严格 JSON（拒绝重复键、浮点 NaN/Infinity、非法转义、控制字符与尾随垃圾）。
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

// ---------------------------------------------------------------------------
// 共用小工具
// ---------------------------------------------------------------------------

pub(crate) fn is_control_char(ch: char) -> bool {
    let code = ch as u32;
    code <= 0x1F || code == 0x7F
}

/// 合法照片扩展名 → 规范扩展名（`jpg`/`png`/`webp`）。
pub(crate) fn canonical_photo_ext(path: &str) -> Option<&'static str> {
    let ext = path.rsplit_once('.').map(|(_, e)| e.to_ascii_lowercase())?;
    match ext.as_str() {
        "jpg" | "jpeg" => Some("jpg"),
        "png" => Some("png"),
        "webp" => Some("webp"),
        _ => None,
    }
}

pub(crate) fn magic_matches(ext: &str, head: &[u8]) -> bool {
    match ext {
        "jpg" => head.starts_with(&[0xFF, 0xD8, 0xFF]),
        "png" => head.starts_with(&[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]),
        "webp" => head.len() >= 12 && &head[0..4] == b"RIFF" && &head[8..12] == b"WEBP",
        _ => false,
    }
}

pub(crate) fn is_lower_hex_64(text: &str) -> bool {
    text.len() == 64
        && text
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

/// 包内照片相对路径安全校验（`photos/` 开头、无穿越/控制字符、≤200 字符、≤6 层）。
pub(crate) fn validate_photo_path(path: &str) -> bool {
    if !path.starts_with("photos/") || path.ends_with('/') {
        return false;
    }
    if path.chars().count() > MAX_PHOTO_PATH_CHARS {
        return false;
    }
    if path.contains('\\') || path.chars().any(is_control_char) {
        return false;
    }
    let segments: Vec<&str> = path.split('/').collect();
    if segments.len() > MAX_PHOTO_PATH_SEGMENTS {
        return false;
    }
    segments
        .iter()
        .all(|seg| !seg.is_empty() && *seg != "." && *seg != "..")
}

/// 通用 ZIP 条目路径安全检查（不含 `photos/` 前缀要求，供顶层/目录条目使用）。
pub(crate) fn validate_entry_path(name: &str) -> bool {
    if name.is_empty() || name.starts_with('/') || name.contains('\\') {
        return false;
    }
    if name.chars().any(is_control_char) {
        return false;
    }
    if name.len() >= 2 && name.as_bytes()[1] == b':' {
        return false;
    }
    let trimmed = name.trim_end_matches('/');
    if trimmed.is_empty() {
        return false;
    }
    trimmed
        .split('/')
        .all(|seg| !seg.is_empty() && seg != "." && seg != "..")
}

/// 清洗 `source_file_name`：只保留 basename，去掉控制字符与首尾空白，
/// `.`/`..` 置空，按 Unicode 标量截断。
pub fn sanitize_source_file_name(raw: &str) -> String {
    let basename = raw.rsplit(['/', '\\']).next().unwrap_or(raw);
    let cleaned: String = basename
        .chars()
        .filter(|ch| !is_control_char(*ch))
        .collect();
    let trimmed = cleaned.trim();
    if trimmed == "." || trimmed == ".." {
        return String::new();
    }
    trimmed.chars().take(200).collect()
}

pub(crate) fn encode_img_json(keys: &[String]) -> Option<String> {
    if keys.is_empty() {
        return None;
    }
    let mut out = String::from("{\"s\":[");
    for (i, key) in keys.iter().enumerate() {
        if i > 0 {
            out.push(',');
        }
        out.push('"');
        for ch in key.chars() {
            match ch {
                '"' => out.push_str("\\\""),
                '\\' => out.push_str("\\\\"),
                c if is_control_char(c) => {
                    out.push_str(&format!("\\u{:04x}", c as u32));
                }
                c => out.push(c),
            }
        }
        out.push('"');
    }
    out.push_str("]}");
    Some(out)
}

/// 补图冲突分析：有效引用张数 + 是否存在非法/损坏引用或结构。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct ImgJsonAnalysis {
    pub(crate) valid_count: i64,
    pub(crate) invalid: bool,
}

pub(crate) fn analyze_img_json(img_json: Option<&str>) -> ImgJsonAnalysis {
    let Some(text) = img_json else {
        return ImgJsonAnalysis {
            valid_count: 0,
            invalid: false,
        };
    };
    if text.trim().is_empty() {
        return ImgJsonAnalysis {
            valid_count: 0,
            invalid: false,
        };
    }
    let raw_refs = parse_photo_refs(Some(text));
    let mut valid_count = 0i64;
    let mut invalid = false;
    for raw in &raw_refs {
        if raw.is_empty() {
            continue;
        }
        if photo_key_of(raw).is_some() {
            valid_count += 1;
        } else {
            invalid = true;
        }
    }
    // 结构校验：严格 JSON 且必须是 {"s":[字符串...]}（恰好一个键）。
    let structure_ok = match strict_json::parse(text) {
        Some(strict_json::Value::Obj(fields)) if fields.len() == 1 => match fields.first() {
            Some((key, strict_json::Value::Arr(items))) if key == "s" => items
                .iter()
                .all(|item| matches!(item, strict_json::Value::Str(_))),
            _ => false,
        },
        _ => false,
    };
    if !structure_ok {
        invalid = true;
    }
    ImgJsonAnalysis {
        valid_count,
        invalid,
    }
}

// ---------------------------------------------------------------------------
// 包校验（ZIP 安全 / 限额 / 清单 / 魔数 / SHA-256 / manifest）
// ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
struct EntryInfo {
    name: String,
    is_dir: bool,
    size: u64,
    compressed_size: u64,
}

pub(crate) fn is_valid_manifest_key(raw: &str) -> bool {
    if raw.is_empty() || raw.chars().count() > MAX_PHOTO_PATH_CHARS || raw.starts_with('/') {
        return false;
    }
    if raw.contains('\\') || raw.chars().any(is_control_char) {
        return false;
    }
    if raw.len() >= 2 && raw.as_bytes()[1] == b':' && raw.as_bytes()[0].is_ascii_alphabetic() {
        return false;
    }
    let segments: Vec<&str> = raw.split('/').collect();
    segments.len() <= MAX_PHOTO_PATH_SEGMENTS
        && segments
            .iter()
            .all(|seg| !seg.is_empty() && *seg != "." && *seg != "..")
}

pub(crate) fn parse_ascii_uint(text: &str) -> Option<i64> {
    if text.is_empty() || !text.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    text.parse::<i64>().ok()
}

fn v2_role_of_cells(cells: &[String]) -> &str {
    cells.get(18).map(|cell| cell.trim()).unwrap_or("")
}

fn v2_is_ordinary_cells(cells: &[String]) -> bool {
    v2_role_of_cells(cells) == "普通"
}

fn v2_ordinary_data_rows(rows: &[(i64, Vec<String>)]) -> Vec<i64> {
    rows.iter()
        .enumerate()
        .filter(|(_, (_, cells))| v2_is_ordinary_cells(cells))
        .filter_map(|(index, _)| i64::try_from(index + 1).ok())
        .collect()
}

fn package_format_for(version: LedgerVersion) -> &'static str {
    match version {
        LedgerVersion::V1 => "photo-package-v1",
        LedgerVersion::V2 => "photo-package-v2",
    }
}

type VersionedLedgerRows = (LedgerVersion, Vec<(i64, Vec<String>)>);

fn parse_versioned_ledger(
    ledger_kind: PhotoLedgerKind,
    ledger_bytes: &[u8],
) -> Result<VersionedLedgerRows, StorageError> {
    match ledger_kind {
        PhotoLedgerKind::Csv => {
            let text = std::str::from_utf8(ledger_bytes).map_err(|_| {
                StorageError::Invalid(format!(
                    "{ERR_PREFIX_CSV}invalid_utf8: 内嵌 ledger.csv 须为 UTF-8"
                ))
            })?;
            let (version, (header, rows)) = parse_standard_csv_versioned(text)?;
            match version {
                LedgerVersion::V1 => validate_header(&header, ERR_PREFIX_CSV)?,
                LedgerVersion::V2 => validate_v2_header(&header, ERR_PREFIX_CSV)?,
            }
            Ok((version, rows))
        }
        PhotoLedgerKind::Xlsx => {
            let (version, (header, rows)) = parse_standard_xlsx_versioned(ledger_bytes)?;
            match version {
                LedgerVersion::V1 => validate_header(&header, ERR_PREFIX_XLSX)?,
                LedgerVersion::V2 => validate_v2_header(&header, ERR_PREFIX_XLSX)?,
            }
            Ok((version, rows))
        }
    }
}

fn validate_export_manifest(
    bytes: &[u8],
    ledger_kind: PhotoLedgerKind,
    ledger_version: LedgerVersion,
    ordinary_rows: Option<&BTreeSet<i64>>,
    actual_ledger_rows: i64,
    actual_photos: i64,
    actual_photo_bytes: i64,
) -> Result<(), StorageError> {
    let err = || pkg_err("invalid_export_manifest", "export-manifest.json 不符合规范");
    if bytes.len() as u64 > MAX_MANIFEST_BYTES {
        return Err(err());
    }
    let text = std::str::from_utf8(bytes).map_err(|_| err())?;
    let Some(strict_json::Value::Obj(fields)) = strict_json::parse(text) else {
        return Err(err());
    };
    const KEY_SET: [&str; 12] = [
        "format",
        "kind",
        "exported_at_ms",
        "ledger_file",
        "ledger_rows",
        "photos_included",
        "photo_bytes",
        "missing_count",
        "unsupported_count",
        "missing_photos",
        "unsupported_photos",
        "invalid_refs",
    ];
    if fields.len() != KEY_SET.len() {
        return Err(err());
    }
    for key in KEY_SET {
        if !fields.iter().any(|(k, _)| k == key) {
            return Err(err());
        }
    }
    let field = |name: &str| -> Option<&strict_json::Value> {
        fields.iter().find(|(k, _)| k == name).map(|(_, v)| v)
    };
    let as_str = |name: &str| -> Option<&str> {
        match field(name) {
            Some(strict_json::Value::Str(s)) => Some(s.as_str()),
            _ => None,
        }
    };
    let as_int = |name: &str| -> Option<i64> {
        match field(name) {
            Some(strict_json::Value::Int(n)) => Some(*n),
            _ => None,
        }
    };
    if as_str("format") != Some(package_format_for(ledger_version))
        || as_str("kind") != Some("export")
        || as_str("ledger_file") != Some("ledger.csv")
        || ledger_kind != PhotoLedgerKind::Csv
    {
        return Err(err());
    }
    let Some(manifest_ledger_rows) = as_int("ledger_rows") else {
        return Err(err());
    };
    if as_int("exported_at_ms").is_none()
        || manifest_ledger_rows != actual_ledger_rows
        || as_int("photos_included") != Some(actual_photos)
        || as_int("photo_bytes") != Some(actual_photo_bytes)
        || as_int("missing_count").is_none_or(|n| n < 0)
        || as_int("unsupported_count").is_none_or(|n| n < 0)
    {
        return Err(err());
    }
    let mut row_counts: BTreeMap<i64, usize> = BTreeMap::new();
    let mut whole_row_invalid: BTreeMap<i64, usize> = BTreeMap::new();
    let check_items = |name: &str,
                       kind: &str,
                       allowed_reasons: &[&str],
                       row_counts: &mut BTreeMap<i64, usize>,
                       whole_row_invalid: &mut BTreeMap<i64, usize>|
     -> Result<usize, StorageError> {
        let Some(strict_json::Value::Arr(items)) = field(name) else {
            return Err(err());
        };
        for item in items {
            let strict_json::Value::Obj(item_fields) = item else {
                return Err(err());
            };
            if item_fields.len() != 7 {
                return Err(err());
            }
            const ITEM_KEYS: [&str; 7] = [
                "data_row",
                "source_order",
                "source_index",
                "detail_id",
                "source_batch_id",
                "key",
                "reason",
            ];
            for key in ITEM_KEYS {
                if !item_fields.iter().any(|(k, _)| k == key) {
                    return Err(err());
                }
            }
            let item_field = |key: &str| -> Option<&strict_json::Value> {
                item_fields.iter().find(|(k, _)| k == key).map(|(_, v)| v)
            };
            let data_row = match item_field("data_row") {
                Some(strict_json::Value::Int(n)) => *n,
                _ => return Err(err()),
            };
            if data_row < 1 || data_row > actual_ledger_rows {
                return Err(err());
            }
            if let Some(ordinary) = ordinary_rows {
                if !ordinary.contains(&data_row) {
                    return Err(pkg_err(
                        "photo_row_not_allowed",
                        "manifest 跳过项数据行号指向退款行",
                    ));
                }
            }
            let source_order = match item_field("source_order") {
                Some(strict_json::Value::Int(n)) if *n >= 1 => Some(*n),
                Some(strict_json::Value::Null) => None,
                _ => return Err(err()),
            };
            let source_index = match item_field("source_index") {
                Some(strict_json::Value::Int(n)) if *n >= 0 => Some(*n),
                Some(strict_json::Value::Null) => None,
                _ => return Err(err()),
            };
            for optional_key in ["detail_id", "source_batch_id"] {
                match item_field(optional_key) {
                    Some(strict_json::Value::Int(n)) if *n >= 0 => {}
                    Some(strict_json::Value::Int(_)) if optional_key == "detail_id" => {}
                    Some(strict_json::Value::Null) => {}
                    _ => return Err(err()),
                }
            }
            let key = match item_field("key") {
                Some(strict_json::Value::Str(s)) => s.as_str(),
                _ => return Err(err()),
            };
            let reason = match item_field("reason") {
                Some(strict_json::Value::Str(s)) => s.as_str(),
                _ => return Err(err()),
            };
            if !allowed_reasons.contains(&reason) {
                return Err(err());
            }
            if kind == "invalid_refs" {
                // 损坏/非法引用一律脱敏 key=""；source_index 若可确定须 ≥0（上面已校验）。
                if !key.is_empty() {
                    return Err(err());
                }
                if reason == "invalid_img_json"
                    && (source_order.is_some() || source_index.is_some())
                {
                    return Err(err());
                }
            } else if key.is_empty() || !is_valid_manifest_key(key) {
                return Err(err());
            }
            *row_counts.entry(data_row).or_insert(0) += 1;
            if kind == "invalid_refs"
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
        "missing_photos",
        &["missing_file"],
        &mut row_counts,
        &mut whole_row_invalid,
    )?;
    let unsupported_len = check_items(
        "unsupported_photos",
        "unsupported_photos",
        &["unsupported_format", "photo_too_large", "read_error"],
        &mut row_counts,
        &mut whole_row_invalid,
    )?;
    let invalid_len = check_items(
        "invalid_refs",
        "invalid_refs",
        &["invalid_img_json", "read_error", "unsupported_format"],
        &mut row_counts,
        &mut whole_row_invalid,
    )?;
    if as_int("missing_count") != Some(missing_len as i64)
        || as_int("unsupported_count") != Some(unsupported_len as i64)
    {
        return Err(err());
    }
    if missing_len
        .saturating_add(unsupported_len)
        .saturating_add(invalid_len)
        > MAX_SKIP_ITEMS
    {
        return Err(err());
    }
    for (data_row, count) in whole_row_invalid {
        if count != 1 || row_counts.get(&data_row).copied().unwrap_or(0) != 1 {
            return Err(err());
        }
    }
    Ok(())
}

fn read_entry_bytes<R: Read + std::io::Seek>(
    archive: &mut ZipArchive<R>,
    index: usize,
    declared_size: u64,
    limit: u64,
    limit_code: &str,
) -> Result<Vec<u8>, StorageError> {
    if declared_size > limit {
        return Err(pkg_err(limit_code, "条目超过大小上限"));
    }
    let mut entry = archive
        .by_index(index)
        .map_err(|_| pkg_err("invalid_zip", "无法读取 ZIP 条目"))?;
    let mut out = Vec::with_capacity(usize::try_from(declared_size.min(262_144)).unwrap_or(0));
    let mut buf = [0u8; 64 * 1024];
    let mut total = 0u64;
    loop {
        let n = entry
            .read(&mut buf)
            .map_err(|_| pkg_err("invalid_zip", "解压条目失败"))?;
        if n == 0 {
            break;
        }
        total = total.saturating_add(n as u64);
        if total > limit {
            return Err(pkg_err(limit_code, "条目超过大小上限"));
        }
        out.extend_from_slice(&buf[..n]);
    }
    if total != declared_size {
        return Err(pkg_err("invalid_zip", "条目声明大小与实际字节不符"));
    }
    Ok(out)
}

fn check_photo_ratio(size: u64, compressed_size: u64) -> Result<(), StorageError> {
    if size > 0 && compressed_size == 0 {
        return Err(pkg_err("compression_ratio", "图片条目压缩字节为 0"));
    }
    if size > RATIO_MIN_BYTES && size > compressed_size.saturating_mul(RATIO_MAX) {
        return Err(pkg_err("compression_ratio", "图片条目压缩比超过 100"));
    }
    Ok(())
}

fn verify_or_stage_photo<R: Read + std::io::Seek>(
    archive: &mut ZipArchive<R>,
    entry_index: usize,
    declared_size: u64,
    compressed_size: u64,
    expected_sha256: &str,
    ext: &str,
    staging_dir: Option<&Path>,
) -> Result<(), StorageError> {
    if declared_size > MAX_PHOTO_BYTES {
        return Err(pkg_err("photo_too_large", "单张图片超过 8 MiB"));
    }
    check_photo_ratio(declared_size, compressed_size)?;
    let mut entry = archive
        .by_index(entry_index)
        .map_err(|_| pkg_err("invalid_zip", "无法读取图片条目"))?;
    let mut head = [0u8; 12];
    let mut head_len = 0usize;
    while head_len < head.len() {
        let n = entry
            .read(&mut head[head_len..])
            .map_err(|_| pkg_err("invalid_zip", "解压图片条目失败"))?;
        if n == 0 {
            break;
        }
        head_len += n;
    }
    if !magic_matches(ext, &head[..head_len]) {
        return Err(pkg_err(
            "unsupported_photo_format",
            "图片格式不受支持或与扩展名不符",
        ));
    }
    if let Some(staging_dir) = staging_dir {
        let mut chained = Cursor::new(head[..head_len].to_vec()).chain(entry);
        let _ = stage_photo_from_reader(
            staging_dir,
            expected_sha256,
            ext,
            &mut chained,
            declared_size,
        )?;
        return Ok(());
    }
    let mut hasher = Sha256::new();
    hasher.update(&head[..head_len]);
    let mut total = head_len as u64;
    let mut buf = [0u8; 64 * 1024];
    loop {
        let n = entry
            .read(&mut buf)
            .map_err(|_| pkg_err("invalid_zip", "解压图片条目失败"))?;
        if n == 0 {
            break;
        }
        total = total.saturating_add(n as u64);
        if total > declared_size {
            return Err(pkg_err("invalid_zip", "图片条目实际字节超过声明大小"));
        }
        hasher.update(&buf[..n]);
    }
    if total != declared_size {
        return Err(pkg_err("invalid_zip", "图片条目声明大小与实际字节不符"));
    }
    let digest = hasher
        .finalize()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect::<String>();
    if digest != expected_sha256 {
        return Err(pkg_err("hash_mismatch", "图片 SHA-256 不匹配"));
    }
    Ok(())
}

/// 校验整个图文包并解析内嵌账单行；`staging_dir` 为 `Some` 时同时写锁外 staging。
fn validate_package(
    package_path: &Path,
    staging_dir: Option<&Path>,
    hooks: &PhotoImportHooks<'_>,
) -> Result<PhotoPackageInspection, StorageError> {
    let meta =
        std::fs::metadata(package_path).map_err(|_| pkg_err("invalid_zip", "无法读取 ZIP 文件"))?;
    if !meta.is_file() {
        return Err(pkg_err("invalid_zip", "导入包不是普通文件"));
    }
    if meta.len() > MAX_ZIP_BYTES {
        return Err(pkg_err("package_too_large", "ZIP 文件超过 64 MiB"));
    }
    if hooks.canceled() {
        return Err(pkg_err("canceled", "导入已取消"));
    }
    let file = File::open(package_path).map_err(|_| pkg_err("invalid_zip", "无法打开 ZIP 文件"))?;
    let mut archive = ZipArchive::new(BufReader::new(file))
        .map_err(|_| pkg_err("invalid_zip", "不是有效的 ZIP 文件"))?;
    if archive.len() > MAX_ZIP_ENTRIES {
        return Err(pkg_err("too_many_entries", "ZIP 条目数超过上限"));
    }
    let entry_count = archive.len();
    let mut entries: Vec<EntryInfo> = Vec::with_capacity(entry_count);
    for index in 0..entry_count {
        let entry = archive
            .by_index_raw(index)
            .map_err(|_| pkg_err("invalid_zip", "读取 ZIP 条目元数据失败"))?;
        if entry.encrypted() {
            return Err(pkg_err("encrypted_zip", "不支持加密 ZIP"));
        }
        if let Some(mode) = entry.unix_mode() {
            if mode & 0o170000 == 0o120000 {
                return Err(pkg_err("unsafe_path", "ZIP 含符号链接条目"));
            }
        }
        let name = entry.name().to_string();
        let is_dir = entry.is_dir() || name.ends_with('/');
        entries.push(EntryInfo {
            name,
            is_dir,
            size: entry.size(),
            compressed_size: entry.compressed_size(),
        });
    }
    // 路径安全、重复/大小写冲突、文件与目录冲突、顶层白名单。
    let mut seen_lower: HashMap<String, bool> = HashMap::new();
    let mut file_paths_lower: BTreeSet<String> = BTreeSet::new();
    let mut dir_paths_lower: BTreeSet<String> = BTreeSet::new();
    let mut ledger_entries: Vec<(PhotoLedgerKind, usize)> = Vec::new();
    let mut photos_csv_index: Option<usize> = None;
    let mut manifest_index: Option<usize> = None;
    let mut photo_file_entries: BTreeMap<String, usize> = BTreeMap::new();
    for (index, entry) in entries.iter().enumerate() {
        if !validate_entry_path(&entry.name) {
            return Err(pkg_err("unsafe_path", "ZIP 条目路径不安全"));
        }
        let trimmed = entry.name.trim_end_matches('/');
        let lower = trimmed.to_lowercase();
        if seen_lower.contains_key(&lower) {
            return Err(pkg_err("duplicate_entry", "ZIP 存在重复或大小写冲突条目"));
        }
        seen_lower.insert(lower.clone(), entry.is_dir);
        if entry.is_dir {
            dir_paths_lower.insert(lower.clone());
        } else {
            file_paths_lower.insert(lower.clone());
        }
        let parts: Vec<&str> = trimmed.split('/').collect();
        if parts.len() > 1 {
            if parts[0] != "photos" {
                return Err(pkg_err(
                    "unsafe_path",
                    "顶层只允许白名单文件与 photos/ 目录",
                ));
            }
            let is_file_under_photos = !entry.is_dir;
            if is_file_under_photos {
                if !validate_photo_path(&entry.name) {
                    return Err(pkg_err("unsafe_path", "photos/ 下路径不安全"));
                }
                photo_file_entries.insert(entry.name.clone(), index);
            } else {
                // photos/ 子目录条目同样限制长度/层级/字符。
                if trimmed.chars().count() > MAX_PHOTO_PATH_CHARS
                    || parts.len() > MAX_PHOTO_PATH_SEGMENTS
                {
                    return Err(pkg_err("unsafe_path", "photos/ 目录层级超限"));
                }
            }
            continue;
        }
        match trimmed {
            "photos" => {
                if !entry.is_dir {
                    return Err(pkg_err("unsafe_path", "photos 必须是目录"));
                }
            }
            "ledger.csv" => {
                if entry.is_dir {
                    return Err(pkg_err("unsafe_path", "ledger.csv 必须是文件"));
                }
                ledger_entries.push((PhotoLedgerKind::Csv, index));
            }
            "ledger.xlsx" => {
                if entry.is_dir {
                    return Err(pkg_err("unsafe_path", "ledger.xlsx 必须是文件"));
                }
                ledger_entries.push((PhotoLedgerKind::Xlsx, index));
            }
            "photos.csv" => {
                if entry.is_dir {
                    return Err(pkg_err("unsafe_path", "photos.csv 必须是文件"));
                }
                photos_csv_index = Some(index);
            }
            "export-manifest.json" => {
                if entry.is_dir {
                    return Err(pkg_err("unsafe_path", "export-manifest.json 必须是文件"));
                }
                manifest_index = Some(index);
            }
            _ => return Err(pkg_err("unsafe_path", "顶层包含白名单之外的文件或目录")),
        }
    }
    // 文件路径不能同时是其他条目的父目录。
    for dir_lower in &dir_paths_lower {
        if file_paths_lower.contains(dir_lower) {
            return Err(pkg_err("duplicate_entry", "ZIP 存在文件与目录路径冲突"));
        }
    }
    for file_lower in &file_paths_lower {
        let mut cursor = file_lower.as_str();
        while let Some((parent, _)) = cursor.rsplit_once('/') {
            if file_paths_lower.contains(parent) {
                return Err(pkg_err("duplicate_entry", "ZIP 存在文件与目录路径冲突"));
            }
            // 隐式父目录与显式普通文件同名的情况。
            if seen_lower.get(parent).is_some_and(|is_dir| !*is_dir) {
                return Err(pkg_err("duplicate_entry", "ZIP 存在文件与目录路径冲突"));
            }
            cursor = parent;
        }
    }
    if ledger_entries.len() > 1 {
        return Err(pkg_err(
            "multiple_ledgers",
            "不能同时包含 ledger.csv 与 ledger.xlsx",
        ));
    }
    let Some((ledger_kind, ledger_index)) = ledger_entries.first().copied() else {
        return Err(pkg_err("missing_ledger", "缺少 ledger.csv 或 ledger.xlsx"));
    };
    let Some(photos_csv_index) = photos_csv_index else {
        return Err(pkg_err("missing_manifest", "缺少 photos.csv"));
    };
    // 1) ledger 解析 + 标准表头/行数校验（行级值域在最终临界区 prepare_commit 做）。
    let ledger_bytes = read_entry_bytes(
        &mut archive,
        ledger_index,
        entries[ledger_index].size,
        MAX_LEDGER_BYTES,
        "file_too_large",
    )?;
    let (ledger_version, rows) = parse_versioned_ledger(ledger_kind, &ledger_bytes)?;
    if rows.is_empty() {
        return Err(pkg_err("no_ledger_rows", "标准账单没有数据行"));
    }
    let ledger_rows = i64::try_from(rows.len()).unwrap_or(i64::MAX);
    let ordinary_rows: Option<BTreeSet<i64>> = match ledger_version {
        LedgerVersion::V1 => None,
        LedgerVersion::V2 => Some(v2_ordinary_data_rows(&rows).into_iter().collect()),
    };
    let ledger_sha256 = sha256_hex(&ledger_bytes);
    // 2) photos.csv 解析与映射校验。
    let photos_csv_bytes = read_entry_bytes(
        &mut archive,
        photos_csv_index,
        entries[photos_csv_index].size,
        MAX_PHOTOS_CSV_BYTES,
        "file_too_large",
    )?;
    let photos_csv_text = std::str::from_utf8(&photos_csv_bytes)
        .map_err(|_| pkg_err("invalid_manifest_header", "photos.csv 须为 UTF-8"))?;
    let records = parse_csv_records_raw(photos_csv_text)
        .map_err(|_| pkg_err("invalid_manifest_row", "photos.csv 记录格式非法"))?;
    let mut records_iter = records
        .into_iter()
        .filter(|(_, fields)| !fields.iter().all(|field| field.is_empty()));
    let Some((_, header_fields)) = records_iter.next() else {
        return Err(pkg_err("invalid_manifest_header", "photos.csv 缺少表头"));
    };
    if header_fields.len() != PHOTOS_HEADER.len()
        || header_fields
            .iter()
            .zip(PHOTOS_HEADER.iter())
            .any(|(got, expected)| got != expected)
    {
        return Err(pkg_err(
            "invalid_manifest_header",
            "photos.csv 表头必须精确为 4 列",
        ));
    }
    struct RawMapping {
        data_row: i64,
        order: i64,
        zip_path: String,
        sha256: String,
    }
    let mut mappings: Vec<RawMapping> = Vec::new();
    let mut orders_by_row: BTreeMap<i64, Vec<i64>> = BTreeMap::new();
    let mut seen_pairs: BTreeSet<(i64, i64)> = BTreeSet::new();
    let mut seen_paths_lower: BTreeSet<String> = BTreeSet::new();
    for (_, fields) in records_iter {
        if fields.len() != 4 {
            return Err(pkg_err(
                "invalid_manifest_row",
                "photos.csv 每行必须恰好 4 列",
            ));
        }
        let data_row: i64 = parse_ascii_uint(&fields[0])
            .ok_or_else(|| pkg_err("invalid_manifest_row", "数据行号不是整数"))?;
        if data_row < 1 || data_row > ledger_rows {
            return Err(pkg_err("row_out_of_range", "photos.csv 数据行号越界"));
        }
        let order: i64 = parse_ascii_uint(&fields[1])
            .ok_or_else(|| pkg_err("invalid_manifest_row", "图片顺序不是整数"))?;
        if order < 1 {
            return Err(pkg_err("invalid_order", "图片顺序必须从 1 开始"));
        }
        if !seen_pairs.insert((data_row, order)) {
            return Err(pkg_err(
                "duplicate_mapping",
                "photos.csv 存在重复 (数据行号, 图片顺序)",
            ));
        }
        let zip_path = fields[2].clone();
        if !validate_photo_path(&zip_path) {
            return Err(pkg_err("unsafe_path", "photos.csv 图片路径不安全"));
        }
        if let Some(ordinary) = ordinary_rows.as_ref() {
            if !ordinary.contains(&data_row) {
                return Err(pkg_err(
                    "photo_row_not_allowed",
                    "photos.csv 映射到退款子单/退款差额行",
                ));
            }
        }
        let path_lower = zip_path.to_lowercase();
        if !seen_paths_lower.insert(path_lower) {
            return Err(pkg_err(
                "duplicate_mapping",
                "photos.csv 重复引用同一图片路径",
            ));
        }
        let sha256 = fields[3].clone();
        if !is_lower_hex_64(&sha256) {
            return Err(pkg_err("hash_mismatch", "SHA256 必须是 64 位小写十六进制"));
        }
        orders_by_row.entry(data_row).or_default().push(order);
        mappings.push(RawMapping {
            data_row,
            order,
            zip_path,
            sha256,
        });
        if mappings.len() > MAX_PHOTOS {
            return Err(pkg_err("too_many_photos", "随包图片数超过 2000"));
        }
        if hooks.canceled() {
            return Err(pkg_err("canceled", "导入已取消"));
        }
    }
    for orders in orders_by_row.values_mut() {
        orders.sort_unstable();
        if orders
            .iter()
            .enumerate()
            .any(|(index, order)| *order != i64::try_from(index + 1).unwrap_or(i64::MAX))
        {
            return Err(pkg_err("invalid_order", "同一行图片顺序必须从 1 连续递增"));
        }
    }
    for mapping in &mappings {
        if !photo_file_entries.contains_key(&mapping.zip_path) {
            return Err(pkg_err("missing_photo", "photos.csv 引用的图片不存在"));
        }
    }
    let referenced_lower: BTreeSet<String> =
        mappings.iter().map(|m| m.zip_path.to_lowercase()).collect();
    for existing in photo_file_entries.keys() {
        if !referenced_lower.contains(&existing.to_lowercase()) {
            return Err(pkg_err("orphan_photo", "photos/ 下存在未被清单引用的文件"));
        }
    }
    let total_photos = i64::try_from(mappings.len()).unwrap_or(i64::MAX);
    // 3) export-manifest.json（可选）严格校验；在流式校验/写 staging 前拦截坏清单。
    if let Some(index) = manifest_index {
        let declared_photo_bytes = mappings
            .iter()
            .filter_map(|mapping| photo_file_entries.get(&mapping.zip_path))
            .fold(0u64, |total, entry_index| {
                total.saturating_add(entries[*entry_index].size)
            });
        let bytes = read_entry_bytes(
            &mut archive,
            index,
            entries[index].size,
            MAX_MANIFEST_BYTES,
            "invalid_export_manifest",
        )
        .map_err(|_| pkg_err("invalid_export_manifest", "export-manifest.json 不符合规范"))?;
        validate_export_manifest(
            &bytes,
            ledger_kind,
            ledger_version,
            ordinary_rows.as_ref(),
            ledger_rows,
            total_photos,
            i64::try_from(declared_photo_bytes).unwrap_or(i64::MAX),
        )?;
    }
    mappings.sort_by_key(|m| (m.data_row, m.order));
    // 4) 逐张流式校验魔数/大小/压缩比/哈希（导入时同步写 staging）。
    let mut total_photo_bytes = 0u64;
    let mut photos: Vec<PackagePhotoRef> = Vec::with_capacity(mappings.len());
    let mut processed_rows = 0i64;
    for (processed_index, mapping) in mappings.into_iter().enumerate() {
        if hooks.canceled() {
            return Err(pkg_err("canceled", "导入已取消"));
        }
        let Some(&entry_index) = photo_file_entries.get(&mapping.zip_path) else {
            return Err(pkg_err("missing_photo", "photos.csv 引用的图片不存在"));
        };
        let ext = canonical_photo_ext(&mapping.zip_path)
            .ok_or_else(|| pkg_err("unsupported_photo_format", "仅接受 JPEG/PNG/WebP"))?;
        let entry = &entries[entry_index];
        if entry.size > MAX_PHOTO_BYTES {
            return Err(pkg_err("photo_too_large", "单张图片超过 8 MiB"));
        }
        total_photo_bytes = total_photo_bytes.saturating_add(entry.size);
        if total_photo_bytes > MAX_PHOTOS_TOTAL_BYTES {
            return Err(pkg_err("package_too_large", "图片解压总字节超过 128 MiB"));
        }
        verify_or_stage_photo(
            &mut archive,
            entry_index,
            entry.size,
            entry.compressed_size,
            &mapping.sha256,
            ext,
            staging_dir,
        )?;
        let processed_photos = i64::try_from(processed_index + 1).unwrap_or(i64::MAX);
        processed_rows = processed_rows.max(mapping.data_row);
        hooks.progress(&PhotoImportProgress {
            processed_photos,
            total_photos,
            processed_rows,
            total_rows: ledger_rows,
        });
        photos.push(PackagePhotoRef {
            data_row: mapping.data_row,
            order: mapping.order,
            zip_path: mapping.zip_path,
            sha256: mapping.sha256,
            ext: ext.to_string(),
            size: entry.size,
        });
    }
    Ok(PhotoPackageInspection {
        ledger_kind,
        ledger_version,
        ledger_sha256,
        ledger_rows,
        total_photos,
        total_photo_bytes: i64::try_from(total_photo_bytes).unwrap_or(i64::MAX),
        ledger_bytes,
        rows,
        photos,
    })
}

// ---------------------------------------------------------------------------
// 只读预检
// ---------------------------------------------------------------------------

/// 轻量预检：只读 ZIP 中央目录、检查可由元数据判定的安全/限额，并流式哈希唯一 ledger。
///
/// 不解压或哈希图片、不写 staging/DB；图片格式/魔数/哈希/映射等需解压校验的部分交给完整导入。
pub fn preinspect_photo_package(path: &Path) -> Result<PhotoPackagePreinspection, StorageError> {
    let meta = std::fs::metadata(path).map_err(|_| pkg_err("invalid_zip", "无法读取 ZIP 文件"))?;
    if !meta.is_file() {
        return Err(pkg_err("invalid_zip", "导入包不是普通文件"));
    }
    if meta.len() > MAX_ZIP_BYTES {
        return Err(pkg_err("package_too_large", "ZIP 文件超过 64 MiB"));
    }
    let file = File::open(path).map_err(|_| pkg_err("invalid_zip", "无法打开 ZIP 文件"))?;
    let mut archive = ZipArchive::new(BufReader::new(file))
        .map_err(|_| pkg_err("invalid_zip", "不是有效的 ZIP 文件"))?;
    if archive.len() > MAX_ZIP_ENTRIES {
        return Err(pkg_err("too_many_entries", "ZIP 条目数超过上限"));
    }
    let entry_count = archive.len();
    let mut entries: Vec<EntryInfo> = Vec::with_capacity(entry_count);
    for index in 0..entry_count {
        let entry = archive
            .by_index_raw(index)
            .map_err(|_| pkg_err("invalid_zip", "读取 ZIP 条目元数据失败"))?;
        if entry.encrypted() {
            return Err(pkg_err("encrypted_zip", "不支持加密 ZIP"));
        }
        if let Some(mode) = entry.unix_mode() {
            if mode & 0o170000 == 0o120000 {
                return Err(pkg_err("unsafe_path", "ZIP 含符号链接条目"));
            }
        }
        let name = entry.name().to_string();
        let is_dir = entry.is_dir() || name.ends_with('/');
        entries.push(EntryInfo {
            name,
            is_dir,
            size: entry.size(),
            compressed_size: entry.compressed_size(),
        });
    }
    let mut seen_lower: HashMap<String, bool> = HashMap::new();
    let mut file_paths_lower: BTreeSet<String> = BTreeSet::new();
    let mut dir_paths_lower: BTreeSet<String> = BTreeSet::new();
    let mut ledger_entries: Vec<(PhotoLedgerKind, usize)> = Vec::new();
    let mut photos_csv_index: Option<usize> = None;
    let mut manifest_index: Option<usize> = None;
    let mut photo_files: Vec<usize> = Vec::new();
    for (index, entry) in entries.iter().enumerate() {
        if !validate_entry_path(&entry.name) {
            return Err(pkg_err("unsafe_path", "ZIP 条目路径不安全"));
        }
        let trimmed = entry.name.trim_end_matches('/');
        let lower = trimmed.to_lowercase();
        if seen_lower.contains_key(&lower) {
            return Err(pkg_err("duplicate_entry", "ZIP 存在重复或大小写冲突条目"));
        }
        seen_lower.insert(lower.clone(), entry.is_dir);
        if entry.is_dir {
            dir_paths_lower.insert(lower.clone());
        } else {
            file_paths_lower.insert(lower.clone());
        }
        let parts: Vec<&str> = trimmed.split('/').collect();
        if parts.len() > 1 {
            if parts[0] != "photos" {
                return Err(pkg_err(
                    "unsafe_path",
                    "顶层只允许白名单文件与 photos/ 目录",
                ));
            }
            if entry.is_dir {
                if trimmed.chars().count() > MAX_PHOTO_PATH_CHARS
                    || parts.len() > MAX_PHOTO_PATH_SEGMENTS
                {
                    return Err(pkg_err("unsafe_path", "photos/ 目录层级超限"));
                }
            } else {
                if !validate_photo_path(&entry.name) {
                    return Err(pkg_err("unsafe_path", "photos/ 下路径不安全"));
                }
                photo_files.push(index);
            }
            continue;
        }
        match trimmed {
            "photos" => {
                if !entry.is_dir {
                    return Err(pkg_err("unsafe_path", "photos 必须是目录"));
                }
            }
            "ledger.csv" => {
                if entry.is_dir {
                    return Err(pkg_err("unsafe_path", "ledger.csv 必须是文件"));
                }
                ledger_entries.push((PhotoLedgerKind::Csv, index));
            }
            "ledger.xlsx" => {
                if entry.is_dir {
                    return Err(pkg_err("unsafe_path", "ledger.xlsx 必须是文件"));
                }
                ledger_entries.push((PhotoLedgerKind::Xlsx, index));
            }
            "photos.csv" => {
                if entry.is_dir {
                    return Err(pkg_err("unsafe_path", "photos.csv 必须是文件"));
                }
                photos_csv_index = Some(index);
            }
            "export-manifest.json" => {
                if entry.is_dir {
                    return Err(pkg_err("unsafe_path", "export-manifest.json 必须是文件"));
                }
                manifest_index = Some(index);
            }
            _ => return Err(pkg_err("unsafe_path", "顶层包含白名单之外的文件或目录")),
        }
    }
    for dir_lower in &dir_paths_lower {
        if file_paths_lower.contains(dir_lower) {
            return Err(pkg_err("duplicate_entry", "ZIP 存在文件与目录路径冲突"));
        }
    }
    for file_lower in &file_paths_lower {
        let mut cursor = file_lower.as_str();
        while let Some((parent, _)) = cursor.rsplit_once('/') {
            if file_paths_lower.contains(parent) {
                return Err(pkg_err("duplicate_entry", "ZIP 存在文件与目录路径冲突"));
            }
            if seen_lower.get(parent).is_some_and(|is_dir| !*is_dir) {
                return Err(pkg_err("duplicate_entry", "ZIP 存在文件与目录路径冲突"));
            }
            cursor = parent;
        }
    }
    if ledger_entries.len() > 1 {
        return Err(pkg_err(
            "multiple_ledgers",
            "不能同时包含 ledger.csv 与 ledger.xlsx",
        ));
    }
    let Some((ledger_kind, ledger_index)) = ledger_entries.first().copied() else {
        return Err(pkg_err("missing_ledger", "缺少 ledger.csv 或 ledger.xlsx"));
    };
    let Some(photos_csv_index) = photos_csv_index else {
        return Err(pkg_err("missing_manifest", "缺少 photos.csv"));
    };
    if entries[ledger_index].size > MAX_LEDGER_BYTES {
        return Err(pkg_err("file_too_large", "ledger 条目超过大小上限"));
    }
    if entries[photos_csv_index].size > MAX_PHOTOS_CSV_BYTES {
        return Err(pkg_err("file_too_large", "photos.csv 条目超过大小上限"));
    }
    if let Some(index) = manifest_index {
        if entries[index].size > MAX_MANIFEST_BYTES {
            return Err(pkg_err(
                "invalid_export_manifest",
                "export-manifest.json 超过大小上限",
            ));
        }
    }
    if photo_files.len() > MAX_PHOTOS {
        return Err(pkg_err("too_many_photos", "随包图片数超过 2000"));
    }
    let mut total_uncompressed_bytes = 0u64;
    for index in &photo_files {
        let entry = &entries[*index];
        if entry.size > MAX_PHOTO_BYTES {
            return Err(pkg_err("photo_too_large", "单张图片超过 8 MiB"));
        }
        total_uncompressed_bytes = total_uncompressed_bytes.saturating_add(entry.size);
        if total_uncompressed_bytes > MAX_PHOTOS_TOTAL_BYTES {
            return Err(pkg_err("package_too_large", "图片解压总字节超过 128 MiB"));
        }
        check_photo_ratio(entry.size, entry.compressed_size)?;
    }
    let declared_ledger_size = entries[ledger_index].size;
    let mut ledger = archive
        .by_index(ledger_index)
        .map_err(|_| pkg_err("invalid_zip", "无法读取 ZIP 条目"))?;
    let mut hasher = Sha256::new();
    let mut buf = [0u8; 64 * 1024];
    let mut ledger_bytes = 0u64;
    let mut ledger_buffer: Vec<u8> = Vec::new();
    loop {
        let n = ledger
            .read(&mut buf)
            .map_err(|_| pkg_err("invalid_zip", "解压条目失败"))?;
        if n == 0 {
            break;
        }
        ledger_bytes = ledger_bytes.saturating_add(n as u64);
        if ledger_bytes > MAX_LEDGER_BYTES {
            return Err(pkg_err("file_too_large", "ledger 条目超过大小上限"));
        }
        ledger_buffer.extend_from_slice(&buf[..n]);
        hasher.update(&buf[..n]);
    }
    if ledger_bytes != declared_ledger_size {
        return Err(pkg_err("invalid_zip", "条目声明大小与实际字节不符"));
    }
    let digest = hasher.finalize();
    let mut ledger_sha256 = String::with_capacity(64);
    for b in digest {
        use std::fmt::Write;
        let _ = write!(&mut ledger_sha256, "{b:02x}");
    }
    let (ledger_version, ordinary_rows) = match parse_versioned_ledger(ledger_kind, &ledger_buffer)
    {
        Ok((LedgerVersion::V2, rows)) => (LedgerVersion::V2, Some(v2_ordinary_data_rows(&rows))),
        Ok((LedgerVersion::V1, _)) => (LedgerVersion::V1, None),
        Err(_) => (LedgerVersion::V1, None),
    };
    Ok(PhotoPackagePreinspection {
        ledger_kind,
        ledger_version,
        ledger_sha256,
        total_photos: i64::try_from(photo_files.len()).unwrap_or(i64::MAX),
        total_uncompressed_bytes: i64::try_from(total_uncompressed_bytes).unwrap_or(i64::MAX),
        ordinary_rows,
    })
}

/// 只读校验图文包（不写文件/不触碰 DB），返回摘要。
pub fn inspect_photo_package(path: &Path) -> Result<PhotoPackageInspection, StorageError> {
    validate_package(path, None, &PhotoImportHooks::default())
}

/// 只读预检：校验包（与导入同一口径）并计算当前书既有批次的补图冲突摘要。
pub fn probe_photo_package(
    conn: &Connection,
    book_id: i64,
    path: &Path,
) -> Result<PhotoImportProbe, StorageError> {
    let inspection = inspect_photo_package(path)?;
    probe_package_summary(conn, book_id, &inspection)
}

/// 由已校验摘要计算补图冲突摘要（只读；不信任 export-manifest 中的数组）。
pub fn probe_package_summary(
    conn: &Connection,
    book_id: i64,
    inspection: &PhotoPackageInspection,
) -> Result<PhotoImportProbe, StorageError> {
    let pre = PhotoPackagePreinspection {
        ledger_kind: inspection.ledger_kind,
        ledger_version: inspection.ledger_version,
        ledger_sha256: inspection.ledger_sha256.clone(),
        total_photos: inspection.total_photos,
        total_uncompressed_bytes: inspection.total_photo_bytes,
        ordinary_rows: match inspection.ledger_version {
            LedgerVersion::V1 => None,
            LedgerVersion::V2 => Some(v2_ordinary_data_rows(&inspection.rows)),
        },
    };
    probe_preinspection_summary(conn, book_id, &pre)
}

/// 由轻量预检摘要计算补图冲突摘要（只读；供 begin 短预检复用）。
pub fn probe_preinspection_summary(
    conn: &Connection,
    book_id: i64,
    pre: &PhotoPackagePreinspection,
) -> Result<PhotoImportProbe, StorageError> {
    let mut probe = PhotoImportProbe {
        total_photos: pre.total_photos,
        total_uncompressed_bytes: pre.total_uncompressed_bytes,
        ..Default::default()
    };
    let fp_key = fingerprint_key(book_id, &pre.ledger_sha256);
    let Some(batch_id) = find_active_import_batch(conn, book_id, &fp_key)? else {
        return Ok(probe);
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
        return Ok(probe);
    };
    let details = load_batch_details(conn, book_id, batch_id)?;
    probe.supplement_target_batch_id = batch_id;
    probe.supplement_target_row_count = i64::try_from(details.len()).unwrap_or(i64::MAX);
    probe.supplement_target_file_name = file_name;
    probe.supplement_target_imported_at_ms = created_ms;
    match pre.ordinary_rows.as_deref() {
        Some(ordinary) => {
            // v2：仅前 ordinary.len() 个批次明细为普通行（按文件顺序），退款行不参与冲突统计。
            for (index, data_row) in ordinary.iter().enumerate() {
                let Some((_detail_id, img_json, _deleted)) = details.get(index) else {
                    break;
                };
                let analysis = analyze_img_json(img_json.as_deref());
                if analysis.valid_count > 0 {
                    probe.conflict_rows += 1;
                    if probe.conflict_items.len() < MAX_CONFLICT_ITEMS {
                        probe.conflict_items.push(PhotoImportConflictRow {
                            data_row: *data_row,
                            existing_photo_count: analysis.valid_count,
                        });
                    }
                }
                if analysis.invalid {
                    probe.invalid_img_rows += 1;
                }
            }
        }
        None => {
            for (index, (_detail_id, img_json, _deleted)) in details.iter().enumerate() {
                let analysis = analyze_img_json(img_json.as_deref());
                let data_row = i64::try_from(index + 1).unwrap_or(i64::MAX);
                if analysis.valid_count > 0 {
                    probe.conflict_rows += 1;
                    if probe.conflict_items.len() < MAX_CONFLICT_ITEMS {
                        probe.conflict_items.push(PhotoImportConflictRow {
                            data_row,
                            existing_photo_count: analysis.valid_count,
                        });
                    }
                }
                if analysis.invalid {
                    probe.invalid_img_rows += 1;
                }
            }
        }
    }
    Ok(probe)
}

pub(crate) fn load_batch_details(
    conn: &Connection,
    book_id: i64,
    batch_id: i64,
) -> Result<Vec<(i64, Option<String>, bool)>, StorageError> {
    let mut stmt = conn.prepare(
        "SELECT id, img_json, deleted FROM details
         WHERE import_batch_id = ?1 AND book_id = ?2
         ORDER BY id ASC",
    )?;
    let rows = stmt.query_map(rusqlite::params![batch_id, book_id], |row| {
        Ok((
            row.get::<_, i64>(0)?,
            row.get::<_, Option<String>>(1)?,
            row.get::<_, i64>(2)? != 0,
        ))
    })?;
    let mut out = Vec::new();
    for row in rows {
        out.push(row?);
    }
    Ok(out)
}

// ---------------------------------------------------------------------------
// 锁外 staging
// ---------------------------------------------------------------------------

/// 锁外阶段：校验图文包并把图片流式写入 `<photo_root>/.import-staging/<session_id>/`。
///
/// 不接触 DB/写门；失败/取消会清理 staging。成功返回的 [`StagedPhotoPackage`] 交给
/// [`apply_staged_photo_package`] 在最终短临界区落位。
pub fn stage_photo_package(
    package_path: &Path,
    opts: &PhotoImportOptions,
    hooks: &PhotoImportHooks<'_>,
) -> Result<StagedPhotoPackage, StorageError> {
    if opts.session_id <= 0 {
        return Err(StorageError::Invalid("导入会话编号必须为正数".into()));
    }
    let generation_snapshot = match current_generation_state(&opts.photo_root) {
        CurrentGenerationState::Valid(name) => Some(name),
        CurrentGenerationState::Missing | CurrentGenerationState::Empty => None,
        CurrentGenerationState::Invalid => {
            return Err(pkg_err(
                "invalid_current_generation",
                "CURRENT 照片代名非法",
            ));
        }
    };
    let staging_dir = opts
        .photo_root
        .join(IMPORT_STAGING_DIR)
        .join(opts.session_id.to_string());
    if staging_dir.exists() {
        std::fs::remove_dir_all(&staging_dir)
            .map_err(|_| pkg_err("photo_storage_error", "清理旧 staging 目录失败"))?;
    }
    let inspection = match validate_package(package_path, Some(&staging_dir), hooks) {
        Ok(inspection) => inspection,
        Err(err) => {
            let _ = std::fs::remove_dir_all(&staging_dir);
            return Err(err);
        }
    };
    let required = inspection
        .total_photo_bytes
        .saturating_add(SPACE_RESERVED_BYTES);
    if opts.available_bytes < required {
        let _ = std::fs::remove_dir_all(&staging_dir);
        return Err(pkg_err("insufficient_space", "可用空间不足"));
    }
    Ok(StagedPhotoPackage {
        inspection,
        session_id: opts.session_id,
        staging_dir,
        generation_snapshot,
        defused: false,
    })
}

// ---------------------------------------------------------------------------
// 最终短临界区：落位 + 单事务提交
// ---------------------------------------------------------------------------

struct SupplementTarget {
    batch_id: i64,
    details: Vec<(i64, Option<String>, bool)>,
}

fn resolve_supplement_target(
    conn: &Connection,
    book_id: i64,
    ledger_sha256: &str,
    ledger_rows: i64,
) -> Result<SupplementTarget, StorageError> {
    let fp_key = fingerprint_key(book_id, ledger_sha256);
    let Some(batch_id) = find_active_import_batch(conn, book_id, &fp_key)? else {
        return Err(pkg_err(
            "supplement_batch_not_found",
            "没有来源指纹一致的活跃既有批次",
        ));
    };
    let imported: i64 = conn
        .query_row(
            "SELECT imported FROM import_batches
             WHERE id = ?1 AND book_id = ?2 AND deleted = 0 AND status = 1",
            rusqlite::params![batch_id, book_id],
            |row| row.get(0),
        )
        .optional()?
        .ok_or_else(|| pkg_err("supplement_batch_not_found", "既有批次不存在或已撤销"))?;
    let details = load_batch_details(conn, book_id, batch_id)?;
    if i64::try_from(details.len()).unwrap_or(i64::MAX) != imported
        || details.len() != usize::try_from(ledger_rows).unwrap_or(usize::MAX)
    {
        return Err(pkg_err(
            "supplement_batch_modified",
            "既有批次明细数与原导入不一致",
        ));
    }
    if details.iter().any(|(_, _, deleted)| *deleted) {
        return Err(pkg_err(
            "supplement_batch_modified",
            "既有批次明细被软删/移入回收站",
        ));
    }
    let detail_ids: Vec<i64> = details.iter().map(|(id, _, _)| *id).collect();
    let mut modified = false;
    for id in &detail_ids {
        let row: Option<(Option<i64>, Option<i64>)> = conn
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
        let mut stmt = conn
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
        let mut stmt = conn
            .prepare("SELECT 1 FROM details WHERE book_id = ?1 AND merged_into_id = ?2 LIMIT 1")?;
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
        return Err(pkg_err(
            "supplement_batch_modified",
            "既有批次明细已被拆分/合并",
        ));
    }
    Ok(SupplementTarget { batch_id, details })
}

fn unique_photo_files(inspection: &PhotoPackageInspection) -> Vec<PackagePhotoRef> {
    let mut seen: BTreeSet<(String, String)> = BTreeSet::new();
    let mut out = Vec::new();
    for photo in &inspection.photos {
        let key = (photo.sha256.clone(), photo.ext.clone());
        if seen.insert(key) {
            out.push(photo.clone());
        }
    }
    out
}

fn build_img_jsons(
    inspection: &PhotoPackageInspection,
    book_id: i64,
    row_count: usize,
    ordinary_rows: Option<&[i64]>,
    supplement: bool,
) -> Vec<Option<String>> {
    let mut per_row: BTreeMap<i64, Vec<String>> = BTreeMap::new();
    for photo in &inspection.photos {
        let key = format!("book_{book_id}/import_{}.{}", photo.sha256, photo.ext);
        per_row.entry(photo.data_row).or_default().push(key);
    }
    let data_rows: Vec<i64> = match ordinary_rows {
        Some(ordinary) => ordinary.to_vec(),
        None => (0..row_count)
            .filter_map(|index| i64::try_from(index + 1).ok())
            .collect(),
    };
    let mut out = Vec::with_capacity(data_rows.len());
    for data_row in data_rows {
        let keys = per_row.get(&data_row);
        if supplement && keys.is_none_or(|k| k.is_empty()) {
            // 补图模式：空映射行不处理。
            out.push(None);
        } else {
            out.push(encode_img_json(keys.map(Vec::as_slice).unwrap_or(&[])));
        }
    }
    out
}

enum PreparedStage {
    V1(PreparedImport),
    V2(PreparedV2Import),
}

impl PreparedStage {
    fn total(&self) -> i64 {
        match self {
            PreparedStage::V1(prepared) => prepared.total(),
            PreparedStage::V2(prepared) => prepared.total(),
        }
    }

    fn has_errors(&self) -> bool {
        match self {
            PreparedStage::V1(prepared) => prepared.has_errors(),
            PreparedStage::V2(prepared) => prepared.has_errors(),
        }
    }

    fn error_count(&self) -> usize {
        match self {
            PreparedStage::V1(prepared) => prepared.error_count(),
            PreparedStage::V2(prepared) => prepared.error_count(),
        }
    }

    fn issues(&self) -> &[RowIssue] {
        match self {
            PreparedStage::V1(prepared) => prepared.issues(),
            PreparedStage::V2(prepared) => prepared.issues(),
        }
    }
}

/// 最终短临界区：调用方必须已持有 `CONN` 锁与写门（单次 `with_writable_book_resolved_gate`）。
///
/// 复检重复指纹/补图批次与冲突、核对 `CURRENT` 代数，取照片代写锁后原子落位并提交；
/// 失败/取消自动清理 staging 与本次新落位文件（复用既有文件保留）。
pub fn apply_staged_photo_package(
    conn: &Connection,
    book_id: i64,
    opts: &PhotoImportOptions,
    mut staged: StagedPhotoPackage,
    hooks: &PhotoImportHooks<'_>,
) -> Result<PhotoImportReport, StorageError> {
    let source_file_name = sanitize_source_file_name(&opts.source_file_name);
    let tabular_opts = TabularImportOptions {
        source: staged.inspection.ledger_kind.source(),
        err_prefix: staged.inspection.ledger_kind.err_prefix(),
        file_name: source_file_name.clone(),
        utc_offset_ms: opts.utc_offset_ms,
        now_ms: opts.now_ms,
        allow_duplicate: match opts.mode {
            PhotoImportMode::New => opts.allow_duplicate,
            PhotoImportMode::SupplementExisting => true,
        },
    };
    let ledger_rows = staged.inspection.ledger_rows;
    let ledger_version = staged.inspection.ledger_version;
    let ordinary_rows: Option<Vec<i64>> = match ledger_version {
        LedgerVersion::V1 => None,
        LedgerVersion::V2 => Some(v2_ordinary_data_rows(&staged.inspection.rows)),
    };
    // 补图：先确认目标批次（不存在/被改动/已有图片均为包级拒绝）。
    let supplement_target = match opts.mode {
        PhotoImportMode::New => None,
        PhotoImportMode::SupplementExisting => Some(resolve_supplement_target(
            conn,
            book_id,
            &staged.inspection.ledger_sha256,
            staged.inspection.ledger_rows,
        )?),
    };
    if let Some(target) = &supplement_target {
        let target_details = match ordinary_rows.as_deref() {
            Some(ordinary) => &target.details[..ordinary.len().min(target.details.len())],
            None => target.details.as_slice(),
        };
        for (_id, img_json, _) in target_details {
            let analysis = analyze_img_json(img_json.as_deref());
            if analysis.valid_count > 0 || analysis.invalid {
                return Err(pkg_err(
                    "supplement_target_has_photos",
                    "目标批次已有图片或图片记录异常，不能补图",
                ));
            }
        }
    }
    // 行级校验/映射只做一次（同一连接锁/写门内，防 TOCTOU）。
    let rows = std::mem::take(&mut staged.inspection.rows);
    let prepared = match ledger_version {
        LedgerVersion::V1 => PreparedStage::V1(prepare_commit(
            conn,
            book_id,
            &staged.inspection.ledger_bytes,
            rows,
            &tabular_opts,
        )?),
        LedgerVersion::V2 => {
            let prepared = match opts.mode {
                PhotoImportMode::New => prepare_v2_commit(
                    conn,
                    book_id,
                    &staged.inspection.ledger_bytes,
                    rows,
                    &tabular_opts,
                )?,
                PhotoImportMode::SupplementExisting => prepare_v2_commit_for_photo_supplement(
                    conn,
                    book_id,
                    &staged.inspection.ledger_bytes,
                    rows,
                    &tabular_opts,
                )?,
            };
            PreparedStage::V2(prepared)
        }
    };
    if prepared.total() == 0 {
        return Err(pkg_err("no_ledger_rows", "标准账单没有数据行"));
    }
    if prepared.has_errors() {
        let report = PhotoImportReport {
            total: prepared.total(),
            imported: 0,
            skipped: prepared.error_count() as i64,
            batch_id: 0,
            issues: prepared.issues().to_vec(),
            photos_linked: 0,
            photos_written: 0,
            photos_reused: 0,
            mode: opts.mode,
            affected_rows: 0,
            supplemented_batch_id: supplement_target
                .as_ref()
                .map_or(0, |target| target.batch_id),
            supplement_id: 0,
        };
        // 行级错误整单拒绝：staging 由 Drop 清理，零 DB/最终文件写入。
        return Ok(report);
    }
    if hooks.canceled() {
        return Err(pkg_err("canceled", "导入已取消"));
    }
    // 计算目标明细与待写 img_json（v2 仅普通行，与 v2 入库普通行顺序一致）。
    let row_count = usize::try_from(ledger_rows).unwrap_or(0);
    let img_jsons = match opts.mode {
        PhotoImportMode::New => build_img_jsons(
            &staged.inspection,
            book_id,
            row_count,
            ordinary_rows.as_deref(),
            false,
        ),
        PhotoImportMode::SupplementExisting => {
            if supplement_target.is_none() {
                return Err(pkg_err("supplement_batch_not_found", "补图目标缺失"));
            }
            build_img_jsons(
                &staged.inspection,
                book_id,
                row_count,
                ordinary_rows.as_deref(),
                true,
            )
        }
    };
    // 图片落位准备（去重后的唯一内容文件）。
    let unique_files = unique_photo_files(&staged.inspection);
    let mut newly_placed = PlacedFilesGuard::new();
    let mut photos_written = 0i64;
    let mut photos_reused = 0i64;
    let photos_linked = i64::try_from(staged.inspection.photos.len()).unwrap_or(i64::MAX);

    let apply_result: Result<PhotoImportReport, StorageError> = (|| {
        let mut photos_dir: Option<PathBuf> = None;
        let mut expected_generation: Option<String> = None;
        if !unique_files.is_empty() {
            // CURRENT 代必须先于照片锁核对/建立（ensure 内部自己取锁；此时尚未持照片锁）。
            if let Some(pinned) = &staged.generation_snapshot {
                match current_generation_state(&opts.photo_root) {
                    CurrentGenerationState::Valid(current) if current == *pinned => {}
                    _ => {
                        return Err(pkg_err(
                            "current_generation_changed",
                            "当前照片代在导入期间发生变化",
                        ));
                    }
                }
            }
            let resolved = match ensure_current_photos_dir(&opts.photo_root, opts.now_ms) {
                Ok(dir) => dir,
                Err(StorageError::Invalid(msg)) if msg.contains("照片代名非法") => {
                    return Err(pkg_err(
                        "invalid_current_generation",
                        "CURRENT 照片代名非法",
                    ));
                }
                Err(_) => {
                    return Err(pkg_err("photo_storage_error", "准备当前照片代失败"));
                }
            };
            let resolved_generation = resolved
                .parent()
                .and_then(|gen_dir| gen_dir.file_name())
                .map(|name| name.to_string_lossy().into_owned());
            if let Some(pinned) = &staged.generation_snapshot {
                if resolved_generation.as_deref() != Some(pinned.as_str()) {
                    return Err(pkg_err(
                        "current_generation_changed",
                        "当前照片代在导入期间发生变化",
                    ));
                }
            }
            expected_generation = resolved_generation;
            photos_dir = Some(resolved);
            // 清理同书旧孤儿（不删活跃会话文件；本项目 staging 受保护）。
            let protection = ImportOrphanProtection {
                active_created_keys: BTreeSet::new(),
                active_staging_sessions: [staged.session_id].into_iter().collect(),
            };
            let _ =
                prune_import_orphans(conn, &opts.photo_root, book_id, opts.now_ms, &protection)?;
        }
        // 取照片代写锁后：复核代数、原子落位，并保持到短事务提交完成。
        let _generation_lock = if photos_dir.is_some() {
            Some(lock_current_generation())
        } else {
            None
        };
        if let Some(expected) = &expected_generation {
            let current = current_generation_name(&opts.photo_root);
            if current.as_deref() != Some(expected.as_str()) {
                return Err(pkg_err(
                    "current_generation_changed",
                    "当前照片代在导入期间发生变化",
                ));
            }
        }
        if let Some(photos_dir) = &photos_dir {
            let final_dir = photos_dir.join(format!("book_{book_id}"));
            for photo in &unique_files {
                if hooks.canceled() {
                    return Err(pkg_err("canceled", "导入已取消"));
                }
                let final_name = format!("import_{}.{}", photo.sha256, photo.ext);
                let staged_path = staged
                    .staging_dir
                    .join(format!("{}.{}", photo.sha256, photo.ext));
                match place_staged_atomic(&staged_path, &photo.sha256, &final_dir, &final_name) {
                    Ok(PlaceOutcome::New) => {
                        photos_written += 1;
                        newly_placed.track(final_dir.join(final_name));
                        #[cfg(test)]
                        {
                            let panic_now =
                                PANIC_AFTER_FIRST_PLACE.with(|flag| flag.replace(false));
                            if panic_now {
                                panic!("forced panic after placing photo before commit");
                            }
                        }
                    }
                    Ok(PlaceOutcome::Reused) => {
                        photos_reused += 1;
                    }
                    Err(err) => return Err(err),
                }
            }
        }
        if hooks.canceled() {
            return Err(pkg_err("canceled", "导入已取消"));
        }
        // 同一短 SQLite 写事务提交（落位后立即提交；失败回滚并删新文件）。
        let tx = conn.unchecked_transaction()?;
        // v13 增量审计表：只在真正写入时幂等补齐（行级错误/拒绝路径零 DB 变更）。
        ensure_photo_supplement_schema(&tx)?;
        let report = match opts.mode {
            PhotoImportMode::New => {
                let import_report = match prepared {
                    PreparedStage::V1(prepared) => apply_prepared_commit_in_tx(
                        &tx,
                        book_id,
                        prepared,
                        &tabular_opts,
                        Some(&img_jsons),
                    )?,
                    PreparedStage::V2(prepared) => apply_v2_commit_in_tx(
                        &tx,
                        book_id,
                        prepared,
                        &tabular_opts,
                        Some(&img_jsons),
                    )?,
                };
                PhotoImportReport {
                    total: import_report.total,
                    imported: import_report.imported,
                    skipped: import_report.skipped,
                    batch_id: import_report.batch_id,
                    issues: import_report.issues,
                    photos_linked,
                    photos_written,
                    photos_reused,
                    mode: PhotoImportMode::New,
                    affected_rows: import_report.imported,
                    supplemented_batch_id: 0,
                    supplement_id: 0,
                }
            }
            PhotoImportMode::SupplementExisting => {
                let Some(target) = &supplement_target else {
                    return Err(pkg_err("supplement_batch_not_found", "补图目标缺失"));
                };
                let target_ordinary_details = match ordinary_rows.as_deref() {
                    Some(ordinary) => &target.details[..ordinary.len().min(target.details.len())],
                    None => target.details.as_slice(),
                };
                // 复检目标行仍未出现图片/异常（prepare 后事务前同一连接锁下再次确认）。
                for (detail_id, img_json, _) in target_ordinary_details {
                    let current: Option<Option<String>> = tx
                        .query_row(
                            "SELECT img_json FROM details WHERE id = ?1 AND book_id = ?2 AND deleted = 0",
                            rusqlite::params![detail_id, book_id],
                            |row| row.get(0),
                        )
                        .optional()?;
                    let Some(current_json) = current else {
                        return Err(pkg_err("supplement_batch_modified", "目标批次明细被改动"));
                    };
                    if current_json.as_deref() != img_json.as_deref() {
                        return Err(pkg_err(
                            "supplement_target_has_photos",
                            "目标批次已有图片或图片记录异常，不能补图",
                        ));
                    }
                    let analysis = analyze_img_json(current_json.as_deref());
                    if analysis.valid_count > 0 || analysis.invalid {
                        return Err(pkg_err(
                            "supplement_target_has_photos",
                            "目标批次已有图片或图片记录异常，不能补图",
                        ));
                    }
                }
                let mut affected_rows = 0i64;
                let mut updates: Vec<(i64, Option<String>, Vec<String>)> = Vec::new();
                for (index, (detail_id, _old, _)) in target_ordinary_details.iter().enumerate() {
                    let Some(Some(new_json)) = img_jsons.get(index) else {
                        continue;
                    };
                    let keys: Vec<String> = parse_photo_refs(Some(new_json))
                        .into_iter()
                        .filter_map(|raw| photo_key_of(&raw))
                        .collect();
                    if keys.is_empty() {
                        continue;
                    }
                    affected_rows += 1;
                    updates.push((*detail_id, Some(new_json.clone()), keys));
                }
                let stored_source_name = source_file_name.clone();
                tx.execute(
                    "INSERT INTO photo_supplement_ops
                        (batch_id, book_id, created_at_ms, affected_rows, source_file_name, undone_at_ms)
                     VALUES (?1, ?2, ?3, ?4, ?5, NULL)",
                    rusqlite::params![
                        target.batch_id,
                        book_id,
                        opts.now_ms,
                        affected_rows,
                        stored_source_name
                    ],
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
                PhotoImportReport {
                    total: prepared.total(),
                    imported: 0,
                    skipped: 0,
                    batch_id: 0,
                    issues: Vec::new(),
                    photos_linked,
                    photos_written,
                    photos_reused,
                    mode: PhotoImportMode::SupplementExisting,
                    affected_rows,
                    supplemented_batch_id: target.batch_id,
                    supplement_id,
                }
            }
        };
        tx.commit()?;
        newly_placed.disarm();
        Ok(report)
    })();
    match apply_result {
        Ok(report) => {
            // 提交成功后清理 staging（落位文件已移出或复用，剩余空目录/同内容副本删除）。
            let _ = std::fs::remove_dir_all(&staged.staging_dir);
            staged.defused = true;
            Ok(report)
        }
        Err(err) => {
            // 任何失败：回滚由事务守卫完成（未提交），RAII 守卫删除本次新落位文件；复用既有不删。
            drop(newly_placed);
            let _ = std::fs::remove_dir_all(&staged.staging_dir);
            staged.defused = true;
            Err(err)
        }
    }
}

/// 记录本次新落位的最终照片文件；未提交即失败或 panic 时由 `Drop` 清理。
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

#[cfg(test)]
thread_local! {
    static PANIC_AFTER_FIRST_PLACE: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
}

// ---------------------------------------------------------------------------
// 补图审计列表 / 撤销
// ---------------------------------------------------------------------------

fn photo_supplement_tables_exist(conn: &Connection) -> Result<bool, StorageError> {
    let count: i64 = conn.query_row(
        "SELECT COUNT(*) FROM sqlite_master
         WHERE type = 'table' AND name IN ('photo_supplement_ops', 'photo_supplement_items')",
        [],
        |row| row.get(0),
    )?;
    Ok(count == 2)
}

/// 列出某批次全部补图记录（含已撤销；只读）。
///
/// 批次不存在返回 `supplement_batch_not_found`；批次属于其他账本返回
/// `supplement_cross_book`。
pub fn list_photo_supplements(
    conn: &Connection,
    current_book_id: i64,
    batch_id: i64,
) -> Result<Vec<PhotoSupplementRecord>, StorageError> {
    let batch_book: Option<i64> = conn
        .query_row(
            "SELECT book_id FROM import_batches WHERE id = ?1",
            [batch_id],
            |row| row.get(0),
        )
        .optional()?;
    let Some(batch_book) = batch_book else {
        return Err(pkg_err("supplement_batch_not_found", "导入批次不存在"));
    };
    if batch_book != current_book_id {
        return Err(pkg_err("supplement_cross_book", "导入批次属于其他账本"));
    }
    if !photo_supplement_tables_exist(conn)? {
        return Ok(Vec::new());
    }
    let mut stmt = conn.prepare(
        "SELECT id, batch_id, created_at_ms, affected_rows, source_file_name, undone_at_ms
         FROM photo_supplement_ops WHERE batch_id = ?1 ORDER BY id ASC",
    )?;
    let rows = stmt.query_map([batch_id], |row| {
        Ok(PhotoSupplementRecord {
            supplement_id: row.get(0)?,
            batch_id: row.get(1)?,
            created_at_ms: row.get(2)?,
            affected_rows: row.get(3)?,
            source_file_name: row.get(4)?,
            undone_at_ms: row.get(5)?,
        })
    })?;
    let mut out = Vec::new();
    for row in rows {
        out.push(row?);
    }
    Ok(out)
}

/// 撤销一次补图：仅移除该次补图新增的 `img_json` 键（保留原键/其他补图），写
/// `undone_at_ms=now_ms`（审计保留），提交后删除不再被任何明细/头像引用的本次新增文件。
///
/// 调用方须已持写门/连接锁；函数内部在提交后取照片代写锁清理文件。
pub fn undo_photo_supplement(
    conn: &Connection,
    current_book_id: i64,
    photo_root: &Path,
    supplement_id: i64,
    now_ms: i64,
) -> Result<PhotoImportUndoReport, StorageError> {
    if !photo_supplement_tables_exist(conn)? {
        return Err(pkg_err("supplement_not_found", "补图记录不存在"));
    }
    let op: Option<(i64, i64, Option<i64>)> = conn
        .query_row(
            "SELECT batch_id, book_id, undone_at_ms FROM photo_supplement_ops WHERE id = ?1",
            [supplement_id],
            |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
        )
        .optional()?;
    let Some((batch_id, book_id, undone_at_ms)) = op else {
        return Err(pkg_err("supplement_not_found", "补图记录不存在"));
    };
    if book_id != current_book_id {
        return Err(pkg_err("supplement_cross_book", "补图记录属于其他账本"));
    }
    if undone_at_ms.is_some() {
        return Err(pkg_err("supplement_already_undone", "本次补图已撤销"));
    }
    let mut stmt = conn.prepare(
        "SELECT detail_id, photo_key FROM photo_supplement_items
         WHERE supplement_id = ?1 ORDER BY detail_id ASC, photo_key ASC",
    )?;
    let items: Vec<(i64, String)> = stmt
        .query_map([supplement_id], |row| Ok((row.get(0)?, row.get(1)?)))?
        .collect::<Result<Vec<_>, _>>()?;
    let mut keys_by_detail: BTreeMap<i64, BTreeSet<String>> = BTreeMap::new();
    for (detail_id, key) in &items {
        keys_by_detail
            .entry(*detail_id)
            .or_default()
            .insert(key.clone());
    }
    let mut all_item_keys: BTreeSet<String> = BTreeSet::new();
    for key in keys_by_detail.values().flatten() {
        all_item_keys.insert(key.clone());
    }
    let mut removed_keys = 0i64;
    let mut affected_rows = 0i64;
    let tx = conn.unchecked_transaction()?;
    let shared_keys: BTreeSet<(i64, String)> = {
        let mut stmt = tx.prepare(
            "SELECT i.detail_id, i.photo_key
             FROM photo_supplement_items i
             JOIN photo_supplement_ops o ON o.id = i.supplement_id
             WHERE i.supplement_id <> ?1 AND o.undone_at_ms IS NULL",
        )?;
        let rows = stmt.query_map([supplement_id], |row| Ok((row.get(0)?, row.get(1)?)))?;
        let mut out = BTreeSet::new();
        for row in rows {
            out.insert(row?);
        }
        out
    };
    for (detail_id, keys) in &keys_by_detail {
        let detail: Option<(i64, Option<String>, Option<i64>)> = tx
            .query_row(
                "SELECT book_id, img_json, import_batch_id FROM details WHERE id = ?1",
                [detail_id],
                |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
            )
            .optional()?;
        let Some((detail_book_id, img_json, detail_batch_id)) = detail else {
            return Err(pkg_err(
                "supplement_batch_modified",
                "明细已不存在，无法安全撤销",
            ));
        };
        if detail_book_id != book_id {
            return Err(pkg_err("supplement_cross_book", "明细属于其他账本"));
        }
        if detail_batch_id != Some(batch_id) {
            return Err(pkg_err(
                "supplement_batch_modified",
                "明细已不属于该补图批次，无法安全撤销",
            ));
        }
        let Some(text) = img_json.as_deref() else {
            return Err(pkg_err(
                "supplement_batch_modified",
                "明细图片记录已被人工修改，为保护内容未撤销",
            ));
        };
        // 解析当前 img_json（保留原顺序与原始串；结构损坏/键被人工移除则保护性失败）。
        let Some(current_keys) = strict_img_json_strings(text) else {
            return Err(pkg_err(
                "supplement_batch_modified",
                "明细图片记录已被人工修改，为保护内容未撤销",
            ));
        };
        let mut found_any = false;
        let mut removed_in_row = false;
        let mut remaining: Vec<String> = Vec::with_capacity(current_keys.len());
        for raw in current_keys {
            let normalized = photo_key_of(&raw);
            if normalized.as_ref().is_some_and(|key| keys.contains(key)) {
                found_any = true;
                if normalized
                    .as_ref()
                    .is_some_and(|key| shared_keys.contains(&(*detail_id, key.clone())))
                {
                    remaining.push(raw);
                } else {
                    removed_keys += 1;
                    removed_in_row = true;
                }
            } else {
                remaining.push(raw);
            }
        }
        if !found_any {
            return Err(pkg_err(
                "supplement_batch_modified",
                "本次补图新增的图片键已被人工移除，为保护内容未撤销",
            ));
        }
        if removed_in_row {
            let new_json = encode_img_json(&remaining);
            tx.execute(
                "UPDATE details SET img_json = ?1 WHERE id = ?2 AND book_id = ?3",
                rusqlite::params![new_json, detail_id, book_id],
            )?;
            affected_rows += 1;
        }
    }
    tx.execute(
        "UPDATE photo_supplement_ops SET undone_at_ms = ?1 WHERE id = ?2",
        rusqlite::params![now_ms, supplement_id],
    )?;
    // 提交前在同一事务视图里复检仍有引用的键（含软删/回收站/成员头像）。
    let (refs, _legacy) = all_referenced_keys(&tx)?;
    let deletable_keys: Vec<String> = all_item_keys
        .into_iter()
        .filter(|key| !refs.contains_key(key))
        .collect();
    tx.commit()?;
    // 提交后删除无引用的本次新增文件（仅内容寻址导入文件名；当前代内）。
    let mut removed_files = 0i64;
    if !deletable_keys.is_empty() {
        let _gen = lock_current_generation();
        if let Some(photos_dir) = current_photos_dir(photo_root) {
            for key in &deletable_keys {
                let book_prefix = format!("book_{book_id}/");
                let Some(file_name) = key.strip_prefix(&book_prefix) else {
                    continue;
                };
                if !is_import_file_stem(file_name) {
                    continue;
                }
                let path = photos_dir.join(book_prefix).join(file_name);
                match std::fs::remove_file(&path) {
                    Ok(()) => removed_files += 1,
                    Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
                    Err(error) => {
                        return Err(pkg_err(
                            "photo_storage_error",
                            &format!("删除无引用补图文件失败: {}", error.kind()),
                        ));
                    }
                }
            }
        }
    }
    Ok(PhotoImportUndoReport {
        supplement_id,
        affected_rows,
        removed_keys,
        removed_files,
    })
}

fn is_import_file_stem(file_name: &str) -> bool {
    let Some(rest) = file_name.strip_prefix("import_") else {
        return false;
    };
    let Some((stem, ext)) = rest.rsplit_once('.') else {
        return false;
    };
    matches!(ext, "jpg" | "png" | "webp")
        && stem.len() == 64
        && stem
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

/// 严格解析 `img_json` 为原始字符串数组；仅接受 `{"s":["..."]}`（结构损坏返回 None）。
fn strict_img_json_strings(text: &str) -> Option<Vec<String>> {
    let strict_json::Value::Obj(fields) = strict_json::parse(text)? else {
        return None;
    };
    if fields.len() != 1 || fields.first().map(|(k, _)| k.as_str()) != Some("s") {
        return None;
    }
    let Some((_, strict_json::Value::Arr(items))) = fields.first() else {
        return None;
    };
    let mut out = Vec::with_capacity(items.len());
    for item in items {
        let strict_json::Value::Str(s) = item else {
            return None;
        };
        out.push(s.clone());
    }
    Some(out)
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used, clippy::expect_used)]
    use super::*;
    use crate::csvio::{import_book_from_str, import_book_from_str_with};
    use crate::repo::ConfigRepo;
    use crate::tabular_import::STANDARD_HEADER_LINE;
    use crate::testutil::seeded_conn;
    use crate::xlsx_export::export_book_xlsx;
    use std::io::Write as _;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use zip::write::SimpleFileOptions;
    use zip::{CompressionMethod, ZipWriter};

    const NOW_MS: i64 = 1_786_761_000_000;
    const HOUR_MS: i64 = 3_600_000;
    const TZ_CN: i64 = 8 * HOUR_MS;

    static SEQ: AtomicUsize = AtomicUsize::new(0);

    struct TestEnv {
        base: PathBuf,
        photo_root: PathBuf,
    }

    impl TestEnv {
        fn new(tag: &str) -> Self {
            let base = std::env::temp_dir().join(format!(
                "rstar-photo-pkg-{tag}-{}-{}",
                std::process::id(),
                SEQ.fetch_add(1, Ordering::Relaxed)
            ));
            let _ = std::fs::remove_dir_all(&base);
            std::fs::create_dir_all(&base).unwrap();
            let photo_root = base.join("rstar-photos");
            std::fs::create_dir_all(photo_root.join("gen-test").join("photos")).unwrap();
            std::fs::write(photo_root.join("CURRENT"), "gen-test").unwrap();
            Self { base, photo_root }
        }

        fn write_pkg(&self, name: &str, bytes: &[u8]) -> PathBuf {
            let path = self.base.join(name);
            std::fs::write(&path, bytes).unwrap();
            path
        }

        fn staging_dir(&self, session_id: i64) -> PathBuf {
            self.photo_root
                .join(IMPORT_STAGING_DIR)
                .join(session_id.to_string())
        }

        fn book_dir(&self, book_id: i64) -> PathBuf {
            self.photo_root
                .join("gen-test")
                .join("photos")
                .join(format!("book_{book_id}"))
        }
    }

    impl Drop for TestEnv {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.base);
        }
    }

    fn opts_for(photo_root: &Path, mode: PhotoImportMode) -> PhotoImportOptions {
        PhotoImportOptions {
            source_file_name: "picked.zip".to_string(),
            photo_root: photo_root.to_path_buf(),
            session_id: 1,
            now_ms: NOW_MS,
            utc_offset_ms: TZ_CN,
            allow_duplicate: false,
            mode,
            available_bytes: i64::MAX,
        }
    }

    fn valid_ledger_csv(rows: usize) -> String {
        let mut out = format!("{STANDARD_HEADER_LINE}\r\n");
        for i in 0..rows {
            let day = (i % 28) + 1;
            out.push_str(&format!(
                "支出,2026-11-{day:02} 08:00:00,餐饮,早餐,{}.00,现金,,,,,,,,CNY,,,,\r\n",
                i + 1
            ));
        }
        out
    }

    fn jpeg(tag: &[u8]) -> Vec<u8> {
        let mut v = vec![0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10];
        v.extend_from_slice(b"JFIF\0\x01");
        v.extend_from_slice(tag);
        v
    }

    fn png(tag: &[u8]) -> Vec<u8> {
        let mut v = vec![0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];
        v.extend_from_slice(tag);
        v
    }

    fn webp(tag: &[u8]) -> Vec<u8> {
        let mut v = b"RIFF".to_vec();
        v.extend_from_slice(&[0x20, 0x00, 0x00, 0x00]);
        v.extend_from_slice(b"WEBP");
        v.extend_from_slice(tag);
        v
    }

    fn build_zip(entries: &[(String, Vec<u8>, CompressionMethod)]) -> Vec<u8> {
        let mut writer = ZipWriter::new(Cursor::new(Vec::new()));
        for (name, bytes, method) in entries {
            let opts = SimpleFileOptions::default().compression_method(*method);
            writer.start_file(name.as_str(), opts).unwrap();
            if !name.ends_with('/') {
                writer.write_all(bytes).unwrap();
            }
        }
        writer.finish().unwrap().into_inner()
    }

    struct PkgPhoto {
        data_row: i64,
        order: i64,
        path: String,
        bytes: Vec<u8>,
        compression: CompressionMethod,
    }

    fn pkg_photo(data_row: i64, order: i64, path: &str, bytes: Vec<u8>) -> PkgPhoto {
        PkgPhoto {
            data_row,
            order,
            path: path.to_string(),
            bytes,
            compression: CompressionMethod::Stored,
        }
    }

    fn build_package(
        ledger_name: &str,
        ledger: &[u8],
        photos: &[PkgPhoto],
        empty_photos_dir: bool,
        manifest: Option<&[u8]>,
        extra: &[(String, Vec<u8>)],
    ) -> Vec<u8> {
        let mut csv = String::from("数据行号,图片顺序,图片路径,SHA256\r\n");
        let mut entries: Vec<(String, Vec<u8>, CompressionMethod)> = vec![(
            ledger_name.to_string(),
            ledger.to_vec(),
            CompressionMethod::Stored,
        )];
        if empty_photos_dir && photos.is_empty() {
            entries.push(("photos/".to_string(), Vec::new(), CompressionMethod::Stored));
        }
        for photo in photos {
            csv.push_str(&format!(
                "{},{},{},{}\r\n",
                photo.data_row,
                photo.order,
                photo.path,
                sha256_hex(&photo.bytes)
            ));
        }
        entries.push((
            "photos.csv".to_string(),
            csv.into_bytes(),
            CompressionMethod::Stored,
        ));
        for photo in photos {
            entries.push((photo.path.clone(), photo.bytes.clone(), photo.compression));
        }
        if let Some(manifest) = manifest {
            entries.push((
                "export-manifest.json".to_string(),
                manifest.to_vec(),
                CompressionMethod::Stored,
            ));
        }
        for (name, bytes) in extra {
            entries.push((name.clone(), bytes.clone(), CompressionMethod::Stored));
        }
        build_zip(&entries)
    }

    fn run_import(
        conn: &Connection,
        book_id: i64,
        path: &Path,
        opts: &PhotoImportOptions,
    ) -> Result<PhotoImportReport, StorageError> {
        let staged = stage_photo_package(path, opts, &PhotoImportHooks::default())?;
        apply_staged_photo_package(conn, book_id, opts, staged, &PhotoImportHooks::default())
    }

    fn all_detail_jsons(conn: &Connection) -> Vec<Option<String>> {
        let mut stmt = conn
            .prepare("SELECT img_json FROM details ORDER BY id ASC")
            .unwrap();
        stmt.query_map([], |row| row.get::<_, Option<String>>(0))
            .unwrap()
            .map(Result::unwrap)
            .collect()
    }

    fn set_mtime(path: &Path, ms: i64) {
        let when = std::time::UNIX_EPOCH + std::time::Duration::from_millis(ms.max(0) as u64);
        std::fs::File::options()
            .write(true)
            .open(path)
            .unwrap()
            .set_modified(when)
            .unwrap();
    }

    fn patch_central_unix_mode(bytes: &mut [u8], target_name: &str, mode: u32) {
        let mut i = 0usize;
        while i + 46 <= bytes.len() {
            if &bytes[i..i + 4] == b"PK\x01\x02" {
                let name_len = usize::from(u16::from_le_bytes([bytes[i + 28], bytes[i + 29]]));
                let extra_len = usize::from(u16::from_le_bytes([bytes[i + 30], bytes[i + 31]]));
                let comment_len = usize::from(u16::from_le_bytes([bytes[i + 32], bytes[i + 33]]));
                let name = std::str::from_utf8(&bytes[i + 46..i + 46 + name_len]).unwrap_or("");
                if name == target_name {
                    // version made by: host = Unix(3), version 20。
                    bytes[i + 4] = 3;
                    bytes[i + 5] = 20;
                    let old = u32::from_le_bytes([
                        bytes[i + 38],
                        bytes[i + 39],
                        bytes[i + 40],
                        bytes[i + 41],
                    ]);
                    let new_attr = (mode << 16) | (old & 0xFFFF);
                    bytes[i + 38..i + 42].copy_from_slice(&new_attr.to_le_bytes());
                    return;
                }
                i += 46 + name_len + extra_len + comment_len;
            } else {
                i += 1;
            }
        }
        panic!("central directory entry not found: {target_name}");
    }

    fn patch_central_uncompressed_size(bytes: &mut [u8], target_name: &str, new_size: u32) {
        let mut i = 0usize;
        while i + 46 <= bytes.len() {
            if &bytes[i..i + 4] == b"PK\x01\x02" {
                let name_len = usize::from(u16::from_le_bytes([bytes[i + 28], bytes[i + 29]]));
                let extra_len = usize::from(u16::from_le_bytes([bytes[i + 30], bytes[i + 31]]));
                let comment_len = usize::from(u16::from_le_bytes([bytes[i + 32], bytes[i + 33]]));
                let name = std::str::from_utf8(&bytes[i + 46..i + 46 + name_len]).unwrap_or("");
                if name == target_name {
                    bytes[i + 24..i + 28].copy_from_slice(&new_size.to_le_bytes());
                    return;
                }
                i += 46 + name_len + extra_len + comment_len;
            } else {
                i += 1;
            }
        }
        panic!("central directory entry not found: {target_name}");
    }

    fn detail_count(conn: &Connection) -> i64 {
        conn.query_row("SELECT COUNT(*) FROM details", [], |row| row.get(0))
            .unwrap()
    }

    #[test]
    fn csv_package_imports_rows_photos_reuse_and_dedupe() {
        let env = TestEnv::new("csv-ok");
        let conn = seeded_conn();
        let ledger = valid_ledger_csv(3);
        let a = jpeg(b"photo-a");
        let b = png(b"photo-b");
        let sha_a = sha256_hex(&a);
        let sha_b = sha256_hex(&b);
        let key_a = format!("book_1/import_{sha_a}.jpg");
        let key_b = format!("book_1/import_{sha_b}.png");
        let photos = vec![
            pkg_photo(1, 1, "photos/r1/1_a.jpg", a.clone()),
            pkg_photo(1, 2, "photos/r1/2_b.png", b.clone()),
            pkg_photo(3, 1, "photos/r3/1_a.jpg", a.clone()),
        ];
        let pkg = build_package("ledger.csv", ledger.as_bytes(), &photos, false, None, &[]);
        let path = env.write_pkg("ok.zip", &pkg);

        let probe = probe_photo_package(&conn, 1, &path).unwrap();
        assert_eq!(probe.total_photos, 3);
        assert_eq!(
            probe.total_uncompressed_bytes,
            i64::try_from(a.len() + b.len() + a.len()).unwrap()
        );
        assert_eq!(probe.supplement_target_batch_id, 0);
        assert_eq!(probe.conflict_rows, 0);
        assert_eq!(probe.invalid_img_rows, 0);
        assert_eq!(detail_count(&conn), 0);
        assert!(!env.photo_root.join(IMPORT_STAGING_DIR).exists());

        let opts = opts_for(&env.photo_root, PhotoImportMode::New);
        let report = run_import(&conn, 1, &path, &opts).unwrap();
        assert_eq!(report.mode, PhotoImportMode::New);
        assert_eq!((report.total, report.imported, report.skipped), (3, 3, 0));
        assert_eq!(report.photos_linked, 3);
        assert_eq!(report.photos_written, 2);
        assert_eq!(report.photos_reused, 0);
        assert_eq!(report.affected_rows, 3);
        assert_eq!(report.supplemented_batch_id, 0);
        assert_eq!(report.supplement_id, 0);
        assert!(report.batch_id > 0);

        let batch_source: String = conn
            .query_row(
                "SELECT source FROM import_batches WHERE id = ?1",
                [report.batch_id],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(batch_source, "photo_csv");
        let from_src_count: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM details WHERE import_batch_id = ?1 AND from_src = 4",
                [report.batch_id],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(from_src_count, 3);

        let jsons = all_detail_jsons(&conn);
        assert_eq!(jsons.len(), 3);
        let row1 = crate::photo_sync::parse_photo_refs(jsons[0].as_deref());
        assert_eq!(row1, vec![key_a.clone(), key_b.clone()]);
        assert_eq!(jsons[1], None);
        let row3 = crate::photo_sync::parse_photo_refs(jsons[2].as_deref());
        assert_eq!(row3, vec![key_a.clone()]);
        assert!(crate::photo_sync::keys_in_img_json(jsons[0].as_deref()).contains(&key_a));
        assert!(crate::photo_sync::keys_in_img_json(jsons[2].as_deref()).contains(&key_a));

        let book_dir = env.book_dir(1);
        let mut files: Vec<String> = std::fs::read_dir(&book_dir)
            .unwrap()
            .map(|e| e.unwrap().file_name().to_string_lossy().into_owned())
            .collect();
        files.sort();
        let mut expected = vec![format!("import_{sha_a}.jpg"), format!("import_{sha_b}.png")];
        expected.sort();
        assert_eq!(files, expected, "内容寻址命名且同内容仅写一份");
        assert!(!env.book_dir(2).exists(), "跨账本隔离");
        assert!(!env.staging_dir(1).exists(), "成功后 staging 清理");

        // 重复指纹：默认拒绝且零新增文件/明细。
        let dup_err = run_import(&conn, 1, &path, &opts).unwrap_err();
        assert!(
            dup_err
                .to_string()
                .contains(&format!("CSV_ERR:duplicate: {}", report.batch_id))
                || dup_err.to_string().contains("CSV_ERR:duplicate:"),
            "err={dup_err}"
        );
        assert_eq!(detail_count(&conn), 3);
        assert!(!env.staging_dir(1).exists());

        // allow_duplicate=true 作为新批次再导入一份：文件全部复用。
        let mut dup_opts = opts.clone();
        dup_opts.allow_duplicate = true;
        let second = run_import(&conn, 1, &path, &dup_opts).unwrap();
        assert_ne!(second.batch_id, report.batch_id);
        assert_eq!(second.imported, 3);
        assert_eq!(second.photos_linked, 3);
        assert_eq!(second.photos_written, 0);
        assert_eq!(second.photos_reused, 2);
        assert_eq!(detail_count(&conn), 6);
    }

    #[test]
    fn xlsx_package_sets_photo_xlsx_source() {
        let env = TestEnv::new("xlsx");
        let src = seeded_conn();
        let ledger = valid_ledger_csv(2);
        import_book_from_str(&src, 1, TZ_CN, &ledger, NOW_MS).unwrap();
        let xlsx_path = env.base.join("ledger.xlsx");
        export_book_xlsx(&src, 1, 0, 0, TZ_CN, &xlsx_path).unwrap();
        let xlsx_bytes = std::fs::read(&xlsx_path).unwrap();
        let photo = jpeg(b"xlsx-photo");
        let photos = vec![pkg_photo(2, 1, "photos/r2/1.jpg", photo.clone())];
        let pkg = build_package("ledger.xlsx", &xlsx_bytes, &photos, false, None, &[]);
        let path = env.write_pkg("xlsx-pkg.zip", &pkg);

        let conn = seeded_conn();
        let opts = opts_for(&env.photo_root, PhotoImportMode::New);
        let report = run_import(&conn, 1, &path, &opts).unwrap();
        assert_eq!(report.imported, 2);
        assert_eq!(report.photos_linked, 1);
        let source: String = conn
            .query_row(
                "SELECT source FROM import_batches WHERE id = ?1",
                [report.batch_id],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(source, "photo_xlsx");
        let jsons = all_detail_jsons(&conn);
        assert_eq!(jsons[0], None);
        assert_eq!(
            crate::photo_sync::parse_photo_refs(jsons[1].as_deref()),
            vec![format!("book_1/import_{}.jpg", sha256_hex(&photo))]
        );
    }

    #[test]
    fn xlsx_high_compression_xml_is_not_rejected() {
        let env = TestEnv::new("xlsx-high-ratio");
        let src = seeded_conn();
        let ledger = valid_ledger_csv(2);
        import_book_from_str(&src, 1, TZ_CN, &ledger, NOW_MS).unwrap();
        let xlsx_path = env.base.join("ledger.xlsx");
        export_book_xlsx(&src, 1, 0, 0, TZ_CN, &xlsx_path).unwrap();
        let original = std::fs::read(&xlsx_path).unwrap();

        // 保留真实工作簿全部条目，并以 Deflated 重打包，另加一个 >100:1 的合成 XML 条目。
        let mut archive = ZipArchive::new(Cursor::new(original)).unwrap();
        let mut writer = ZipWriter::new(Cursor::new(Vec::new()));
        for i in 0..archive.len() {
            let mut entry = archive.by_index(i).unwrap();
            let name = entry.name().to_string();
            let mut bytes = Vec::new();
            entry.read_to_end(&mut bytes).unwrap();
            writer
                .start_file(
                    name,
                    SimpleFileOptions::default().compression_method(CompressionMethod::Deflated),
                )
                .unwrap();
            writer.write_all(&bytes).unwrap();
        }
        let synthetic_xml = format!("<root>{}</root>", " ".repeat(200 * 1024));
        writer
            .start_file(
                "xl/high-ratio.xml",
                SimpleFileOptions::default().compression_method(CompressionMethod::Deflated),
            )
            .unwrap();
        writer.write_all(synthetic_xml.as_bytes()).unwrap();
        let xlsx_bytes = writer.finish().unwrap().into_inner();
        {
            let mut check = ZipArchive::new(Cursor::new(&xlsx_bytes)).unwrap();
            let entry = check.by_name("xl/high-ratio.xml").unwrap();
            assert!(entry.size() > 64 * 1024);
            assert!(entry.compressed_size() > 0);
            assert!(entry.size() > entry.compressed_size() * 100);
        }

        let photo = jpeg(b"xlsx-high-ratio-photo");
        let pkg = build_package(
            "ledger.xlsx",
            &xlsx_bytes,
            &[pkg_photo(1, 1, "photos/r1/1.jpg", photo.clone())],
            false,
            None,
            &[],
        );
        let path = env.write_pkg("xlsx-high-ratio.zip", &pkg);
        let conn = seeded_conn();
        let opts = opts_for(&env.photo_root, PhotoImportMode::New);
        let report = run_import(&conn, 1, &path, &opts).unwrap();
        assert_eq!(report.imported, 2);
        assert_eq!(report.photos_linked, 1);
        let expected_json = format!(r#"{{"s":["book_1/import_{}.jpg"]}}"#, sha256_hex(&photo));
        assert_eq!(
            all_detail_jsons(&conn)[0].as_deref(),
            Some(expected_json.as_str())
        );
    }

    #[test]
    fn zero_photo_package_accepts_missing_or_empty_photos_dir() {
        let env = TestEnv::new("zero-photo");
        let ledger = valid_ledger_csv(2);
        for (name, empty_dir) in [("missing-dir.zip", false), ("empty-dir.zip", true)] {
            let pkg = build_package("ledger.csv", ledger.as_bytes(), &[], empty_dir, None, &[]);
            let path = env.write_pkg(name, &pkg);
            let conn = seeded_conn();
            let mut opts = opts_for(&env.photo_root, PhotoImportMode::New);
            opts.session_id = if empty_dir { 2 } else { 1 };
            let report = run_import(&conn, 1, &path, &opts).unwrap();
            assert_eq!(report.imported, 2);
            assert_eq!(report.photos_linked, 0);
            assert_eq!(report.photos_written, 0);
            assert_eq!(report.photos_reused, 0);
            assert_eq!(report.affected_rows, 2);
            assert!(all_detail_jsons(&conn).iter().all(Option::is_none));
            assert!(!env.book_dir(1).exists());
            assert!(!env.staging_dir(opts.session_id).exists());
        }
    }

    #[test]
    fn ledger_without_rows_rejected() {
        let env = TestEnv::new("no-rows");
        let ledger = format!("{STANDARD_HEADER_LINE}\r\n");
        let pkg = build_package("ledger.csv", ledger.as_bytes(), &[], false, None, &[]);
        let path = env.write_pkg("no-rows.zip", &pkg);
        let conn = seeded_conn();
        let opts = opts_for(&env.photo_root, PhotoImportMode::New);
        let err = run_import(&conn, 1, &path, &opts).unwrap_err();
        assert!(
            err.to_string().contains("PHOTO_PKG_ERR:no_ledger_rows"),
            "err={err}"
        );
        assert_eq!(detail_count(&conn), 0);
        assert!(!env.staging_dir(1).exists());
    }

    #[test]
    fn ledger_row_validation_errors_return_report_with_zero_writes() {
        let env = TestEnv::new("row-issues");
        let ledger = format!(
            "{STANDARD_HEADER_LINE}\r\n\
             支出,2026-11-01 08:00:00,餐饮,早餐,10.00,不存在账户,,,,,,,,CNY,,,,\r\n"
        );
        let photo = jpeg(b"should-not-write");
        let photos = vec![pkg_photo(1, 1, "photos/r1/1.jpg", photo.clone())];
        let pkg = build_package("ledger.csv", ledger.as_bytes(), &photos, false, None, &[]);
        let path = env.write_pkg("row-issues.zip", &pkg);
        let conn = seeded_conn();
        let opts = opts_for(&env.photo_root, PhotoImportMode::New);
        let report = run_import(&conn, 1, &path, &opts).unwrap();
        assert_eq!(report.total, 1);
        assert_eq!(report.imported, 0);
        assert_eq!(report.batch_id, 0);
        assert_eq!(report.skipped, 1);
        assert_eq!(report.issues.len(), 1);
        assert!(
            report.issues[0].code.contains("account_not_found"),
            "{:?}",
            report.issues
        );
        assert_eq!(report.photos_linked, 0);
        assert_eq!(report.photos_written, 0);
        assert_eq!(detail_count(&conn), 0);
        assert!(!env.book_dir(1).exists(), "行级错误零最终文件");
        assert!(!env.staging_dir(1).exists(), "行级错误清理 staging");
    }

    #[test]
    fn package_level_negative_cases_leave_no_residue() {
        let env = TestEnv::new("negatives");
        let conn = seeded_conn();
        let ledger = valid_ledger_csv(3);
        let good_a = jpeg(b"good-a");
        let good_sha = sha256_hex(&good_a);

        let mut cases: Vec<(String, Vec<u8>, &'static str)> = Vec::new();
        // 缺/多 ledger。
        let photos_csv =
            format!("数据行号,图片顺序,图片路径,SHA256\r\n1,1,photos/r1/1.jpg,{good_sha}\r\n");
        cases.push((
            "missing-ledger".into(),
            build_zip(&[
                (
                    "photos.csv".into(),
                    photos_csv.clone().into_bytes(),
                    CompressionMethod::Stored,
                ),
                (
                    "photos/r1/1.jpg".into(),
                    good_a.clone(),
                    CompressionMethod::Stored,
                ),
            ]),
            "missing_ledger",
        ));
        cases.push((
            "multiple-ledgers".into(),
            build_package(
                "ledger.csv",
                ledger.as_bytes(),
                &[pkg_photo(1, 1, "photos/r1/1.jpg", good_a.clone())],
                false,
                None,
                &[("ledger.xlsx".into(), b"PK".to_vec())],
            ),
            "multiple_ledgers",
        ));
        cases.push((
            "missing-photos-csv".into(),
            build_zip(&[(
                "ledger.csv".into(),
                ledger.clone().into_bytes(),
                CompressionMethod::Stored,
            )]),
            "missing_manifest",
        ));
        // 表头/列数负例。
        let bad_header_entries = vec![
            (
                "ledger.csv".to_string(),
                ledger.clone().into_bytes(),
                CompressionMethod::Stored,
            ),
            (
                "photos.csv".to_string(),
                b"a,b,c,d\r\n".to_vec(),
                CompressionMethod::Stored,
            ),
        ];
        cases.push((
            "bad-photos-header".into(),
            build_zip(&bad_header_entries),
            "invalid_manifest_header",
        ));
        cases.push((
            "wrong-photos-cols".into(),
            build_zip(&[
                ("ledger.csv".into(), ledger.clone().into_bytes(), CompressionMethod::Stored),
                (
                    "photos.csv".into(),
                    b"\xe6\x95\xb0\xe6\x8d\xae\xe8\xa1\x8c\xe5\x8f\xb7,\xe5\x9b\xbe\xe7\x89\x87\xe9\xa1\xba\xe5\xba\x8f,\xe5\x9b\xbe\xe7\x89\x87\xe8\xb7\xaf\xe5\xbe\x84,SHA256\r\n1,1,photos/a.jpg\r\n".to_vec(),
                    CompressionMethod::Stored,
                ),
            ]),
            "invalid_manifest_row",
        ));
        // 行号/顺序/重复映射。
        let mapping_cases: [(&str, &str, &str); 6] = [
            ("row-zero", "0,1,photos/r1/1.jpg,{sha}", "row_out_of_range"),
            (
                "row-out-of-range",
                "4,1,photos/r1/1.jpg,{sha}",
                "row_out_of_range",
            ),
            ("order-zero", "1,0,photos/r1/1.jpg,{sha}", "invalid_order"),
            (
                "order-gap",
                "1,1,photos/r1/1.jpg,{sha}\r\n1,3,photos/r1/2.jpg,{sha}",
                "invalid_order",
            ),
            (
                "dup-mapping",
                "1,1,photos/r1/1.jpg,{sha}\r\n1,1,photos/r1/2.jpg,{sha}",
                "duplicate_mapping",
            ),
            (
                "unsafe-photos-path",
                "1,1,photos/../evil.jpg,{sha}",
                "unsafe_path",
            ),
        ];
        for (name, rows, code) in mapping_cases {
            let csv = format!(
                "数据行号,图片顺序,图片路径,SHA256\r\n{}\r\n",
                rows.replace("{sha}", &good_sha)
            );
            let mut entries = vec![
                (
                    "ledger.csv".into(),
                    ledger.clone().into_bytes(),
                    CompressionMethod::Stored,
                ),
                (
                    "photos.csv".into(),
                    csv.into_bytes(),
                    CompressionMethod::Stored,
                ),
                (
                    "photos/r1/1.jpg".into(),
                    good_a.clone(),
                    CompressionMethod::Stored,
                ),
                (
                    "photos/r1/2.jpg".into(),
                    jpeg(b"second").to_vec(),
                    CompressionMethod::Stored,
                ),
            ];
            if name == "unsafe-photos-path" {
                entries.push((
                    "photos/../evil.jpg".into(),
                    good_a.clone(),
                    CompressionMethod::Stored,
                ));
            }
            cases.push((name.into(), build_zip(&entries), code));
        }
        // 缺失图片/孤儿/SHA 错。
        let csv_missing = format!(
            "数据行号,图片顺序,图片路径,SHA256\r\n1,1,photos/r1/missing.jpg,{good_sha}\r\n"
        );
        cases.push((
            "missing-photo".into(),
            build_zip(&[
                (
                    "ledger.csv".into(),
                    ledger.clone().into_bytes(),
                    CompressionMethod::Stored,
                ),
                (
                    "photos.csv".into(),
                    csv_missing.into_bytes(),
                    CompressionMethod::Stored,
                ),
            ]),
            "missing_photo",
        ));
        cases.push((
            "orphan-photo".into(),
            build_package(
                "ledger.csv",
                ledger.as_bytes(),
                &[pkg_photo(1, 1, "photos/r1/1.jpg", good_a.clone())],
                false,
                None,
                &[("photos/r1/orphan.jpg".into(), jpeg(b"orphan"))],
            ),
            "orphan_photo",
        ));
        let wrong_sha = "0".repeat(64);
        let csv_bad_sha =
            format!("数据行号,图片顺序,图片路径,SHA256\r\n1,1,photos/r1/1.jpg,{wrong_sha}\r\n");
        cases.push((
            "hash-mismatch".into(),
            build_zip(&[
                (
                    "ledger.csv".into(),
                    ledger.clone().into_bytes(),
                    CompressionMethod::Stored,
                ),
                (
                    "photos.csv".into(),
                    csv_bad_sha.into_bytes(),
                    CompressionMethod::Stored,
                ),
                (
                    "photos/r1/1.jpg".into(),
                    good_a.clone(),
                    CompressionMethod::Stored,
                ),
            ]),
            "hash_mismatch",
        ));
        // 格式/魔数。
        let gif = b"GIF89a-fake".to_vec();
        cases.push((
            "gif-rejected".into(),
            build_package(
                "ledger.csv",
                ledger.as_bytes(),
                &[pkg_photo(1, 1, "photos/r1/1.gif", gif)],
                false,
                None,
                &[],
            ),
            "unsupported_photo_format",
        ));
        cases.push((
            "magic-mismatch".into(),
            build_package(
                "ledger.csv",
                ledger.as_bytes(),
                &[pkg_photo(1, 1, "photos/r1/1.png", jpeg(b"disguised"))],
                false,
                None,
                &[],
            ),
            "unsupported_photo_format",
        ));
        let mut heic = vec![0x00, 0x00, 0x00, 0x18];
        heic.extend_from_slice(b"ftypheic");
        heic.extend_from_slice(&[0x00; 16]);
        cases.push((
            "heic-rejected".into(),
            build_package(
                "ledger.csv",
                ledger.as_bytes(),
                &[pkg_photo(1, 1, "photos/r1/1.heic", heic.clone())],
                false,
                None,
                &[],
            ),
            "unsupported_photo_format",
        ));
        cases.push((
            "heic-magic-as-jpg".into(),
            build_package(
                "ledger.csv",
                ledger.as_bytes(),
                &[pkg_photo(1, 1, "photos/r1/1.jpg", heic)],
                false,
                None,
                &[],
            ),
            "unsupported_photo_format",
        ));
        // 顶层白名单/重复/大小写冲突。
        cases.push((
            "extra-top-level".into(),
            build_package(
                "ledger.csv",
                ledger.as_bytes(),
                &[],
                false,
                None,
                &[("notes.txt".into(), b"nope".to_vec())],
            ),
            "unsafe_path",
        ));
        let dup_zip = build_zip(&[
            ("ledger.csv".into(), ledger.clone().into_bytes(), CompressionMethod::Stored),
            (
                "photos.csv".into(),
                b"\xe6\x95\xb0\xe6\x8d\xae\xe8\xa1\x8c\xe5\x8f\xb7,\xe5\x9b\xbe\xe7\x89\x87\xe9\xa1\xba\xe5\xba\x8f,\xe5\x9b\xbe\xe7\x89\x87\xe8\xb7\xaf\xe5\xbe\x84,SHA256\r\n".to_vec(),
                CompressionMethod::Stored,
            ),
            ("photos/r1/A.jpg".into(), good_a.clone(), CompressionMethod::Stored),
            ("photos/r1/a.jpg".into(), good_a.clone(), CompressionMethod::Stored),
        ]);
        cases.push(("case-conflict".into(), dup_zip, "duplicate_entry"));
        let too_many_entries: Vec<(String, Vec<u8>, CompressionMethod)> = (0..=MAX_ZIP_ENTRIES)
            .map(|i| {
                (
                    format!("photos/f{i}.jpg"),
                    Vec::new(),
                    CompressionMethod::Stored,
                )
            })
            .collect();
        cases.push((
            "too-many-entries".into(),
            build_zip(&too_many_entries),
            "too_many_entries",
        ));
        let ledger_2001 = valid_ledger_csv(MAX_PHOTOS + 1);
        let photos_2001: Vec<PkgPhoto> = (1..=MAX_PHOTOS + 1)
            .map(|i| {
                pkg_photo(
                    1,
                    i64::try_from(i).unwrap(),
                    &format!("photos/r1/{i}.jpg"),
                    jpeg(format!("p{i}").as_bytes()),
                )
            })
            .collect();
        cases.push((
            "too-many-photos".into(),
            build_package(
                "ledger.csv",
                ledger_2001.as_bytes(),
                &photos_2001,
                false,
                None,
                &[],
            ),
            "too_many_photos",
        ));
        // 单张超过 8 MiB。
        let mut huge = png(b"huge");
        huge.resize(usize::try_from(MAX_PHOTO_BYTES).unwrap() + 1, 0);
        let huge_sha = sha256_hex(&huge);
        let csv_huge =
            format!("数据行号,图片顺序,图片路径,SHA256\r\n1,1,photos/r1/huge.png,{huge_sha}\r\n");
        cases.push((
            "photo-too-large".into(),
            build_zip(&[
                (
                    "ledger.csv".into(),
                    ledger.clone().into_bytes(),
                    CompressionMethod::Stored,
                ),
                (
                    "photos.csv".into(),
                    csv_huge.into_bytes(),
                    CompressionMethod::Stored,
                ),
                ("photos/r1/huge.png".into(), huge, CompressionMethod::Stored),
            ]),
            "photo_too_large",
        ));
        // photos/** 压缩比炸弹（>64 KiB 且压缩比 >100）。
        let mut bomb = png(b"bomb");
        bomb.resize(200 * 1024, 0);
        let bomb_sha = sha256_hex(&bomb);
        let csv_bomb =
            format!("数据行号,图片顺序,图片路径,SHA256\r\n1,1,photos/r1/bomb.png,{bomb_sha}\r\n");
        cases.push((
            "compression-ratio".into(),
            build_zip(&[
                (
                    "ledger.csv".into(),
                    ledger.clone().into_bytes(),
                    CompressionMethod::Stored,
                ),
                (
                    "photos.csv".into(),
                    csv_bomb.into_bytes(),
                    CompressionMethod::Stored,
                ),
                (
                    "photos/r1/bomb.png".into(),
                    bomb,
                    CompressionMethod::Deflated,
                ),
            ]),
            "compression_ratio",
        ));
        // manifest 负例。
        let base_manifest = |extra: &str| {
            format!(
                r#"{{"format":"photo-package-v1","kind":"export","exported_at_ms":1,"ledger_file":"ledger.csv","ledger_rows":3,"photos_included":0,"photo_bytes":0,"missing_count":0,"unsupported_count":0,"missing_photos":[],"unsupported_photos":[],"invalid_refs":[]{extra}}}"#
            )
        };
        cases.push((
            "manifest-trailing".into(),
            build_package(
                "ledger.csv",
                ledger.as_bytes(),
                &[],
                false,
                Some(b"{} trailing"),
                &[],
            ),
            "invalid_export_manifest",
        ));
        cases.push((
            "manifest-extra-field".into(),
            build_package(
                "ledger.csv",
                ledger.as_bytes(),
                &[],
                false,
                Some(base_manifest(",\"extra\":1").as_bytes()),
                &[],
            ),
            "invalid_export_manifest",
        ));
        cases.push((
            "manifest-bad-kind".into(),
            build_package(
                "ledger.csv",
                ledger.as_bytes(),
                &[],
                false,
                Some(
                    base_manifest("")
                        .replace("\"export\"", "\"import\"")
                        .as_bytes(),
                ),
                &[],
            ),
            "invalid_export_manifest",
        ));
        cases.push((
            "manifest-bad-format".into(),
            build_package(
                "ledger.csv",
                ledger.as_bytes(),
                &[],
                false,
                Some(
                    base_manifest("")
                        .replace("\"photo-package-v1\"", "\"photo-package-v2\"")
                        .as_bytes(),
                ),
                &[],
            ),
            "invalid_export_manifest",
        ));
        let mut oversized_manifest = base_manifest("").into_bytes();
        oversized_manifest.resize(usize::try_from(MAX_MANIFEST_BYTES).unwrap() + 1, b' ');
        cases.push((
            "manifest-too-large".into(),
            build_package(
                "ledger.csv",
                ledger.as_bytes(),
                &[],
                false,
                Some(&oversized_manifest),
                &[],
            ),
            "invalid_export_manifest",
        ));
        let manifest_item_missing_reason = r#"{"format":"photo-package-v1","kind":"export","exported_at_ms":1,"ledger_file":"ledger.csv","ledger_rows":3,"photos_included":0,"photo_bytes":0,"missing_count":1,"unsupported_count":0,"missing_photos":[{"data_row":1,"source_order":1,"source_index":null,"detail_id":null,"source_batch_id":null,"key":"book_1/x.jpg"}],"unsupported_photos":[],"invalid_refs":[]}"#;
        cases.push((
            "manifest-item-missing-field".into(),
            build_package(
                "ledger.csv",
                ledger.as_bytes(),
                &[],
                false,
                Some(manifest_item_missing_reason.as_bytes()),
                &[],
            ),
            "invalid_export_manifest",
        ));
        let manifest_item_extra_field = r#"{"format":"photo-package-v1","kind":"export","exported_at_ms":1,"ledger_file":"ledger.csv","ledger_rows":3,"photos_included":0,"photo_bytes":0,"missing_count":1,"unsupported_count":0,"missing_photos":[{"data_row":1,"source_order":1,"source_index":null,"detail_id":null,"source_batch_id":null,"key":"book_1/x.jpg","reason":"missing_file","extra":1}],"unsupported_photos":[],"invalid_refs":[]}"#;
        cases.push((
            "manifest-item-extra-field".into(),
            build_package(
                "ledger.csv",
                ledger.as_bytes(),
                &[],
                false,
                Some(manifest_item_extra_field.as_bytes()),
                &[],
            ),
            "invalid_export_manifest",
        ));
        let manifest_item_non_object = r#"{"format":"photo-package-v1","kind":"export","exported_at_ms":1,"ledger_file":"ledger.csv","ledger_rows":3,"photos_included":0,"photo_bytes":0,"missing_count":1,"unsupported_count":0,"missing_photos":["x"],"unsupported_photos":[],"invalid_refs":[]}"#;
        cases.push((
            "manifest-item-non-object".into(),
            build_package(
                "ledger.csv",
                ledger.as_bytes(),
                &[],
                false,
                Some(manifest_item_non_object.as_bytes()),
                &[],
            ),
            "invalid_export_manifest",
        ));
        let mut huge_items = String::new();
        for i in 0..=MAX_SKIP_ITEMS {
            if i > 0 {
                huge_items.push(',');
            }
            huge_items.push_str(
                r#"{"data_row":1,"source_order":null,"source_index":null,"detail_id":null,"source_batch_id":null,"key":"","reason":"invalid_img_json"}"#,
            );
        }
        let manifest_5001 = format!(
            r#"{{"format":"photo-package-v1","kind":"export","exported_at_ms":1,"ledger_file":"ledger.csv","ledger_rows":3,"photos_included":0,"photo_bytes":0,"missing_count":0,"unsupported_count":0,"missing_photos":[],"unsupported_photos":[],"invalid_refs":[{}]}}"#,
            huge_items
        );
        cases.push((
            "manifest-5001".into(),
            build_package(
                "ledger.csv",
                ledger.as_bytes(),
                &[],
                false,
                Some(manifest_5001.as_bytes()),
                &[],
            ),
            "invalid_export_manifest",
        ));
        let manifest_abs_key = r#"{"format":"photo-package-v1","kind":"export","exported_at_ms":1,"ledger_file":"ledger.csv","ledger_rows":3,"photos_included":0,"photo_bytes":0,"missing_count":1,"unsupported_count":0,"missing_photos":[{"data_row":1,"source_order":1,"source_index":null,"detail_id":null,"source_batch_id":null,"key":"/abs/x.jpg","reason":"missing_file"}],"unsupported_photos":[],"invalid_refs":[]}"#;
        cases.push((
            "manifest-abs-key".into(),
            build_package(
                "ledger.csv",
                ledger.as_bytes(),
                &[],
                false,
                Some(manifest_abs_key.as_bytes()),
                &[],
            ),
            "invalid_export_manifest",
        ));
        let manifest_ctrl_key = r#"{"format":"photo-package-v1","kind":"export","exported_at_ms":1,"ledger_file":"ledger.csv","ledger_rows":3,"photos_included":0,"photo_bytes":0,"missing_count":1,"unsupported_count":0,"missing_photos":[{"data_row":1,"source_order":1,"source_index":null,"detail_id":null,"source_batch_id":null,"key":"book_1/a\u0001.jpg","reason":"missing_file"}],"unsupported_photos":[],"invalid_refs":[]}"#;
        cases.push((
            "manifest-ctrl-key".into(),
            build_package(
                "ledger.csv",
                ledger.as_bytes(),
                &[],
                false,
                Some(manifest_ctrl_key.as_bytes()),
                &[],
            ),
            "invalid_export_manifest",
        ));
        let manifest_bad_damaged = r#"{"format":"photo-package-v1","kind":"export","exported_at_ms":1,"ledger_file":"ledger.csv","ledger_rows":3,"photos_included":0,"photo_bytes":0,"missing_count":0,"unsupported_count":0,"missing_photos":[],"unsupported_photos":[],"invalid_refs":[{"data_row":1,"source_order":1,"source_index":null,"detail_id":null,"source_batch_id":null,"key":"","reason":"invalid_img_json"}]}"#;
        cases.push((
            "manifest-bad-damaged".into(),
            build_package(
                "ledger.csv",
                ledger.as_bytes(),
                &[],
                false,
                Some(manifest_bad_damaged.as_bytes()),
                &[],
            ),
            "invalid_export_manifest",
        ));
        let manifest_dup_key = r#"{"format":"photo-package-v1","format":"photo-package-v1","kind":"export","exported_at_ms":1,"ledger_file":"ledger.csv","ledger_rows":3,"photos_included":0,"photo_bytes":0,"missing_count":0,"unsupported_count":0,"missing_photos":[],"unsupported_photos":[],"invalid_refs":[]}"#;
        cases.push((
            "manifest-dup-key".into(),
            build_package(
                "ledger.csv",
                ledger.as_bytes(),
                &[],
                false,
                Some(manifest_dup_key.as_bytes()),
                &[],
            ),
            "invalid_export_manifest",
        ));
        let manifest_float = r#"{"format":"photo-package-v1","kind":"export","exported_at_ms":1.5,"ledger_file":"ledger.csv","ledger_rows":3,"photos_included":0,"photo_bytes":0,"missing_count":0,"unsupported_count":0,"missing_photos":[],"unsupported_photos":[],"invalid_refs":[]}"#;
        cases.push((
            "manifest-float".into(),
            build_package(
                "ledger.csv",
                ledger.as_bytes(),
                &[],
                false,
                Some(manifest_float.as_bytes()),
                &[],
            ),
            "invalid_export_manifest",
        ));
        // ZIP 条目级安全负例。
        let empty_photos_csv_header = "数据行号,图片顺序,图片路径,SHA256\r\n".to_string();
        let zip_level = |entry: &str| {
            build_zip(&[
                (
                    "ledger.csv".into(),
                    ledger.clone().into_bytes(),
                    CompressionMethod::Stored,
                ),
                (
                    "photos.csv".into(),
                    empty_photos_csv_header.clone().into_bytes(),
                    CompressionMethod::Stored,
                ),
                (entry.into(), good_a.clone(), CompressionMethod::Stored),
            ])
        };
        let mut declared_mismatch =
            build_package("ledger.csv", ledger.as_bytes(), &[], false, None, &[]);
        patch_central_uncompressed_size(
            &mut declared_mismatch,
            "ledger.csv",
            u32::try_from(ledger.len()).unwrap() + 1,
        );
        cases.push((
            "declared-size-mismatch".into(),
            declared_mismatch,
            "invalid_zip",
        ));
        cases.push((
            "backslash-entry".into(),
            zip_level("photos\\r1\\1.jpg"),
            "unsafe_path",
        ));
        cases.push((
            "absolute-entry".into(),
            zip_level("/photos/r1/1.jpg"),
            "unsafe_path",
        ));
        cases.push((
            "control-entry".into(),
            zip_level("photos/r1/a\u{1}.jpg"),
            "unsafe_path",
        ));
        let long_entry = format!("photos/{}.jpg", "a".repeat(200));
        cases.push(("long-entry".into(), zip_level(&long_entry), "unsafe_path"));
        cases.push((
            "deep-entry".into(),
            zip_level("photos/a/b/c/d/e/f.jpg"),
            "unsafe_path",
        ));
        let opts = opts_for(&env.photo_root, PhotoImportMode::New);
        for (name, bytes, code) in cases {
            let path = env.write_pkg(&format!("{name}.zip"), &bytes);
            let inspect = inspect_photo_package(&path);
            let import = run_import(&conn, 1, &path, &opts);
            for result in [inspect.map(|_| ()), import.map(|_| ())] {
                let err = result.expect_err(&format!("{name} 应拒绝"));
                assert!(
                    err.to_string().contains(&format!("PHOTO_PKG_ERR:{code}")),
                    "case={name} expected={code} got={err}"
                );
            }
            assert_eq!(detail_count(&conn), 0, "case={name} 零 DB 写入");
            assert!(!env.staging_dir(1).exists(), "case={name} 零 staging 残留");
            assert!(!env.book_dir(1).exists(), "case={name} 零最终文件");
        }
    }

    #[test]
    fn zip_size_and_uncompressed_photo_total_limits() {
        let env = TestEnv::new("size-limits");
        let conn = seeded_conn();
        let opts = opts_for(&env.photo_root, PhotoImportMode::New);

        // 稀疏文件模拟 ZIP > 64 MiB；只按文件元数据拒绝，不解析内容。
        let oversized_zip = env.base.join("oversized.zip");
        let file = std::fs::File::create(&oversized_zip).unwrap();
        file.set_len(MAX_ZIP_BYTES + 1).unwrap();
        drop(file);
        let err = inspect_photo_package(&oversized_zip).unwrap_err();
        assert!(
            err.to_string().contains("PHOTO_PKG_ERR:package_too_large"),
            "err={err}"
        );
        let err = run_import(&conn, 1, &oversized_zip, &opts).unwrap_err();
        assert!(
            err.to_string().contains("PHOTO_PKG_ERR:package_too_large"),
            "err={err}"
        );
        assert!(!env.staging_dir(1).exists());
        assert!(!env.book_dir(1).exists());

        // 17 × 8 MiB 图片（压缩后 ZIP 仍 ≤64 MiB）触发解压总量 >128 MiB。
        let mut photo = vec![0xFF, 0xD8, 0xFF];
        let mut state: u64 = 0x1234_5678_9abc_def0;
        for _ in 0..(1024 * 1024) {
            state = state
                .wrapping_mul(6364136223846793005)
                .wrapping_add(1442695040888963407);
            photo.push((state >> 33) as u8);
        }
        photo.resize(usize::try_from(MAX_PHOTO_BYTES).unwrap(), 0);
        let sha = sha256_hex(&photo);
        let ledger = valid_ledger_csv(1);
        let mut photos_csv = String::from("数据行号,图片顺序,图片路径,SHA256\r\n");
        for i in 1..=17 {
            photos_csv.push_str(&format!("1,{i},photos/r1/{i}.jpg,{sha}\r\n"));
        }
        let mut writer = ZipWriter::new(Cursor::new(Vec::new()));
        let stored = || SimpleFileOptions::default().compression_method(CompressionMethod::Stored);
        let deflated =
            || SimpleFileOptions::default().compression_method(CompressionMethod::Deflated);
        writer.start_file("ledger.csv", stored()).unwrap();
        writer.write_all(ledger.as_bytes()).unwrap();
        writer.start_file("photos.csv", stored()).unwrap();
        writer.write_all(photos_csv.as_bytes()).unwrap();
        for i in 1..=17 {
            writer
                .start_file(format!("photos/r1/{i}.jpg"), deflated())
                .unwrap();
            writer.write_all(&photo).unwrap();
        }
        let bytes = writer.finish().unwrap().into_inner();
        assert!(
            bytes.len() as u64 <= MAX_ZIP_BYTES,
            "测试夹具压缩后须落在 ZIP 上限内: {}",
            bytes.len()
        );
        let path = env.write_pkg("photos-total-too-large.zip", &bytes);
        let err = inspect_photo_package(&path).unwrap_err();
        assert!(
            err.to_string().contains("PHOTO_PKG_ERR:package_too_large"),
            "err={err}"
        );
    }

    #[test]
    fn encrypted_zip_rejected() {
        let env = TestEnv::new("encrypted");
        let ledger = valid_ledger_csv(1);
        let mut writer = ZipWriter::new(Cursor::new(Vec::new()));
        let plain = SimpleFileOptions::default().compression_method(CompressionMethod::Stored);
        writer.start_file("ledger.csv", plain).unwrap();
        writer.write_all(ledger.as_bytes()).unwrap();
        writer
            .start_file(
                "photos.csv",
                SimpleFileOptions::default().with_aes_encryption(zip::AesMode::Aes256, "pw"),
            )
            .unwrap();
        writer
            .write_all(b"\xe6\x95\xb0\xe6\x8d\xae\xe8\xa1\x8c\xe5\x8f\xb7,\xe5\x9b\xbe\xe7\x89\x87\xe9\xa1\xba\xe5\xba\x8f,\xe5\x9b\xbe\xe7\x89\x87\xe8\xb7\xaf\xe5\xbe\x84,SHA256\r\n")
            .unwrap();
        let bytes = writer.finish().unwrap().into_inner();
        let path = env.write_pkg("encrypted.zip", &bytes);
        let err = inspect_photo_package(&path).unwrap_err();
        assert!(
            err.to_string().contains("PHOTO_PKG_ERR:encrypted_zip"),
            "err={err}"
        );
    }

    #[test]
    fn symlink_zip_entry_rejected() {
        let env = TestEnv::new("symlink");
        let ledger = valid_ledger_csv(1);
        let photo = jpeg(b"symlink-photo");
        let pkg = build_package(
            "ledger.csv",
            ledger.as_bytes(),
            &[pkg_photo(1, 1, "photos/r1/1.jpg", photo)],
            false,
            None,
            &[],
        );
        let mut patched = pkg.clone();
        patch_central_unix_mode(&mut patched, "photos/r1/1.jpg", 0o120777);
        let path = env.write_pkg("symlink.zip", &patched);
        let err = inspect_photo_package(&path).unwrap_err();
        assert!(
            err.to_string().contains("PHOTO_PKG_ERR:unsafe_path"),
            "err={err}"
        );
    }

    #[test]
    fn same_name_different_content_errors_and_stale_orphans_are_pruned() {
        let env = TestEnv::new("existing-conflict");
        let conn = seeded_conn();
        let ledger = valid_ledger_csv(1);
        let photo = jpeg(b"existing-photo");
        let sha = sha256_hex(&photo);
        let pkg = build_package(
            "ledger.csv",
            ledger.as_bytes(),
            &[pkg_photo(1, 1, "photos/r1/1.jpg", photo.clone())],
            false,
            None,
            &[],
        );
        let path = env.write_pkg("existing.zip", &pkg);
        let book_dir = env.book_dir(1);
        std::fs::create_dir_all(&book_dir).unwrap();
        // 超龄孤儿（非本次内容）在导入最终临界区被清理。
        let orphan = book_dir.join(format!("import_{}.jpg", "a".repeat(64)));
        std::fs::write(&orphan, b"stale-orphan").unwrap();
        set_mtime(&orphan, NOW_MS - 2 * HOUR_MS);
        let opts = opts_for(&env.photo_root, PhotoImportMode::New);
        let report = run_import(&conn, 1, &path, &opts).unwrap();
        assert_eq!(report.photos_written, 1);
        assert!(!orphan.exists(), "导入开始时清理同书超龄孤儿");
        assert!(book_dir.join(format!("import_{sha}.jpg")).is_file());

        // 同名异内容：预置损坏文件占住内容寻址名，导入必须失败且不覆盖。
        let env2 = TestEnv::new("same-name-diff");
        let conn2 = seeded_conn();
        let book_dir2 = env2.book_dir(1);
        std::fs::create_dir_all(&book_dir2).unwrap();
        let conflict = book_dir2.join(format!("import_{sha}.jpg"));
        std::fs::write(&conflict, b"corrupted-existing").unwrap();
        let path2 = env2.write_pkg("existing2.zip", &pkg);
        let opts2 = opts_for(&env2.photo_root, PhotoImportMode::New);
        let err = run_import(&conn2, 1, &path2, &opts2).unwrap_err();
        assert!(
            err.to_string()
                .contains("PHOTO_PKG_ERR:photo_storage_error"),
            "err={err}"
        );
        assert_eq!(std::fs::read(&conflict).unwrap(), b"corrupted-existing");
        assert_eq!(detail_count(&conn2), 0);
        assert!(!env2.staging_dir(1).exists());
    }

    #[test]
    fn valid_manifest_accepted_and_not_used_as_mapping() {
        let env = TestEnv::new("manifest-ok");
        let conn = seeded_conn();
        let ledger = valid_ledger_csv(2);
        let photo = jpeg(b"manifest-photo");
        let manifest = format!(
            r#"{{"format":"photo-package-v1","kind":"export","exported_at_ms":1,"ledger_file":"ledger.csv","ledger_rows":2,"photos_included":1,"photo_bytes":{},"missing_count":1,"unsupported_count":0,"missing_photos":[{{"data_row":2,"source_order":1,"source_index":null,"detail_id":null,"source_batch_id":null,"key":"book_1/x.jpg","reason":"missing_file"}}],"unsupported_photos":[],"invalid_refs":[]}}"#,
            photo.len()
        );
        let photos = vec![pkg_photo(1, 1, "photos/r1/1.jpg", photo.clone())];
        let pkg = build_package(
            "ledger.csv",
            ledger.as_bytes(),
            &photos,
            false,
            Some(manifest.as_bytes()),
            &[],
        );
        let path = env.write_pkg("manifest-ok.zip", &pkg);
        let opts = opts_for(&env.photo_root, PhotoImportMode::New);
        let report = run_import(&conn, 1, &path, &opts).unwrap();
        assert_eq!(report.imported, 2);
        assert_eq!(report.photos_linked, 1, "映射只以 photos.csv 为准");
        let jsons = all_detail_jsons(&conn);
        assert!(jsons[0].is_some());
        assert!(jsons[1].is_none());
    }

    #[test]
    fn manifest_must_match_package_and_skip_item_rules() {
        let env = TestEnv::new("manifest-mismatch");
        let ledger = valid_ledger_csv(2);
        let photo = jpeg(b"manifest-constraints");
        let photo_len = photo.len();
        let photos = vec![pkg_photo(1, 1, "photos/r1/1.jpg", photo)];
        let manifest = |ledger_rows: i64,
                        photos_included: i64,
                        photo_bytes: i64,
                        missing: &str,
                        unsupported: &str,
                        invalid: &str| {
            format!(
                r#"{{"format":"photo-package-v1","kind":"export","exported_at_ms":1,"ledger_file":"ledger.csv","ledger_rows":{ledger_rows},"photos_included":{photos_included},"photo_bytes":{photo_bytes},"missing_count":{},"unsupported_count":{},"missing_photos":[{missing}],"unsupported_photos":[{unsupported}],"invalid_refs":[{invalid}]}}"#,
                if missing.is_empty() { 0 } else { 1 },
                if unsupported.is_empty() { 0 } else { 1 },
            )
        };
        let missing_item = |source_order: &str, source_batch_id: &str, key: &str| {
            format!(
                r#"{{"data_row":1,"source_order":{source_order},"source_index":null,"detail_id":null,"source_batch_id":{source_batch_id},"key":"{key}","reason":"missing_file"}}"#
            )
        };
        let whole_row_item = r#"{"data_row":1,"source_order":null,"source_index":null,"detail_id":null,"source_batch_id":null,"key":"","reason":"invalid_img_json"}"#;
        let deep_key = format!("book_1/{}", "d/".repeat(5) + "x.jpg");
        let long_key = format!("book_1/{}.jpg", "a".repeat(200));
        let mismatches = vec![
            (
                "ledger-rows",
                manifest(
                    1,
                    1,
                    i64::try_from(photo_len).unwrap(),
                    &missing_item("1", "null", "book_1/x.jpg"),
                    "",
                    "",
                ),
            ),
            (
                "photos-included",
                manifest(
                    2,
                    0,
                    i64::try_from(photo_len).unwrap(),
                    &missing_item("1", "null", "book_1/x.jpg"),
                    "",
                    "",
                ),
            ),
            (
                "photo-bytes",
                manifest(
                    2,
                    1,
                    i64::try_from(photo_len - 1).unwrap(),
                    &missing_item("1", "null", "book_1/x.jpg"),
                    "",
                    "",
                ),
            ),
            (
                "source-order-zero",
                manifest(
                    2,
                    1,
                    i64::try_from(photo_len).unwrap(),
                    &missing_item("0", "null", "book_1/x.jpg"),
                    "",
                    "",
                ),
            ),
            (
                "negative-source-batch",
                manifest(
                    2,
                    1,
                    i64::try_from(photo_len).unwrap(),
                    &missing_item("1", "-1", "book_1/x.jpg"),
                    "",
                    "",
                ),
            ),
            (
                "long-key",
                manifest(
                    2,
                    1,
                    i64::try_from(photo_len).unwrap(),
                    &missing_item("1", "null", &long_key),
                    "",
                    "",
                ),
            ),
            (
                "deep-key",
                manifest(
                    2,
                    1,
                    i64::try_from(photo_len).unwrap(),
                    &missing_item("1", "null", &deep_key),
                    "",
                    "",
                ),
            ),
            (
                "whole-row-mixed",
                manifest(
                    2,
                    1,
                    i64::try_from(photo_len).unwrap(),
                    &missing_item("1", "null", "book_1/x.jpg"),
                    "",
                    whole_row_item,
                ),
            ),
        ];
        for (name, text) in mismatches {
            let pkg = build_package(
                "ledger.csv",
                ledger.as_bytes(),
                &photos,
                false,
                Some(text.as_bytes()),
                &[],
            );
            let path = env.write_pkg(&format!("{name}.zip"), &pkg);
            let err = inspect_photo_package(&path).unwrap_err();
            assert!(
                err.to_string()
                    .contains("PHOTO_PKG_ERR:invalid_export_manifest"),
                "case={name} err={err}"
            );
        }
        // 整行损坏摘要只能占该行唯一一条，不能与其他跳过项或重复项并存。
        let (name, invalid) = (
            "whole-row-duplicate",
            format!("{whole_row_item},{whole_row_item}"),
        );
        let text = format!(
            r#"{{"format":"photo-package-v1","kind":"export","exported_at_ms":1,"ledger_file":"ledger.csv","ledger_rows":2,"photos_included":1,"photo_bytes":{photo_len},"missing_count":0,"unsupported_count":0,"missing_photos":[],"unsupported_photos":[],"invalid_refs":[{invalid}]}}"#
        );
        let pkg = build_package(
            "ledger.csv",
            ledger.as_bytes(),
            &photos,
            false,
            Some(text.as_bytes()),
            &[],
        );
        let path = env.write_pkg(&format!("{name}.zip"), &pkg);
        let err = inspect_photo_package(&path).unwrap_err();
        assert!(
            err.to_string()
                .contains("PHOTO_PKG_ERR:invalid_export_manifest"),
            "case={name} err={err}"
        );
        let ok = manifest(
            2,
            1,
            i64::try_from(photo_len).unwrap(),
            &missing_item("1", "null", "book_1/x.jpg"),
            "",
            "",
        );
        let pkg = build_package(
            "ledger.csv",
            ledger.as_bytes(),
            &photos,
            false,
            Some(ok.as_bytes()),
            &[],
        );
        let path = env.write_pkg("manifest-consistent.zip", &pkg);
        inspect_photo_package(&path).unwrap();
        let err = validate_export_manifest(
            ok.as_bytes(),
            PhotoLedgerKind::Xlsx,
            LedgerVersion::V1,
            None,
            2,
            1,
            i64::try_from(photo_len).unwrap(),
        )
        .unwrap_err();
        assert!(
            err.to_string()
                .contains("PHOTO_PKG_ERR:invalid_export_manifest"),
            "err={err}"
        );
    }

    #[test]
    fn manifest_exactly_5000_skip_items_passes() {
        let env = TestEnv::new("manifest-5000");
        let ledger = valid_ledger_csv(1);
        let item = r#"{"data_row":1,"source_order":null,"source_index":null,"detail_id":null,"source_batch_id":null,"key":"book_1/x.jpg","reason":"missing_file"}"#;
        let items = vec![item; MAX_SKIP_ITEMS].join(",");
        let manifest = format!(
            r#"{{"format":"photo-package-v1","kind":"export","exported_at_ms":1,"ledger_file":"ledger.csv","ledger_rows":1,"photos_included":0,"photo_bytes":0,"missing_count":{MAX_SKIP_ITEMS},"unsupported_count":0,"missing_photos":[{items}],"unsupported_photos":[],"invalid_refs":[]}}"#
        );
        assert!(manifest.len() as u64 <= MAX_MANIFEST_BYTES);
        let pkg = build_package(
            "ledger.csv",
            ledger.as_bytes(),
            &[],
            false,
            Some(manifest.as_bytes()),
            &[],
        );
        let path = env.write_pkg("manifest-5000.zip", &pkg);
        inspect_photo_package(&path).unwrap();
        let conn = seeded_conn();
        let opts = opts_for(&env.photo_root, PhotoImportMode::New);
        let report = run_import(&conn, 1, &path, &opts).unwrap();
        assert_eq!(report.imported, 1);
        assert_eq!(report.photos_linked, 0);
    }

    #[test]
    fn preinspect_reports_ledger_sha_and_photo_totals_only() {
        let env = TestEnv::new("preinspect-good");
        let ledger = valid_ledger_csv(2);
        let p1 = jpeg(b"preinspect-1");
        let p2 = png(b"preinspect-2");
        let pkg = build_package(
            "ledger.csv",
            ledger.as_bytes(),
            &[
                pkg_photo(1, 1, "photos/r1/1.jpg", p1.clone()),
                pkg_photo(2, 1, "photos/r2/1.png", p2.clone()),
            ],
            false,
            None,
            &[],
        );
        let path = env.write_pkg("preinspect-good.zip", &pkg);
        let pre = preinspect_photo_package(&path).unwrap();
        assert_eq!(pre.ledger_kind, PhotoLedgerKind::Csv);
        assert_eq!(pre.ledger_sha256, sha256_hex(ledger.as_bytes()));
        assert_eq!(pre.total_photos, 2);
        assert_eq!(
            pre.total_uncompressed_bytes,
            i64::try_from(p1.len() + p2.len()).unwrap()
        );
    }

    #[test]
    fn preinspect_rejects_unsafe_path_encryption_and_central_directory_limits() {
        let env = TestEnv::new("preinspect-negative");
        let ledger = valid_ledger_csv(1);
        let photos_header = "数据行号,图片顺序,图片路径,SHA256\r\n";

        let unsafe_pkg = build_zip(&[
            (
                "../escape.txt".into(),
                b"x".to_vec(),
                CompressionMethod::Stored,
            ),
            (
                "ledger.csv".into(),
                ledger.as_bytes().to_vec(),
                CompressionMethod::Stored,
            ),
            (
                "photos.csv".into(),
                photos_header.as_bytes().to_vec(),
                CompressionMethod::Stored,
            ),
        ]);
        let path = env.write_pkg("preinspect-unsafe.zip", &unsafe_pkg);
        let err = preinspect_photo_package(&path).unwrap_err();
        assert!(
            err.to_string().contains("PHOTO_PKG_ERR:unsafe_path"),
            "err={err}"
        );

        let mut writer = ZipWriter::new(Cursor::new(Vec::new()));
        let plain = SimpleFileOptions::default().compression_method(CompressionMethod::Stored);
        writer.start_file("ledger.csv", plain).unwrap();
        writer.write_all(ledger.as_bytes()).unwrap();
        writer
            .start_file(
                "photos.csv",
                SimpleFileOptions::default().with_aes_encryption(zip::AesMode::Aes256, "pw"),
            )
            .unwrap();
        writer.write_all(photos_header.as_bytes()).unwrap();
        let encrypted = writer.finish().unwrap().into_inner();
        let path = env.write_pkg("preinspect-encrypted.zip", &encrypted);
        let err = preinspect_photo_package(&path).unwrap_err();
        assert!(
            err.to_string().contains("PHOTO_PKG_ERR:encrypted_zip"),
            "err={err}"
        );

        let too_many_entries: Vec<(String, Vec<u8>, CompressionMethod)> = (0..=MAX_ZIP_ENTRIES)
            .map(|i| {
                (
                    format!("photos/f{i}.jpg"),
                    Vec::new(),
                    CompressionMethod::Stored,
                )
            })
            .collect();
        let path = env.write_pkg("preinspect-entries.zip", &build_zip(&too_many_entries));
        let err = preinspect_photo_package(&path).unwrap_err();
        assert!(
            err.to_string().contains("PHOTO_PKG_ERR:too_many_entries"),
            "err={err}"
        );

        let mut too_many_photos_entries = vec![
            (
                "ledger.csv".to_string(),
                ledger.as_bytes().to_vec(),
                CompressionMethod::Stored,
            ),
            (
                "photos.csv".to_string(),
                photos_header.as_bytes().to_vec(),
                CompressionMethod::Stored,
            ),
        ];
        too_many_photos_entries.extend((0..=MAX_PHOTOS).map(|i| {
            (
                format!("photos/f{i}.jpg"),
                Vec::new(),
                CompressionMethod::Stored,
            )
        }));
        let path = env.write_pkg(
            "preinspect-photos.zip",
            &build_zip(&too_many_photos_entries),
        );
        let err = preinspect_photo_package(&path).unwrap_err();
        assert!(
            err.to_string().contains("PHOTO_PKG_ERR:too_many_photos"),
            "err={err}"
        );

        let mut huge_photo = vec![0u8; usize::try_from(MAX_PHOTO_BYTES).unwrap() + 1];
        huge_photo[..3].copy_from_slice(&[0xFF, 0xD8, 0xFF]);
        let huge_pkg = build_zip(&[
            (
                "ledger.csv".into(),
                ledger.as_bytes().to_vec(),
                CompressionMethod::Stored,
            ),
            (
                "photos.csv".into(),
                photos_header.as_bytes().to_vec(),
                CompressionMethod::Stored,
            ),
            (
                "photos/r1/1.jpg".into(),
                huge_photo,
                CompressionMethod::Stored,
            ),
        ]);
        let path = env.write_pkg("preinspect-huge-photo.zip", &huge_pkg);
        let err = preinspect_photo_package(&path).unwrap_err();
        assert!(
            err.to_string().contains("PHOTO_PKG_ERR:photo_too_large"),
            "err={err}"
        );

        let mut ratio_writer = ZipWriter::new(Cursor::new(Vec::new()));
        ratio_writer.start_file("ledger.csv", plain).unwrap();
        ratio_writer.write_all(ledger.as_bytes()).unwrap();
        ratio_writer.start_file("photos.csv", plain).unwrap();
        ratio_writer.write_all(photos_header.as_bytes()).unwrap();
        ratio_writer
            .start_file(
                "photos/r1/1.jpg",
                SimpleFileOptions::default().compression_method(CompressionMethod::Deflated),
            )
            .unwrap();
        ratio_writer.write_all(&vec![0u8; 1024 * 1024]).unwrap();
        let ratio_pkg = ratio_writer.finish().unwrap().into_inner();
        let path = env.write_pkg("preinspect-ratio.zip", &ratio_pkg);
        let err = preinspect_photo_package(&path).unwrap_err();
        assert!(
            err.to_string().contains("PHOTO_PKG_ERR:compression_ratio"),
            "err={err}"
        );

        let oversized_zip = env.base.join("preinspect-oversized.zip");
        let file = std::fs::File::create(&oversized_zip).unwrap();
        file.set_len(MAX_ZIP_BYTES + 1).unwrap();
        drop(file);
        let err = preinspect_photo_package(&oversized_zip).unwrap_err();
        assert!(
            err.to_string().contains("PHOTO_PKG_ERR:package_too_large"),
            "err={err}"
        );
    }

    #[test]
    fn photos_csv_requires_ascii_integers_and_lower_hex() {
        let env = TestEnv::new("photos-csv-strict");
        let ledger = valid_ledger_csv(2);
        let photo = jpeg(b"strict-photo");
        let sha = sha256_hex(&photo);
        let cases = [
            (
                "row-space",
                format!("数据行号,图片顺序,图片路径,SHA256\r\n 1,1,photos/r1/1.jpg,{sha}\r\n"),
                "invalid_manifest_row",
            ),
            (
                "order-plus",
                format!("数据行号,图片顺序,图片路径,SHA256\r\n1,+1,photos/r1/1.jpg,{sha}\r\n"),
                "invalid_manifest_row",
            ),
            (
                "whitespace-row",
                "数据行号,图片顺序,图片路径,SHA256\r\n   \r\n".to_string(),
                "invalid_manifest_row",
            ),
            (
                "bad-sha",
                "数据行号,图片顺序,图片路径,SHA256\r\n1,1,photos/r1/1.jpg,ABCDEF\r\n".to_string(),
                "hash_mismatch",
            ),
        ];
        for (name, csv, code) in cases {
            let bytes = build_zip(&[
                (
                    "ledger.csv".into(),
                    ledger.clone().into_bytes(),
                    CompressionMethod::Stored,
                ),
                (
                    "photos.csv".into(),
                    csv.into_bytes(),
                    CompressionMethod::Stored,
                ),
                (
                    "photos/r1/1.jpg".into(),
                    photo.clone(),
                    CompressionMethod::Stored,
                ),
            ]);
            let path = env.write_pkg(&format!("{name}.zip"), &bytes);
            let err = inspect_photo_package(&path).unwrap_err();
            assert!(
                err.to_string().contains(&format!("PHOTO_PKG_ERR:{code}")),
                "case={name} err={err}"
            );
        }
    }

    #[test]
    fn sanitize_source_file_name_matches_contract() {
        assert_eq!(
            sanitize_source_file_name(" C:/fake/path/Picked Package.zip "),
            "Picked Package.zip"
        );
        assert_eq!(
            sanitize_source_file_name("C:\\fake\\path\\picked.zip"),
            "picked.zip"
        );
        assert_eq!(sanitize_source_file_name(" . "), "");
        assert_eq!(sanitize_source_file_name(".."), "");
        assert_eq!(sanitize_source_file_name(".\u{1}"), "");
        assert_eq!(sanitize_source_file_name("..\u{1} "), "");
        assert_eq!(sanitize_source_file_name("a\u{1}b.zip"), "ab.zip");
        let long = format!("{}.zip", "字".repeat(300));
        assert_eq!(sanitize_source_file_name(&long).chars().count(), 200);
    }

    fn setup_supplementable(conn: &Connection, rows: usize) -> (String, i64) {
        let ledger = valid_ledger_csv(rows);
        let report =
            import_book_from_str_with(conn, 1, TZ_CN, &ledger, "base.csv", NOW_MS, false).unwrap();
        assert_eq!(report.imported, i64::try_from(rows).unwrap());
        (ledger, report.batch_id)
    }

    #[test]
    fn supplement_probe_apply_list_and_undo() {
        let env = TestEnv::new("supplement");
        let conn = seeded_conn();
        let (ledger, base_batch) = setup_supplementable(&conn, 4);
        let p1 = jpeg(b"supp-1");
        let p2 = webp(b"supp-2");
        let sha1 = sha256_hex(&p1);
        let sha2 = sha256_hex(&p2);
        let key1 = format!("book_1/import_{sha1}.jpg");
        let key2 = format!("book_1/import_{sha2}.webp");
        let photos = vec![
            pkg_photo(1, 1, "photos/r1/1.jpg", p1.clone()),
            pkg_photo(3, 1, "photos/r3/1.webp", p2.clone()),
        ];
        let pkg = build_package("ledger.csv", ledger.as_bytes(), &photos, false, None, &[]);
        let path = env.write_pkg("supplement.zip", &pkg);

        let probe = probe_photo_package(&conn, 1, &path).unwrap();
        assert_eq!(probe.supplement_target_batch_id, base_batch);
        assert_eq!(probe.supplement_target_row_count, 4);
        assert_eq!(probe.supplement_target_file_name, "base.csv");
        assert_eq!(probe.supplement_target_imported_at_ms, NOW_MS);
        assert_eq!(probe.conflict_rows, 0);
        assert!(probe.conflict_items.is_empty());
        assert_eq!(probe.invalid_img_rows, 0);

        let mut opts = opts_for(&env.photo_root, PhotoImportMode::SupplementExisting);
        opts.source_file_name = "C:/tmp/fake/Picked Package.zip".to_string();
        let report = run_import(&conn, 1, &path, &opts).unwrap();
        assert_eq!(report.mode, PhotoImportMode::SupplementExisting);
        assert_eq!(report.imported, 0);
        assert_eq!(report.batch_id, 0);
        assert_eq!(report.supplemented_batch_id, base_batch);
        assert!(report.supplement_id > 0);
        assert_eq!(report.affected_rows, 2);
        assert_eq!(report.photos_linked, 2);
        assert_eq!(report.photos_written, 2);
        assert_eq!(report.photos_reused, 0);
        assert_eq!(detail_count(&conn), 4, "补图不新增明细");
        let batch_count: i64 = conn
            .query_row("SELECT COUNT(*) FROM import_batches", [], |row| row.get(0))
            .unwrap();
        assert_eq!(batch_count, 1, "补图不新建批次");
        let jsons = all_detail_jsons(&conn);
        assert_eq!(
            crate::photo_sync::parse_photo_refs(jsons[0].as_deref()),
            vec![key1.clone()]
        );
        assert_eq!(jsons[1], None);
        assert_eq!(
            crate::photo_sync::parse_photo_refs(jsons[2].as_deref()),
            vec![key2.clone()]
        );
        assert_eq!(jsons[3], None);
        let (stored_name, affected_rows, undone): (String, i64, Option<i64>) = conn
            .query_row(
                "SELECT source_file_name, affected_rows, undone_at_ms FROM photo_supplement_ops WHERE id = ?1",
                [report.supplement_id],
                |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
            )
            .unwrap();
        assert_eq!(stored_name, "Picked Package.zip");
        assert_eq!(affected_rows, 2);
        assert_eq!(undone, None);
        let item_count: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM photo_supplement_items WHERE supplement_id = ?1",
                [report.supplement_id],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(item_count, 2);
        assert!(env.book_dir(1).join(format!("import_{sha1}.jpg")).is_file());
        assert!(env
            .book_dir(1)
            .join(format!("import_{sha2}.webp"))
            .is_file());
        assert!(!env.staging_dir(1).exists());

        let list = list_photo_supplements(&conn, 1, base_batch).unwrap();
        assert_eq!(list.len(), 1);
        assert_eq!(list[0].supplement_id, report.supplement_id);
        assert_eq!(list[0].batch_id, base_batch);
        assert_eq!(list[0].created_at_ms, NOW_MS);
        assert_eq!(list[0].affected_rows, 2);
        assert_eq!(list[0].source_file_name, "Picked Package.zip");
        assert_eq!(list[0].undone_at_ms, None);

        // 补图后 probe 只给计数与有效冲突行摘要（最多 200 条，不含文本）。
        let probe2 = probe_photo_package(&conn, 1, &path).unwrap();
        assert_eq!(probe2.conflict_rows, 2);
        assert_eq!(probe2.conflict_items.len(), 2);
        assert_eq!(probe2.conflict_items[0].data_row, 1);
        assert_eq!(probe2.conflict_items[0].existing_photo_count, 1);
        assert_eq!(probe2.conflict_items[1].data_row, 3);
        assert_eq!(probe2.invalid_img_rows, 0);
        let err = run_import(&conn, 1, &path, &opts).unwrap_err();
        assert!(
            err.to_string().contains("supplement_target_has_photos"),
            "err={err}"
        );

        // 撤销：仅移除本次新增键，文件无引用即删，审计保留。
        let undo = undo_photo_supplement(
            &conn,
            1,
            &env.photo_root,
            report.supplement_id,
            NOW_MS + 9000,
        )
        .unwrap();
        assert_eq!(undo.supplement_id, report.supplement_id);
        assert_eq!(undo.affected_rows, 2);
        assert_eq!(undo.removed_keys, 2);
        assert_eq!(undo.removed_files, 2);
        assert!(all_detail_jsons(&conn).iter().all(Option::is_none));
        assert!(!env.book_dir(1).join(format!("import_{sha1}.jpg")).exists());
        assert!(!env.book_dir(1).join(format!("import_{sha2}.webp")).exists());
        let list = list_photo_supplements(&conn, 1, base_batch).unwrap();
        assert_eq!(list.len(), 1, "撤销后审计记录保留");
        assert_eq!(list[0].undone_at_ms, Some(NOW_MS + 9000));
        let err = undo_photo_supplement(
            &conn,
            1,
            &env.photo_root,
            report.supplement_id,
            NOW_MS + 10_000,
        )
        .unwrap_err();
        assert!(
            err.to_string().contains("supplement_already_undone"),
            "err={err}"
        );
        let err = undo_photo_supplement(&conn, 1, &env.photo_root, 999_999, NOW_MS).unwrap_err();
        assert!(
            err.to_string().contains("supplement_not_found"),
            "err={err}"
        );
        let err = list_photo_supplements(&conn, 2, base_batch).unwrap_err();
        assert!(
            err.to_string().contains("supplement_cross_book"),
            "err={err}"
        );
        let err = list_photo_supplements(&conn, 1, 999_999).unwrap_err();
        assert!(
            err.to_string().contains("supplement_batch_not_found"),
            "err={err}"
        );
    }

    #[test]
    fn supplement_undo_preserves_other_supplements_and_protects_manual_edits() {
        let env = TestEnv::new("supplement-multi");
        let conn = seeded_conn();
        let (ledger, base_batch) = setup_supplementable(&conn, 3);
        let p1 = jpeg(b"multi-1");
        let p2 = jpeg(b"multi-2");
        let sha1 = sha256_hex(&p1);
        let pkg1 = build_package(
            "ledger.csv",
            ledger.as_bytes(),
            &[pkg_photo(1, 1, "photos/r1/1.jpg", p1.clone())],
            false,
            None,
            &[],
        );
        let pkg2 = build_package(
            "ledger.csv",
            ledger.as_bytes(),
            &[pkg_photo(2, 1, "photos/r2/1.jpg", p2.clone())],
            false,
            None,
            &[],
        );
        let path1 = env.write_pkg("s1.zip", &pkg1);
        let path2 = env.write_pkg("s2.zip", &pkg2);
        let opts = opts_for(&env.photo_root, PhotoImportMode::SupplementExisting);
        let r1 = run_import(&conn, 1, &path1, &opts).unwrap();
        // 已有图片的批次再次补图被拒绝（整包 supplement_target_has_photos）。
        let err = run_import(&conn, 1, &path2, &opts).unwrap_err();
        assert!(
            err.to_string().contains("supplement_target_has_photos"),
            "err={err}"
        );

        // 模拟用户后来在同一行追加了另一张图片键（保留原键/人工键）。
        let detail1: i64 = conn
            .query_row(
                "SELECT id FROM details WHERE import_batch_id = ?1 ORDER BY id ASC LIMIT 1",
                [base_batch],
                |row| row.get(0),
            )
            .unwrap();
        let supplemented_key = format!("book_1/import_{sha1}.jpg");
        let manual_json = format!(r#"{{"s":["book_1/manual.jpg","{supplemented_key}"]}}"#);
        conn.execute(
            "UPDATE details SET img_json = ?1 WHERE id = ?2",
            rusqlite::params![manual_json, detail1],
        )
        .unwrap();

        // 撤销只移除本次补图新增的键，人工键保留；无引用文件删除，人工键文件不动。
        let undo1 =
            undo_photo_supplement(&conn, 1, &env.photo_root, r1.supplement_id, NOW_MS + 1).unwrap();
        assert_eq!(
            (undo1.affected_rows, undo1.removed_keys, undo1.removed_files),
            (1, 1, 1)
        );
        let jsons = all_detail_jsons(&conn);
        assert_eq!(jsons[0].as_deref(), Some(r#"{"s":["book_1/manual.jpg"]}"#));
        assert!(!env.book_dir(1).join(format!("import_{sha1}.jpg")).exists());

        // 人工修改导致保护性失败：新增键被人工替换后拒绝撤销、不覆盖、不删文件。
        let conn = seeded_conn();
        let (ledger, base_batch) = setup_supplementable(&conn, 3);
        let p3 = jpeg(b"multi-3");
        let sha3 = sha256_hex(&p3);
        let pkg3 = build_package(
            "ledger.csv",
            ledger.as_bytes(),
            &[pkg_photo(3, 1, "photos/r3/1.jpg", p3.clone())],
            false,
            None,
            &[],
        );
        let path3 = env.write_pkg("s3.zip", &pkg3);
        let r3 = run_import(&conn, 1, &path3, &opts).unwrap();
        let detail3: i64 = conn
            .query_row(
                "SELECT id FROM details WHERE import_batch_id = ?1 ORDER BY id ASC LIMIT 1 OFFSET 2",
                [base_batch],
                |row| row.get(0),
            )
            .unwrap();
        conn.execute(
            "UPDATE details SET img_json = '{\"s\":[\"book_1/other.jpg\"]}' WHERE id = ?1",
            [detail3],
        )
        .unwrap();
        let err = undo_photo_supplement(&conn, 1, &env.photo_root, r3.supplement_id, NOW_MS + 2)
            .unwrap_err();
        assert!(
            err.to_string().contains("supplement_batch_modified"),
            "err={err}"
        );
        let undone: Option<i64> = conn
            .query_row(
                "SELECT undone_at_ms FROM photo_supplement_ops WHERE id = ?1",
                [r3.supplement_id],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(undone, None);
        assert!(env.book_dir(1).join(format!("import_{sha3}.jpg")).is_file());
        let jsons = all_detail_jsons(&conn);
        assert_eq!(jsons[2].as_deref(), Some("{\"s\":[\"book_1/other.jpg\"]}"));

        // 跨账本撤销拒绝（仍是未撤销操作）。
        let err = undo_photo_supplement(&conn, 2, &env.photo_root, r3.supplement_id, NOW_MS + 3)
            .unwrap_err();
        assert!(
            err.to_string().contains("supplement_cross_book"),
            "err={err}"
        );
    }

    #[test]
    fn undo_rejects_detail_reassigned_to_other_batch() {
        let env = TestEnv::new("supplement-batch-reassign");
        let conn = seeded_conn();
        let (ledger, base_batch) = setup_supplementable(&conn, 1);
        let photo = jpeg(b"reassign-1");
        let sha = sha256_hex(&photo);
        let pkg = build_package(
            "ledger.csv",
            ledger.as_bytes(),
            &[pkg_photo(1, 1, "photos/r1/1.jpg", photo)],
            false,
            None,
            &[],
        );
        let path = env.write_pkg("reassign.zip", &pkg);
        let opts = opts_for(&env.photo_root, PhotoImportMode::SupplementExisting);
        let report = run_import(&conn, 1, &path, &opts).unwrap();
        let detail_id: i64 = conn
            .query_row(
                "SELECT id FROM details WHERE import_batch_id = ?1",
                [base_batch],
                |row| row.get(0),
            )
            .unwrap();
        conn.execute(
            "INSERT INTO import_batches(book_id, source, file_name, created_ms, total, imported, skipped, status, deleted)
             VALUES (1, 'test', 'other.csv', ?1, 1, 1, 0, 0, 0)",
            [NOW_MS],
        )
        .unwrap();
        let other_batch = conn.last_insert_rowid();
        conn.execute(
            "UPDATE details SET import_batch_id = ?1 WHERE id = ?2",
            rusqlite::params![other_batch, detail_id],
        )
        .unwrap();

        let err =
            undo_photo_supplement(&conn, 1, &env.photo_root, report.supplement_id, NOW_MS + 1)
                .unwrap_err();
        assert!(
            err.to_string().contains("supplement_batch_modified"),
            "err={err}"
        );
        let undone: Option<i64> = conn
            .query_row(
                "SELECT undone_at_ms FROM photo_supplement_ops WHERE id = ?1",
                [report.supplement_id],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(undone, None);
        assert!(all_detail_jsons(&conn)[0].is_some());
        assert!(env.book_dir(1).join(format!("import_{sha}.jpg")).is_file());
    }

    #[test]
    fn undo_preserves_key_claimed_by_another_active_supplement() {
        let env = TestEnv::new("supplement-shared");
        let conn = seeded_conn();
        let (ledger, base_batch) = setup_supplementable(&conn, 1);
        let photo = jpeg(b"shared-supplement");
        let sha = sha256_hex(&photo);
        let key = format!("book_1/import_{sha}.jpg");
        let pkg = build_package(
            "ledger.csv",
            ledger.as_bytes(),
            &[pkg_photo(1, 1, "photos/r1/1.jpg", photo)],
            false,
            None,
            &[],
        );
        let path = env.write_pkg("shared.zip", &pkg);
        let opts = opts_for(&env.photo_root, PhotoImportMode::SupplementExisting);
        let first = run_import(&conn, 1, &path, &opts).unwrap();
        assert_eq!(first.photos_written, 1);

        // 模拟人工清空图片后再次补图，同一键同时属于两次未撤销补图。
        conn.execute(
            "UPDATE details SET img_json = NULL WHERE import_batch_id = ?1",
            [base_batch],
        )
        .unwrap();
        let second = run_import(&conn, 1, &path, &opts).unwrap();
        assert_eq!(second.photos_reused, 1);
        let expected_json = format!(r#"{{"s":["{key}"]}}"#);
        assert_eq!(
            all_detail_jsons(&conn)[0].as_deref(),
            Some(expected_json.as_str())
        );

        let undo_first =
            undo_photo_supplement(&conn, 1, &env.photo_root, first.supplement_id, NOW_MS + 1)
                .unwrap();
        assert_eq!(
            (
                undo_first.affected_rows,
                undo_first.removed_keys,
                undo_first.removed_files
            ),
            (0, 0, 0)
        );
        assert_eq!(
            all_detail_jsons(&conn)[0].as_deref(),
            Some(expected_json.as_str())
        );
        assert!(env.book_dir(1).join(format!("import_{sha}.jpg")).is_file());
        let list = list_photo_supplements(&conn, 1, base_batch).unwrap();
        assert_eq!(list[0].undone_at_ms, Some(NOW_MS + 1));
        assert_eq!(list[1].undone_at_ms, None);

        let undo_second =
            undo_photo_supplement(&conn, 1, &env.photo_root, second.supplement_id, NOW_MS + 2)
                .unwrap();
        assert_eq!(
            (
                undo_second.affected_rows,
                undo_second.removed_keys,
                undo_second.removed_files
            ),
            (1, 1, 1)
        );
        assert_eq!(all_detail_jsons(&conn)[0], None);
        assert!(!env.book_dir(1).join(format!("import_{sha}.jpg")).exists());
    }

    #[test]
    fn supplement_target_batch_rules() {
        let env = TestEnv::new("supplement-rules");
        // 无匹配批次。
        let conn = seeded_conn();
        let ledger = valid_ledger_csv(2);
        let pkg = build_package(
            "ledger.csv",
            ledger.as_bytes(),
            &[pkg_photo(1, 1, "photos/r1/1.jpg", jpeg(b"rule-1"))],
            false,
            None,
            &[],
        );
        let path = env.write_pkg("rule.zip", &pkg);
        let opts = opts_for(&env.photo_root, PhotoImportMode::SupplementExisting);
        let err = run_import(&conn, 1, &path, &opts).unwrap_err();
        assert!(
            err.to_string().contains("supplement_batch_not_found"),
            "err={err}"
        );
        assert!(!env.staging_dir(1).exists());

        // 明细被软删/拆分改动。
        let conn = seeded_conn();
        let (_ledger, base_batch) = setup_supplementable(&conn, 2);
        let detail1: i64 = conn
            .query_row(
                "SELECT id FROM details WHERE import_batch_id = ?1 ORDER BY id ASC LIMIT 1",
                [base_batch],
                |row| row.get(0),
            )
            .unwrap();
        conn.execute("UPDATE details SET deleted = 1 WHERE id = ?1", [detail1])
            .unwrap();
        let err = run_import(&conn, 1, &path, &opts).unwrap_err();
        assert!(
            err.to_string().contains("supplement_batch_modified"),
            "err={err}"
        );
        conn.execute("UPDATE details SET deleted = 0 WHERE id = ?1", [detail1])
            .unwrap();
        conn.execute(
            "INSERT INTO details(book_id, detail_type, from_src, time_ms, amount_cents, currency_id, currency_rate_x1000, split_parent_id, last_update_ms)
             VALUES (1, 0, 0, ?1, 100, 0, 1000, ?2, ?1)",
            rusqlite::params![NOW_MS, detail1],
        )
        .unwrap();
        let err = run_import(&conn, 1, &path, &opts).unwrap_err();
        assert!(
            err.to_string().contains("supplement_batch_modified"),
            "err={err}"
        );

        // 其他明细被合并进批次明细同样视为批次被改动。
        let conn = seeded_conn();
        let (_ledger, base_batch) = setup_supplementable(&conn, 2);
        let detail1: i64 = conn
            .query_row(
                "SELECT id FROM details WHERE import_batch_id = ?1 ORDER BY id ASC LIMIT 1",
                [base_batch],
                |row| row.get(0),
            )
            .unwrap();
        conn.execute(
            "INSERT INTO details(book_id, detail_type, from_src, time_ms, amount_cents, currency_id, currency_rate_x1000, last_update_ms)
             VALUES (1, 0, 0, ?1, 100, 0, 1000, ?1)",
            [NOW_MS],
        )
        .unwrap();
        let external_id = conn.last_insert_rowid();
        conn.execute(
            "UPDATE details SET merged_into_id = ?1 WHERE id = ?2",
            rusqlite::params![detail1, external_id],
        )
        .unwrap();
        let err = run_import(&conn, 1, &path, &opts).unwrap_err();
        assert!(
            err.to_string().contains("supplement_batch_modified"),
            "err={err}"
        );
    }

    #[test]
    fn supplement_with_zero_mappings_is_noop_success() {
        let env = TestEnv::new("supplement-empty");
        let conn = seeded_conn();
        let (ledger, base_batch) = setup_supplementable(&conn, 2);
        let pkg = build_package("ledger.csv", ledger.as_bytes(), &[], false, None, &[]);
        let path = env.write_pkg("empty-supp.zip", &pkg);
        let opts = opts_for(&env.photo_root, PhotoImportMode::SupplementExisting);
        let report = run_import(&conn, 1, &path, &opts).unwrap();
        assert_eq!(report.affected_rows, 0);
        assert_eq!(report.photos_linked, 0);
        assert_eq!(report.supplemented_batch_id, base_batch);
        assert!(all_detail_jsons(&conn).iter().all(Option::is_none));
    }

    fn setup_batch_with_img_json(conn: &Connection, images: &[Option<&str>]) -> (String, i64) {
        let rows = images.len();
        let ledger = valid_ledger_csv(rows);
        let sha = sha256_hex(ledger.as_bytes());
        conn.execute(
            "INSERT INTO import_batches(book_id, source, file_name, created_ms, total, imported, skipped, status, deleted)
             VALUES (1, 'csv', 'base.csv', ?1, ?2, ?2, 0, 1, 0)",
            rusqlite::params![NOW_MS, i64::try_from(rows).unwrap()],
        )
        .unwrap();
        let batch_id = conn.last_insert_rowid();
        for (index, img) in images.iter().enumerate() {
            conn.execute(
                "INSERT INTO details(book_id, detail_type, from_src, time_ms, amount_cents, currency_id, currency_rate_x1000, img_json, import_batch_id, last_update_ms)
                 VALUES (1, 0, 4, ?1, 100, 0, 1000, ?2, ?3, ?1)",
                rusqlite::params![NOW_MS + i64::try_from(index).unwrap(), *img, batch_id],
            )
            .unwrap();
        }
        ConfigRepo::new(conn)
            .set(&fingerprint_key(1, &sha), &batch_id.to_string())
            .unwrap();
        (ledger, batch_id)
    }

    #[test]
    fn conflict_summary_counts_201_and_exact_200() {
        let env = TestEnv::new("conflict-201");
        let conn = seeded_conn();
        let valid = r#"{"s":["book_1/x.jpg"]}"#;
        let images_201: Vec<Option<&str>> = vec![Some(valid); 201];
        let (ledger, _batch) = setup_batch_with_img_json(&conn, &images_201);
        let pkg = build_package("ledger.csv", ledger.as_bytes(), &[], false, None, &[]);
        let path = env.write_pkg("probe-201.zip", &pkg);
        let probe = probe_photo_package(&conn, 1, &path).unwrap();
        assert_eq!(probe.conflict_rows, 201);
        assert_eq!(probe.conflict_items.len(), 200);
        assert_eq!(probe.conflict_items[0].data_row, 1);
        assert_eq!(probe.conflict_items[199].data_row, 200);
        assert_eq!(probe.conflict_items[0].existing_photo_count, 1);
        assert_eq!(probe.invalid_img_rows, 0);

        let conn = seeded_conn();
        let images_200: Vec<Option<&str>> = vec![Some(valid); 200];
        let (ledger, _batch) = setup_batch_with_img_json(&conn, &images_200);
        let pkg = build_package("ledger.csv", ledger.as_bytes(), &[], false, None, &[]);
        let path = env.write_pkg("probe-200.zip", &pkg);
        let probe = probe_photo_package(&conn, 1, &path).unwrap();
        assert_eq!(probe.conflict_rows, 200);
        assert_eq!(probe.conflict_items.len(), 200);
        assert_eq!(probe.conflict_items[199].data_row, 200);
        assert_eq!(probe.invalid_img_rows, 0);
    }

    #[test]
    fn conflict_summary_mixed_damaged_and_empty_vector() {
        let env = TestEnv::new("conflict-vectors");
        // 混合行：有效键 + 绝对路径 → N/M 各计该行，拒绝补图。
        let conn = seeded_conn();
        let (ledger, _batch) =
            setup_batch_with_img_json(&conn, &[Some(r#"{"s":["book_1/ok.jpg","/绝对路径"]}"#)]);
        let pkg = build_package(
            "ledger.csv",
            ledger.as_bytes(),
            &[pkg_photo(1, 1, "photos/r1/1.jpg", jpeg(b"conflict-1"))],
            false,
            None,
            &[],
        );
        let path = env.write_pkg("mixed.zip", &pkg);
        let probe = probe_photo_package(&conn, 1, &path).unwrap();
        assert_eq!(probe.conflict_rows, 1);
        assert_eq!(probe.conflict_items.len(), 1);
        assert_eq!(probe.conflict_items[0].existing_photo_count, 1);
        assert_eq!(probe.invalid_img_rows, 1);
        let opts = opts_for(&env.photo_root, PhotoImportMode::SupplementExisting);
        let err = run_import(&conn, 1, &path, &opts).unwrap_err();
        assert!(
            err.to_string().contains("supplement_target_has_photos"),
            "err={err}"
        );
        assert!(!env.staging_dir(1).exists());

        // 纯损坏值 → 仅计 M 且拒绝。
        let conn = seeded_conn();
        let (ledger, _batch) = setup_batch_with_img_json(&conn, &[Some("not-json-at-all")]);
        let pkg = build_package(
            "ledger.csv",
            ledger.as_bytes(),
            &[pkg_photo(1, 1, "photos/r1/1.jpg", jpeg(b"conflict-2"))],
            false,
            None,
            &[],
        );
        let path = env.write_pkg("damaged.zip", &pkg);
        let probe = probe_photo_package(&conn, 1, &path).unwrap();
        assert_eq!(probe.conflict_rows, 0);
        assert!(probe.conflict_items.is_empty());
        assert_eq!(probe.invalid_img_rows, 1);
        let err = run_import(&conn, 1, &path, &opts).unwrap_err();
        assert!(
            err.to_string().contains("supplement_target_has_photos"),
            "err={err}"
        );

        // NULL/空串/{}/无引用不计数。
        let conn = seeded_conn();
        let (ledger, _batch) =
            setup_batch_with_img_json(&conn, &[None, Some(""), Some(r#"{"s":[]}"#)]);
        let pkg = build_package(
            "ledger.csv",
            ledger.as_bytes(),
            &[pkg_photo(1, 1, "photos/r1/1.jpg", jpeg(b"conflict-3"))],
            false,
            None,
            &[],
        );
        let path = env.write_pkg("empty.json.zip", &pkg);
        let probe = probe_photo_package(&conn, 1, &path).unwrap();
        assert_eq!(probe.supplement_target_batch_id, _batch);
        assert_eq!(probe.conflict_rows, 0);
        assert!(probe.conflict_items.is_empty());
        assert_eq!(probe.invalid_img_rows, 0);
        let report = run_import(&conn, 1, &path, &opts).unwrap();
        assert_eq!(report.affected_rows, 1);
        assert_eq!(report.supplemented_batch_id, _batch);
    }

    #[test]
    fn current_generation_changed_and_missing_generation() {
        let env = TestEnv::new("current");
        let conn = seeded_conn();
        let ledger = valid_ledger_csv(1);
        let pkg = build_package(
            "ledger.csv",
            ledger.as_bytes(),
            &[pkg_photo(1, 1, "photos/r1/1.jpg", jpeg(b"gen"))],
            false,
            None,
            &[],
        );
        let path = env.write_pkg("gen.zip", &pkg);
        let opts = opts_for(&env.photo_root, PhotoImportMode::New);
        let staged = stage_photo_package(&path, &opts, &PhotoImportHooks::default()).unwrap();
        // 锁外 staging 期间 CURRENT 切换。
        std::fs::create_dir_all(env.photo_root.join("gen-other/photos")).unwrap();
        std::fs::write(env.photo_root.join("CURRENT"), "gen-other").unwrap();
        let err = apply_staged_photo_package(&conn, 1, &opts, staged, &PhotoImportHooks::default())
            .unwrap_err();
        assert!(
            err.to_string().contains("current_generation_changed"),
            "err={err}"
        );
        assert_eq!(detail_count(&conn), 0);
        assert!(!env.staging_dir(1).exists());
        assert!(!env.book_dir(1).exists());

        // 非法 CURRENT。
        std::fs::write(env.photo_root.join("CURRENT"), "book_1").unwrap();
        let err = stage_photo_package(&path, &opts, &PhotoImportHooks::default())
            .err()
            .unwrap();
        assert!(
            err.to_string().contains("invalid_current_generation"),
            "err={err}"
        );
        assert!(!env.staging_dir(1).exists());

        // CURRENT 缺失时按既有规则新建严格代名。
        std::fs::remove_file(env.photo_root.join("CURRENT")).unwrap();
        let report = run_import(&conn, 1, &path, &opts).unwrap();
        assert_eq!(report.photos_written, 1);
        let current = std::fs::read_to_string(env.photo_root.join("CURRENT")).unwrap();
        assert_eq!(current, format!("gen-{NOW_MS}"));
        let sha = sha256_hex(&jpeg(b"gen"));
        assert!(env
            .photo_root
            .join(&current)
            .join("photos/book_1")
            .join(format!("import_{sha}.jpg"))
            .is_file());
    }

    #[test]
    fn panic_after_first_place_cleans_final_files_staging_and_db() {
        let env = TestEnv::new("panic-after-place");
        let conn = seeded_conn();
        let ledger = valid_ledger_csv(1);
        let first_photo = jpeg(b"panic-first");
        let second_photo = jpeg(b"panic-second");
        let pkg = build_package(
            "ledger.csv",
            ledger.as_bytes(),
            &[
                pkg_photo(1, 1, "photos/r1/1.jpg", first_photo.clone()),
                pkg_photo(1, 2, "photos/r1/2.jpg", second_photo),
            ],
            false,
            None,
            &[],
        );
        let path = env.write_pkg("panic.zip", &pkg);
        let opts = opts_for(&env.photo_root, PhotoImportMode::New);
        let staged = stage_photo_package(&path, &opts, &PhotoImportHooks::default()).unwrap();
        let staging_dir = staged.staging_dir.clone();
        let first_final = env
            .book_dir(1)
            .join(format!("import_{}.jpg", sha256_hex(&first_photo)));
        let details_before = detail_count(&conn);
        let batches_before: i64 = conn
            .query_row("SELECT COUNT(*) FROM import_batches", [], |row| row.get(0))
            .unwrap();
        PANIC_AFTER_FIRST_PLACE.with(|flag| flag.set(true));
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            apply_staged_photo_package(&conn, 1, &opts, staged, &PhotoImportHooks::default())
        }));
        assert!(result.is_err(), "注入的 panic 应向上传播供 worker 捕获");
        assert!(
            !first_final.exists(),
            "未提交的新落位文件必须被 RAII 守卫清理"
        );
        let no_leftover_files = !env.book_dir(1).exists()
            || std::fs::read_dir(env.book_dir(1)).unwrap().next().is_none();
        assert!(no_leftover_files, "book 目录不得残留文件");
        assert!(!staging_dir.exists(), "staging 必须由 Drop 清理");
        assert_eq!(detail_count(&conn), details_before);
        let batches_after: i64 = conn
            .query_row("SELECT COUNT(*) FROM import_batches", [], |row| row.get(0))
            .unwrap();
        assert_eq!(batches_after, batches_before);
    }

    #[test]
    fn concurrent_current_publish_does_not_deadlock_import() {
        let env = TestEnv::new("current-concurrent");
        let conn = seeded_conn();
        let ledger = valid_ledger_csv(1);
        let pkg = build_package(
            "ledger.csv",
            ledger.as_bytes(),
            &[pkg_photo(1, 1, "photos/r1/1.jpg", jpeg(b"concurrent"))],
            false,
            None,
            &[],
        );
        let path = env.write_pkg("concurrent.zip", &pkg);
        let root = env.photo_root.clone();
        // 移除 CURRENT，让发布线程首次走 create+publish，随后持续 settle。
        std::fs::remove_file(env.photo_root.join("CURRENT")).unwrap();
        let stop = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
        let stop_thread = stop.clone();
        let publisher = std::thread::spawn(move || {
            while !stop_thread.load(Ordering::Relaxed) {
                let _ = ensure_current_photos_dir(&root, NOW_MS);
            }
        });
        let mut opts = opts_for(&env.photo_root, PhotoImportMode::New);
        opts.allow_duplicate = true;
        for i in 1..=10 {
            opts.session_id = i;
            let report = run_import(&conn, 1, &path, &opts).unwrap();
            assert_eq!(report.photos_written, if i == 1 { 1 } else { 0 });
            assert_eq!(report.photos_reused, if i == 1 { 0 } else { 1 });
        }
        stop.store(true, Ordering::Relaxed);
        publisher.join().unwrap();
        assert_eq!(
            std::fs::read_to_string(env.photo_root.join("CURRENT")).unwrap(),
            format!("gen-{NOW_MS}")
        );
    }
}
