//! 导入只读预检与确认跳过提交（ADR-0096）。
//!
//! - 预检只读：解析/校验标准 CSV/XLSX（v1/v2），不写 DB/config/指纹/明细；
//! - 计数守恒：`total = valid_rows + needs_mapping_rows + invalid_rows`；
//! - 跳过仅接受纯行级 Q4 错误与必跳整组（退款组/组合组）全部成员；
//! - 缺项旧码按非可跳坏行计数；[`MissingItemPolicy`] 留出缺项映射策略 seam，
//!   使后续 Q2 合流可切换分类并复用 `needs_mapping_rows`/`missing_item_unresolved` 守卫。

use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::path::Path;

use rusqlite::{Connection, OptionalExtension};

use rstar_core::detail_type;

use crate::csvio::parse_standard_csv_versioned;
use crate::repo::account::{Account, AccountRepo};
use crate::repo::category::{Category, CategoryGroup, CategoryRepo};
use crate::repo::config::ConfigRepo;
use crate::repo::currency::Currency;
use crate::repo::detail::DetailRepo;
use crate::repo::member::{Member, MemberRepo};
use crate::tabular_import::{
    cell, find_active_import_batch, fingerprint_key, load_lookup_cache, parse_date_only_local,
    parse_strict_datetime_local, parse_type_token, sha256_hex, validate_header,
    validate_row_collect_mode, ImportReport, LookupCache, NameLookup, PreparedRow, RowIssue,
    TabularImportOptions, ERR_PREFIX_CSV, ERR_PREFIX_XLSX, MAX_DATA_ROWS, MAX_ISSUES,
};
use crate::tabular_v2::{
    scan_v2_rows_mode, validate_v2_header, LedgerVersion, PreparedV2Row, V2Role,
};
use crate::xlsx_import::{parse_standard_xlsx_versioned, MAX_FILE_BYTES};
use crate::StorageError;

/// 统一包 `kind=import` 缺大类/缺账户待确认项（按 `(kind, detail_type)` 唯一分组）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BlankFieldItem {
    /// `"group"` 或 `"account"`。
    pub kind: String,
    /// 大类为账单类型 0..3；账户固定 0。
    pub detail_type: i64,
    /// 受影响数据行数。
    pub affected_rows: i64,
    /// 受影响行号样本（源文件物理行号，升序，上限 20 条）。
    pub sample_lines: Vec<i64>,
}

/// 统一包缺大类/缺账户确认选择。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BlankFieldResolution {
    /// `"group"` 或 `"account"`。
    pub kind: String,
    /// 大类为账单类型 0..3；账户固定 0。
    pub detail_type: i64,
    /// `"map_existing"` / `"create"` / `"skip"`。
    pub action: String,
    /// 映射到现有实体的 id（`map_existing` 必填 >0；其余为 0）。
    pub existing_id: i64,
    /// 新建名称（`create` 必填）。
    pub create_name: String,
    /// 新建账户类型 0..7（`create` 且 `kind=="account"` 必填）。
    pub create_account_type: i64,
    /// 新建图标（可选，≤64 字符）。
    pub create_icon: String,
}

/// v2 引用组关系（退款组/组合组），只给行号/关系，不含行键/组合键/名称/原文。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ImportRowGroup {
    /// `"refund"`（退款组）或 `"combo"`（组合组）。
    pub kind: String,
    /// 组内全部数据行 1-based 源行号（升序、无重复）。
    pub lines: Vec<i64>,
    /// 退款组父单行号；组合组为 0。
    pub parent_line: i64,
    /// 组内是否已有 Q4 行级错误；为 true 时整组必跳且全部成员计入 `invalid_rows`。
    pub has_invalid_line: bool,
}

/// 只读预检报告（Storage 内部结构；不新增 Bridge DTO）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ImportPreflight {
    /// 目标账本 id。
    pub book_id: i64,
    /// 目标账本名（供 UI 显示「将导入到：<book_name>」）。
    pub book_name: String,
    /// `"v1"` 或 `"v2"`。
    pub format_version: String,
    /// 源文件字节 SHA-256（提交时绑定）。
    pub source_sha256: String,
    /// 全部数据行数。
    pub total: i64,
    /// 完全合法且可直接写入的有效行数（不含坏行、缺项行与必跳整组成员）。
    pub valid_rows: i64,
    /// 不属必跳整组的纯 Q2 缺项行数；基线策略下恒为 0。
    pub needs_mapping_rows: i64,
    /// Q4 行级错误行 + 必跳整组全部成员行数。
    pub invalid_rows: i64,
    /// v2 引用组关系（v1 为空，按组内最小行号升序）。
    pub groups: Vec<ImportRowGroup>,
    /// 同账本同文件指纹已有存活批次时给批次 id，否则 0。
    pub duplicate_batch_id: i64,
    /// 脱敏坏行明细（最多 200 条；仅 Q4 坏行与非必跳组的旧码缺项坏行）。
    pub issues: Vec<RowIssue>,
    /// `invalid_rows > 200` 时为 true（含必跳整组非坏成员）。
    pub issues_truncated: bool,
    /// 统一包在 Q2 策略下待确认的缺项列表（旧基线预检为空）。
    pub missing_items: Vec<ImportMissingItem>,
    /// 唯一缺项总数 > 200 时为 true。
    pub missing_items_truncated: bool,
}

/// 缺项候选实体（预检响应内仅展示给本地确认页）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ImportEntityOption {
    /// 候选实体 id（当前账本存活项）。
    pub id: i64,
    /// 候选名称（trim 后展示）。
    pub name: String,
    /// `"account"`/`"group"`/`"category"`/`"member"`/`"currency"`。
    pub kind: String,
    /// 分类类实体的账单类型（0..3）；其余为 0。
    pub detail_type: i64,
    /// 小类候选的所属大类名；其余为空。
    pub parent_group_name: String,
}

/// 导入预检中的一个缺失/歧义/冲突实体键（Q2）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ImportMissingItem {
    /// `"account"`/`"group"`/`"category"`/`"member"`/`"currency"`。
    pub kind: String,
    /// 缺项名称（trim 后；仅在本地预检/确认响应内返回）。
    pub name: String,
    /// 大类/小类用 0..3；账户/成员/币种为 0。
    pub detail_type: i64,
    /// 小类上下文所属大类名；其余为空。
    pub parent_group_name: String,
    /// 当前账本存在多个同名存活项，须显式从候选选择。
    pub ambiguous: bool,
    /// `ambiguous = true` 时的当前账本候选（按 id 升序）。
    pub candidates: Vec<ImportEntityOption>,
    /// 小类同名跨父组或与既有存活小类冲突，不能按原名新建。
    pub name_conflict: bool,
    /// `name_conflict = true` 时涉及的父组名（升序去重）。
    pub conflicting_parent_groups: Vec<String>,
}

/// Q2 只读预检报告（在 Q4 预检字段上追加缺项清单）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ImportPreflightPlan {
    /// 目标账本 id。
    pub book_id: i64,
    /// 目标账本名称。
    pub book_name: String,
    /// `"v1"` 或 `"v2"`。
    pub format_version: String,
    /// 源文件字节 SHA-256（提交时绑定）。
    pub source_sha256: String,
    /// 全部数据行数。
    pub total: i64,
    /// 完全合法可直接写入的行数。
    pub valid_rows: i64,
    /// 仅缺 Q2 项、待映射/新建且不属于必跳整组的行数。
    pub needs_mapping_rows: i64,
    /// Q4 坏行 + 必跳整组全部成员数。
    pub invalid_rows: i64,
    /// v2 退款组/组合组行关系（v1 为空，按组内最小行号升序）。
    pub groups: Vec<ImportRowGroup>,
    /// 同账本同文件指纹已有存活批次时给批次 id，否则 0。
    pub duplicate_batch_id: i64,
    /// Q4 行级问题（脱敏，≤200）。
    pub issues: Vec<RowIssue>,
    /// `invalid_rows > 200` 时为 true（含必跳整组非坏成员）。
    pub issues_truncated: bool,
    /// 缺失/歧义/冲突实体去重列表（≤200；只在本地确认页展示）。
    pub missing_items: Vec<ImportMissingItem>,
    /// 唯一缺项总数 > 200 时为 true（确认必拒 `too_many_missing_items`）。
    pub missing_items_truncated: bool,
}

/// 用户对单个缺项确认的显式处理选择（Q2）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ImportItemResolution {
    /// `"account"`/`"group"`/`"category"`/`"member"`/`"currency"`。
    pub kind: String,
    /// 预检缺项键名（trim 后）。
    pub name: String,
    /// 预检缺项键的账单类型（非分类类为 0）。
    pub detail_type: i64,
    /// 预检缺项键的父大类名（仅小类使用）。
    pub parent_group_name: String,
    /// `"map_existing"` 或 `"create"`。
    pub action: String,
    /// 映射目标 id（`map_existing` 必填 >0；`create` 为 0）。
    pub existing_id: i64,
    /// 新建名称（空 = 同 `name`）。
    pub create_name: String,
    /// 新建账户类型（0..7，默认 0）。
    pub create_account_type: i64,
    /// 新建图标（可选，≤64 字符）。
    pub create_icon: String,
}

/// Q2 确认计划提交结果。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ImportPlanCommit {
    /// 统一导入报告（Q4 语义不变）。
    pub report: ImportReport,
    /// 本次事务实际新建账户数（复用/映射不计）。
    pub created_accounts: i64,
    /// 本次事务实际新建大类数。
    pub created_groups: i64,
    /// 本次事务实际新建小类数。
    pub created_categories: i64,
    /// 本次事务实际新建成员数。
    pub created_members: i64,
}

/// 缺项分类策略 seam：`BaselineInvalid` 把缺项旧码计入 `invalid_rows` 且不可跳过；
/// `NeedsMapping` 将其计入 `needs_mapping_rows` 并在跳过提交时触发 `missing_item_unresolved` 守卫。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[allow(dead_code)] // 供策略切换与内部单测构造 NeedsMapping 场景
pub(crate) enum MissingItemPolicy {
    BaselineInvalid,
    NeedsMapping,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Container {
    Csv,
    Xlsx,
}

impl Container {
    fn detect(path: &Path) -> Self {
        let is_xlsx = path
            .extension()
            .and_then(|e| e.to_str())
            .is_some_and(|e| e.eq_ignore_ascii_case("xlsx"));
        if is_xlsx {
            Self::Xlsx
        } else {
            Self::Csv
        }
    }

    fn source(self) -> &'static str {
        match self {
            Self::Csv => "csv",
            Self::Xlsx => "xlsx",
        }
    }

    fn err_prefix(self) -> &'static str {
        match self {
            Self::Csv => ERR_PREFIX_CSV,
            Self::Xlsx => ERR_PREFIX_XLSX,
        }
    }
}

fn read_source_bytes(path: &Path, container: Container) -> Result<Vec<u8>, StorageError> {
    match container {
        Container::Csv => std::fs::read(path)
            .map_err(|e| StorageError::Invalid(format!("{ERR_PREFIX_CSV}io: 读取 CSV 失败: {e}"))),
        Container::Xlsx => {
            let meta = std::fs::metadata(path).map_err(|e| {
                StorageError::Invalid(format!("{ERR_PREFIX_XLSX}io: 读取 XLSX 失败: {e}"))
            })?;
            if meta.len() > MAX_FILE_BYTES {
                return Err(StorageError::Invalid(format!(
                    "{ERR_PREFIX_XLSX}size_limit: XLSX 文件超过 64 MiB 安全上限"
                )));
            }
            std::fs::read(path).map_err(|e| {
                StorageError::Invalid(format!("{ERR_PREFIX_XLSX}io: 读取 XLSX 失败: {e}"))
            })
        }
    }
}

fn source_file_name(path: &Path, container: Container) -> String {
    path.file_name()
        .map(|n| n.to_string_lossy().to_string())
        .unwrap_or_else(|| match container {
            Container::Csv => "import.csv".to_string(),
            Container::Xlsx => "import.xlsx".to_string(),
        })
}

fn stable_err(prefix: &str, code: &str, detail: &str) -> StorageError {
    StorageError::Invalid(format!("{prefix}{code}: {detail}"))
}

/// 缺项类旧码（Q2 可建项/映射对象）：Q4-only 基线不可跳过。
fn is_missing_item_code(code: &str) -> bool {
    matches!(
        code,
        "account_not_found"
            | "target_account_not_found"
            | "group_not_found"
            | "category_not_found"
            | "member_not_found"
            | "account_ambiguous"
            | "target_account_ambiguous"
            | "group_ambiguous"
            | "category_ambiguous"
            | "member_ambiguous"
            | "currency_ambiguous"
            | "csv_currency_unknown"
    )
}

#[derive(Debug)]
struct ScannedRow {
    line: i64,
    cells: Vec<String>,
    q4_error: Option<(&'static str, &'static str)>,
    missing_error: Option<(&'static str, &'static str)>,
    blank_kinds: Vec<&'static str>,
    v1_prepared: Option<PreparedRow>,
    v2_prepared: Option<PreparedV2Row>,
}

#[derive(Debug, Clone)]
struct RawGroup {
    kind: &'static str,
    lines: Vec<i64>,
    parent_line: i64,
}

struct FlowScan {
    version: LedgerVersion,
    format_version: &'static str,
    total: i64,
    rows: Vec<ScannedRow>,
    raw_groups: Vec<RawGroup>,
    fp_key: String,
    duplicate_batch_id: i64,
    opts: TabularImportOptions,
    cache: LookupCache,
    date_only_rows: i64,
}

type CodedError = (&'static str, &'static str);
type PartitionedErrors = (Option<CodedError>, Option<CodedError>);
type FullPartitionedErrors = (Option<CodedError>, Option<CodedError>, Vec<&'static str>);
type VersionedSource = (LedgerVersion, Vec<String>, Vec<(i64, Vec<String>)>);

fn blank_kind_of(code: &str) -> Option<&'static str> {
    match code {
        "__blank_group_required" => Some("group"),
        "__blank_account_required" => Some("account"),
        _ => None,
    }
}

fn partition_errors(errors: Vec<CodedError>) -> PartitionedErrors {
    let mut q4 = None;
    let mut missing = None;
    for (code, reason) in errors {
        if blank_kind_of(code).is_some() {
            continue;
        }
        if is_missing_item_code(code) {
            if missing.is_none() {
                missing = Some((code, reason));
            }
        } else if q4.is_none() {
            q4 = Some((code, reason));
        }
    }
    (q4, missing)
}

fn partition_row_errors_full(cells: &[String], errors: Vec<CodedError>) -> FullPartitionedErrors {
    let mut blanks: Vec<&'static str> = Vec::new();
    for (code, _) in &errors {
        if let Some(kind) = blank_kind_of(code) {
            if !blanks.contains(&kind) {
                blanks.push(kind);
            }
        }
    }
    let without_blanks: Vec<CodedError> = errors
        .iter()
        .copied()
        .filter(|(code, _)| blank_kind_of(code).is_none())
        .collect();
    let blank_currency_fx_unknown = if cell(cells, 13).trim().is_empty()
        && (!cell(cells, 16).trim().is_empty() || !cell(cells, 17).trim().is_empty())
    {
        without_blanks
            .iter()
            .find(|(code, _)| *code == "csv_currency_unknown")
            .copied()
    } else {
        None
    };
    let (mut q4, mut missing) = partition_errors(without_blanks);
    // 空币种的外币快照行无法通过缺项映射修复，即使同行还缺其它 Q2 项也整行按
    // 原错误码 csv_currency_unknown 归 Q4 行级错误。
    if let Some(fx_unknown) = blank_currency_fx_unknown {
        if q4.is_none() {
            q4 = Some(fx_unknown);
        }
        missing = None;
    }
    (q4, missing, blanks)
}

fn parse_versioned(bytes: &[u8], container: Container) -> Result<VersionedSource, StorageError> {
    match container {
        Container::Csv => {
            let text = std::str::from_utf8(bytes).map_err(|_| {
                StorageError::Invalid(format!(
                    "{ERR_PREFIX_CSV}invalid_utf8: CSV 文件须为 UTF-8 编码"
                ))
            })?;
            let (version, (header, rows)) = parse_standard_csv_versioned(text)?;
            Ok((version, header, rows))
        }
        Container::Xlsx => {
            let (version, (header, rows)) = parse_standard_xlsx_versioned(bytes)?;
            Ok((version, header, rows))
        }
    }
}

fn book_name(conn: &Connection, book_id: i64) -> Result<String, StorageError> {
    let name: Option<String> = conn
        .query_row("SELECT name FROM books WHERE id = ?1", [book_id], |r| {
            r.get(0)
        })
        .optional()?;
    Ok(name.unwrap_or_default())
}

/// 解析并扫描源文件（只读）；结构/业务重复错误整单返回 `Err`。
#[allow(clippy::too_many_arguments)]
fn scan_source(
    conn: &Connection,
    book_id: i64,
    container: Container,
    file_name: &str,
    bytes: &[u8],
    now_ms: i64,
    utc_offset_ms: i64,
    reject_duplicate: bool,
) -> Result<FlowScan, StorageError> {
    scan_source_mode(
        conn,
        book_id,
        container,
        file_name,
        bytes,
        now_ms,
        utc_offset_ms,
        reject_duplicate,
        false,
        None,
        &[],
    )
}

/// 解析并扫描源文件（统一包可指定 `package_*` 来源、容错模式与虚拟账户名）。
#[allow(clippy::too_many_arguments)]
fn scan_source_mode(
    conn: &Connection,
    book_id: i64,
    container: Container,
    file_name: &str,
    bytes: &[u8],
    now_ms: i64,
    utc_offset_ms: i64,
    reject_duplicate: bool,
    compat_mode: bool,
    source_override: Option<&'static str>,
    virtual_accounts: &[String],
) -> Result<FlowScan, StorageError> {
    let prefix = container.err_prefix();
    let opts = TabularImportOptions {
        source: source_override.unwrap_or_else(|| container.source()),
        err_prefix: prefix,
        file_name: file_name.to_string(),
        utc_offset_ms,
        now_ms,
        allow_duplicate: !reject_duplicate,
    };
    let (version, header, rows) = parse_versioned(bytes, container)?;
    match version {
        LedgerVersion::V1 => validate_header(&header, prefix)?,
        LedgerVersion::V2 => validate_v2_header(&header, prefix)?,
    }
    if rows.len() > MAX_DATA_ROWS {
        return Err(StorageError::Invalid(format!(
            "{prefix}too_many_rows: 数据行数超过上限 {MAX_DATA_ROWS}"
        )));
    }

    let digest = sha256_hex(bytes);
    let fp_key = fingerprint_key(book_id, &digest);
    let duplicate_batch_id = find_active_import_batch(conn, book_id, &fp_key)?.unwrap_or(0);
    if reject_duplicate && duplicate_batch_id != 0 {
        return Err(StorageError::Invalid(format!(
            "{prefix}duplicate: 文件已于批次 #{duplicate_batch_id} 导入，如需重复导入请允许重复"
        )));
    }

    let mut cache = load_lookup_cache(conn, book_id)?;
    // 统一包账户成员即将新建的账户注入为虚拟唯一项，避免内嵌账单误报缺账户。
    for (idx, name) in virtual_accounts.iter().enumerate() {
        let key = name.trim();
        if key.is_empty() || cache.accounts.contains_key(key) {
            continue;
        }
        let synthetic_id = -1i64 - i64::try_from(idx).unwrap_or(i64::MAX - 1);
        cache
            .accounts
            .insert(key.to_string(), NameLookup::Unique(synthetic_id));
    }
    scan_rows_with_cache_mode(
        conn,
        book_id,
        version,
        &rows,
        opts,
        cache,
        fp_key,
        duplicate_batch_id,
        compat_mode,
    )
}

/// 用给定查找缓存扫描已解析数据行（Q2 建项后注入映射缓存复用完整校验）。
#[allow(clippy::too_many_arguments)]
fn scan_rows_with_cache(
    conn: &Connection,
    book_id: i64,
    version: LedgerVersion,
    rows: &[(i64, Vec<String>)],
    opts: TabularImportOptions,
    cache: LookupCache,
    fp_key: String,
    duplicate_batch_id: i64,
) -> Result<FlowScan, StorageError> {
    scan_rows_with_cache_mode(
        conn,
        book_id,
        version,
        rows,
        opts,
        cache,
        fp_key,
        duplicate_batch_id,
        false,
    )
}

#[allow(clippy::too_many_arguments)]
fn scan_rows_with_cache_mode(
    conn: &Connection,
    book_id: i64,
    version: LedgerVersion,
    rows: &[(i64, Vec<String>)],
    opts: TabularImportOptions,
    cache: LookupCache,
    fp_key: String,
    duplicate_batch_id: i64,
    compat_mode: bool,
) -> Result<FlowScan, StorageError> {
    let format_version = match version {
        LedgerVersion::V1 => "v1",
        LedgerVersion::V2 => "v2",
    };
    let total =
        i64::try_from(rows.len()).map_err(|_| StorageError::Invalid("数据行数溢出".into()))?;
    if rows.is_empty() {
        return Ok(FlowScan {
            version,
            format_version,
            total: 0,
            rows: Vec::new(),
            raw_groups: Vec::new(),
            fp_key,
            duplicate_batch_id,
            opts,
            cache,
            date_only_rows: 0,
        });
    }

    let date_only = |cells: &[String]| -> bool {
        compat_mode
            && parse_strict_datetime_local(cell(cells, 1), opts.utc_offset_ms).is_none()
            && parse_date_only_local(cell(cells, 1), opts.utc_offset_ms).is_some()
    };

    match version {
        LedgerVersion::V1 => {
            let mut scanned = Vec::with_capacity(rows.len());
            let mut date_only_rows = 0i64;
            for (line, cells) in rows {
                let stored_cells = cells.clone();
                if date_only(cells) {
                    date_only_rows += 1;
                }
                match validate_row_collect_mode(cells, &cache, book_id, &opts, compat_mode) {
                    Ok(prepared) => scanned.push(ScannedRow {
                        line: *line,
                        cells: stored_cells,
                        q4_error: None,
                        missing_error: None,
                        blank_kinds: Vec::new(),
                        v1_prepared: Some(prepared),
                        v2_prepared: None,
                    }),
                    Err(errors) => {
                        let (q4_error, missing_error, blank_kinds) =
                            partition_row_errors_full(cells, errors);
                        scanned.push(ScannedRow {
                            line: *line,
                            cells: stored_cells,
                            q4_error,
                            missing_error,
                            blank_kinds,
                            v1_prepared: None,
                            v2_prepared: None,
                        });
                    }
                }
            }
            Ok(FlowScan {
                version,
                format_version,
                total,
                rows: scanned,
                raw_groups: Vec::new(),
                fp_key,
                duplicate_batch_id,
                opts,
                cache,
                date_only_rows,
            })
        }
        LedgerVersion::V2 => {
            let v2_scan = scan_v2_rows_mode(conn, book_id, rows, &opts, &cache, compat_mode)?;
            let mut scanned = Vec::with_capacity(v2_scan.rows.len());
            let mut date_only_rows = 0i64;
            for (idx, row) in v2_scan.rows.into_iter().enumerate() {
                let Some((line, cells)) = rows.get(idx) else {
                    return Err(StorageError::Invalid("v2 预检行号映射失败".into()));
                };
                if *line != row.line {
                    return Err(StorageError::Invalid("v2 预检行序不一致".into()));
                }
                if date_only(cells) {
                    date_only_rows += 1;
                }
                let (q4_error, missing_error, blank_kinds) =
                    partition_row_errors_full(cells, row.errors);
                let has_errors =
                    q4_error.is_some() || missing_error.is_some() || !blank_kinds.is_empty();
                scanned.push(ScannedRow {
                    line: row.line,
                    cells: cells.clone(),
                    q4_error,
                    missing_error,
                    blank_kinds,
                    v1_prepared: None,
                    v2_prepared: if has_errors { None } else { row.prepared },
                });
            }
            let raw_groups = v2_scan
                .groups
                .into_iter()
                .map(|g| RawGroup {
                    kind: g.kind,
                    lines: g.lines,
                    parent_line: g.parent_line,
                })
                .collect();
            Ok(FlowScan {
                version,
                format_version,
                total,
                rows: scanned,
                raw_groups,
                fp_key,
                duplicate_batch_id,
                opts,
                cache,
                date_only_rows,
            })
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum RowDisposition {
    Valid,
    Q4Skippable,
    MissingItemOnly,
    ForcedGroupMember,
    NeedsMapping,
    BlankField,
}

struct Analysis {
    groups: Vec<ImportRowGroup>,
    forced_group_by_row: Vec<Option<usize>>,
    dispositions: Vec<RowDisposition>,
    valid_rows: i64,
    needs_mapping_rows: i64,
    invalid_rows: i64,
    issues: Vec<RowIssue>,
    issues_truncated: bool,
}

fn build_analysis(scan: &FlowScan, policy: MissingItemPolicy) -> Analysis {
    let mut groups = Vec::with_capacity(scan.raw_groups.len());
    let mut q4_by_line: HashMap<i64, bool> = HashMap::with_capacity(scan.rows.len());
    let mut line_to_idx: HashMap<i64, usize> = HashMap::with_capacity(scan.rows.len());
    for (idx, row) in scan.rows.iter().enumerate() {
        line_to_idx.insert(row.line, idx);
        q4_by_line.insert(row.line, row.q4_error.is_some());
    }
    for raw in &scan.raw_groups {
        let has_invalid_line = raw
            .lines
            .iter()
            .any(|line| q4_by_line.get(line).copied().unwrap_or(false));
        groups.push(ImportRowGroup {
            kind: raw.kind.to_string(),
            lines: raw.lines.clone(),
            parent_line: raw.parent_line,
            has_invalid_line,
        });
    }
    groups.sort_by_key(|g| (g.lines.first().copied().unwrap_or(i64::MAX), g.kind.clone()));

    let mut forced_group_by_row = vec![None; scan.rows.len()];
    for (gi, group) in groups.iter().enumerate() {
        if !group.has_invalid_line {
            continue;
        }
        for line in &group.lines {
            if let Some(&ri) = line_to_idx.get(line) {
                forced_group_by_row[ri] = Some(gi);
            }
        }
    }

    let mut dispositions = Vec::with_capacity(scan.rows.len());
    let mut valid_rows = 0i64;
    let mut needs_mapping_rows = 0i64;
    let mut invalid_rows = 0i64;
    let mut issues: Vec<RowIssue> = Vec::new();
    for (idx, row) in scan.rows.iter().enumerate() {
        let disposition = if forced_group_by_row[idx].is_some() {
            invalid_rows += 1;
            if let Some((code, reason)) = row.q4_error {
                if issues.len() < MAX_ISSUES {
                    issues.push(RowIssue {
                        line: row.line,
                        code: code.to_string(),
                        reason: reason.to_string(),
                    });
                }
            }
            RowDisposition::ForcedGroupMember
        } else if let Some((code, reason)) = row.q4_error {
            invalid_rows += 1;
            if issues.len() < MAX_ISSUES {
                issues.push(RowIssue {
                    line: row.line,
                    code: code.to_string(),
                    reason: reason.to_string(),
                });
            }
            RowDisposition::Q4Skippable
        } else if let Some((code, reason)) = row.missing_error {
            match policy {
                MissingItemPolicy::BaselineInvalid => {
                    invalid_rows += 1;
                    if issues.len() < MAX_ISSUES {
                        issues.push(RowIssue {
                            line: row.line,
                            code: code.to_string(),
                            reason: reason.to_string(),
                        });
                    }
                    RowDisposition::MissingItemOnly
                }
                MissingItemPolicy::NeedsMapping => {
                    needs_mapping_rows += 1;
                    RowDisposition::NeedsMapping
                }
            }
        } else if !row.blank_kinds.is_empty() {
            needs_mapping_rows += 1;
            RowDisposition::BlankField
        } else {
            valid_rows += 1;
            RowDisposition::Valid
        };
        dispositions.push(disposition);
    }

    Analysis {
        groups,
        forced_group_by_row,
        dispositions,
        valid_rows,
        needs_mapping_rows,
        invalid_rows,
        issues,
        issues_truncated: invalid_rows > MAX_ISSUES as i64,
    }
}

/// 只读预检标准 CSV/XLSX 文件（由扩展名 `.xlsx` 识别 XLSX，其余按 CSV）。
///
/// 不写 DB、config、批次、明细或指纹；重复批次只填入 `duplicate_batch_id` 不拦截。
pub fn import_preflight_path(
    conn: &Connection,
    book_id: i64,
    path: &Path,
    now_ms: i64,
    utc_offset_ms: i64,
) -> Result<ImportPreflight, StorageError> {
    let container = Container::detect(path);
    let bytes = read_source_bytes(path, container)?;
    let file_name = source_file_name(path, container);
    preflight_bytes(
        conn,
        book_id,
        container,
        &file_name,
        &bytes,
        now_ms,
        utc_offset_ms,
        MissingItemPolicy::BaselineInvalid,
    )
}

fn preflight_bytes(
    conn: &Connection,
    book_id: i64,
    container: Container,
    file_name: &str,
    bytes: &[u8],
    now_ms: i64,
    utc_offset_ms: i64,
    policy: MissingItemPolicy,
) -> Result<ImportPreflight, StorageError> {
    let scan = scan_source(
        conn,
        book_id,
        container,
        file_name,
        bytes,
        now_ms,
        utc_offset_ms,
        false,
    )?;
    let analysis = build_analysis(&scan, policy);
    let name = book_name(conn, book_id)?;
    let source_sha256 = sha256_hex(bytes);
    Ok(ImportPreflight {
        book_id,
        book_name: name,
        format_version: scan.format_version.to_string(),
        source_sha256,
        total: scan.total,
        valid_rows: analysis.valid_rows,
        needs_mapping_rows: analysis.needs_mapping_rows,
        invalid_rows: analysis.invalid_rows,
        groups: analysis.groups,
        duplicate_batch_id: scan.duplicate_batch_id,
        issues: analysis.issues,
        issues_truncated: analysis.issues_truncated,
        missing_items: Vec::new(),
        missing_items_truncated: false,
    })
}

/// 缺项唯一键：实体类型 + trim 名称 + 账单类型 + 小类父组名上下文。
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
struct MissingKey {
    kind: String,
    name: String,
    detail_type: i64,
    parent_group_name: String,
}

impl MissingKey {
    fn new(kind: &str, name: &str, detail_type: i64, parent_group_name: &str) -> Self {
        Self {
            kind: kind.to_string(),
            name: name.trim().to_string(),
            detail_type,
            parent_group_name: parent_group_name.trim().to_string(),
        }
    }

    fn from_item(item: &ImportMissingItem) -> Self {
        Self::new(
            &item.kind,
            &item.name,
            item.detail_type,
            &item.parent_group_name,
        )
    }

    fn from_resolution(res: &ImportItemResolution) -> Self {
        Self::new(
            res.kind.trim(),
            res.name.trim(),
            res.detail_type,
            res.parent_group_name.trim(),
        )
    }
}

fn missing_base(
    kind: &str,
    name: &str,
    detail_type: i64,
    parent_group_name: &str,
    ambiguous: bool,
    candidates: Vec<ImportEntityOption>,
) -> ImportMissingItem {
    ImportMissingItem {
        kind: kind.to_string(),
        name: name.trim().to_string(),
        detail_type,
        parent_group_name: parent_group_name.trim().to_string(),
        ambiguous,
        candidates,
        name_conflict: false,
        conflicting_parent_groups: Vec::new(),
    }
}

fn add_missing_item(
    list: &mut Vec<ImportMissingItem>,
    index: &mut HashMap<MissingKey, usize>,
    item: ImportMissingItem,
) {
    let key = MissingKey::from_item(&item);
    if let Some(&idx) = index.get(&key) {
        let existing = &mut list[idx];
        if item.ambiguous && !existing.ambiguous {
            existing.ambiguous = true;
            existing.candidates = item.candidates;
        }
        return;
    }
    index.insert(key, list.len());
    list.push(item);
}

fn live_account_candidates(
    conn: &Connection,
    book_id: i64,
    name: &str,
) -> Result<Vec<ImportEntityOption>, StorageError> {
    let mut stmt = conn
        .prepare("SELECT id, name FROM accounts WHERE book_id = ?1 AND deleted = 0 ORDER BY id")?;
    let rows = stmt.query_map([book_id], |r| {
        Ok((r.get::<_, i64>(0)?, r.get::<_, String>(1)?))
    })?;
    let mut out = Vec::new();
    for row in rows {
        let (id, candidate_name) = row?;
        if candidate_name.trim() == name {
            out.push(ImportEntityOption {
                id,
                name: candidate_name.trim().to_string(),
                kind: "account".to_string(),
                detail_type: 0,
                parent_group_name: String::new(),
            });
        }
    }
    Ok(out)
}

fn live_group_candidates(
    conn: &Connection,
    book_id: i64,
    detail_type: i32,
    name: &str,
) -> Result<Vec<ImportEntityOption>, StorageError> {
    let mut stmt = conn.prepare(
        "SELECT id, name FROM type_groups
         WHERE book_id = ?1 AND detail_type = ?2 AND deleted = 0 ORDER BY id",
    )?;
    let rows = stmt.query_map(rusqlite::params![book_id, i64::from(detail_type)], |r| {
        Ok((r.get::<_, i64>(0)?, r.get::<_, String>(1)?))
    })?;
    let mut out = Vec::new();
    for row in rows {
        let (id, candidate_name) = row?;
        if candidate_name.trim() == name {
            out.push(ImportEntityOption {
                id,
                name: candidate_name.trim().to_string(),
                kind: "group".to_string(),
                detail_type: i64::from(detail_type),
                parent_group_name: String::new(),
            });
        }
    }
    Ok(out)
}

fn live_category_candidates(
    conn: &Connection,
    book_id: i64,
    group_id: i64,
    detail_type: i64,
    parent_group_name: &str,
    name: &str,
) -> Result<Vec<ImportEntityOption>, StorageError> {
    let mut stmt = conn.prepare(
        "SELECT id, name FROM categories
         WHERE book_id = ?1 AND group_id = ?2 AND deleted = 0 ORDER BY id",
    )?;
    let rows = stmt.query_map(rusqlite::params![book_id, group_id], |r| {
        Ok((r.get::<_, i64>(0)?, r.get::<_, String>(1)?))
    })?;
    let mut out = Vec::new();
    for row in rows {
        let (id, candidate_name) = row?;
        if candidate_name.trim() == name {
            out.push(ImportEntityOption {
                id,
                name: candidate_name.trim().to_string(),
                kind: "category".to_string(),
                detail_type,
                parent_group_name: parent_group_name.trim().to_string(),
            });
        }
    }
    Ok(out)
}

fn live_member_candidates(
    conn: &Connection,
    book_id: i64,
    name: &str,
) -> Result<Vec<ImportEntityOption>, StorageError> {
    let mut stmt = conn
        .prepare("SELECT id, name FROM members WHERE book_id = ?1 AND deleted = 0 ORDER BY id")?;
    let rows = stmt.query_map([book_id], |r| {
        Ok((r.get::<_, i64>(0)?, r.get::<_, String>(1)?))
    })?;
    let mut out = Vec::new();
    for row in rows {
        let (id, candidate_name) = row?;
        if candidate_name.trim() == name {
            out.push(ImportEntityOption {
                id,
                name: candidate_name.trim().to_string(),
                kind: "member".to_string(),
                detail_type: 0,
                parent_group_name: String::new(),
            });
        }
    }
    Ok(out)
}

fn live_currency_candidates(
    conn: &Connection,
    token: &str,
) -> Result<Vec<ImportEntityOption>, StorageError> {
    let mut stmt =
        conn.prepare("SELECT id, code, name FROM currencies WHERE deleted = 0 ORDER BY id")?;
    let rows = stmt.query_map([], |r| {
        Ok((
            r.get::<_, i64>(0)?,
            r.get::<_, String>(1)?,
            r.get::<_, String>(2)?,
        ))
    })?;
    let upper = token.trim().to_ascii_uppercase();
    let mut out = Vec::new();
    for row in rows {
        let (id, code, name) = row?;
        if code.trim().to_ascii_uppercase() == upper || name.trim() == token.trim() {
            let display = if name.trim().is_empty() {
                code.trim().to_string()
            } else {
                name.trim().to_string()
            };
            out.push(ImportEntityOption {
                id,
                name: display,
                kind: "currency".to_string(),
                detail_type: 0,
                parent_group_name: String::new(),
            });
        }
    }
    Ok(out)
}

fn extract_row_missing_items(
    conn: &Connection,
    book_id: i64,
    cells: &[String],
    cache: &LookupCache,
    list: &mut Vec<ImportMissingItem>,
    index: &mut HashMap<MissingKey, usize>,
) -> Result<(), StorageError> {
    let Some((dtype, _)) = parse_type_token(cell(cells, 0)) else {
        return Ok(());
    };
    let group_raw = cell(cells, 2).trim();
    let cat_raw = cell(cells, 3).trim();
    if dtype != detail_type::TRANSFER {
        let mut resolved_group_id: Option<i64> = None;
        if !group_raw.is_empty() {
            match cache.groups.get(&(dtype, group_raw.to_string())) {
                Some(NameLookup::Unique(id)) => resolved_group_id = Some(*id),
                Some(NameLookup::Duplicate) => {
                    let candidates = live_group_candidates(conn, book_id, dtype, group_raw)?;
                    add_missing_item(
                        list,
                        index,
                        missing_base("group", group_raw, i64::from(dtype), "", true, candidates),
                    );
                }
                None => {
                    add_missing_item(
                        list,
                        index,
                        missing_base("group", group_raw, i64::from(dtype), "", false, Vec::new()),
                    );
                }
            }
        }
        if !cat_raw.is_empty() {
            if group_raw.is_empty() {
                // 兼容模式缺大类待确认时，非空小类在选定大类前无法确定父组；
                // 以空父组列出缺项，提交时挂靠到该账单类型已确认的大类。
                add_missing_item(
                    list,
                    index,
                    missing_base("category", cat_raw, i64::from(dtype), "", false, Vec::new()),
                );
            } else if let Some(group_id) = resolved_group_id {
                match cache.categories.get(&(group_id, cat_raw.to_string())) {
                    Some(NameLookup::Unique(_)) => {}
                    Some(NameLookup::Duplicate) => {
                        let candidates = live_category_candidates(
                            conn,
                            book_id,
                            group_id,
                            i64::from(dtype),
                            group_raw,
                            cat_raw,
                        )?;
                        add_missing_item(
                            list,
                            index,
                            missing_base(
                                "category",
                                cat_raw,
                                i64::from(dtype),
                                group_raw,
                                true,
                                candidates,
                            ),
                        );
                    }
                    None => {
                        add_missing_item(
                            list,
                            index,
                            missing_base(
                                "category",
                                cat_raw,
                                i64::from(dtype),
                                group_raw,
                                false,
                                Vec::new(),
                            ),
                        );
                    }
                }
            } else {
                add_missing_item(
                    list,
                    index,
                    missing_base(
                        "category",
                        cat_raw,
                        i64::from(dtype),
                        group_raw,
                        false,
                        Vec::new(),
                    ),
                );
            }
        }
    }

    let acc_raw = cell(cells, 5).trim();
    if !acc_raw.is_empty() {
        match cache.accounts.get(acc_raw) {
            Some(NameLookup::Unique(_)) => {}
            Some(NameLookup::Duplicate) => {
                let candidates = live_account_candidates(conn, book_id, acc_raw)?;
                add_missing_item(
                    list,
                    index,
                    missing_base("account", acc_raw, 0, "", true, candidates),
                );
            }
            None => {
                add_missing_item(
                    list,
                    index,
                    missing_base("account", acc_raw, 0, "", false, Vec::new()),
                );
            }
        }
    }

    let target_raw = cell(cells, 6).trim();
    if !target_raw.is_empty() && (dtype == detail_type::TRANSFER || dtype == detail_type::BORROW) {
        match cache.accounts.get(target_raw) {
            Some(NameLookup::Unique(_)) => {}
            Some(NameLookup::Duplicate) => {
                let candidates = live_account_candidates(conn, book_id, target_raw)?;
                add_missing_item(
                    list,
                    index,
                    missing_base("account", target_raw, 0, "", true, candidates),
                );
            }
            None => {
                add_missing_item(
                    list,
                    index,
                    missing_base("account", target_raw, 0, "", false, Vec::new()),
                );
            }
        }
    }

    let member_raw = cell(cells, 11).trim();
    if dtype == detail_type::BORROW && !member_raw.is_empty() {
        match cache.members.get(member_raw) {
            Some(NameLookup::Unique(_)) => {}
            Some(NameLookup::Duplicate) => {
                let candidates = live_member_candidates(conn, book_id, member_raw)?;
                add_missing_item(
                    list,
                    index,
                    missing_base("member", member_raw, 0, "", true, candidates),
                );
            }
            None => {
                add_missing_item(
                    list,
                    index,
                    missing_base("member", member_raw, 0, "", false, Vec::new()),
                );
            }
        }
    }

    // 空/全空白币种不列入缺项：历史外币快照缺币种已在扫描阶段按 Q4 行级错误
    // `csv_currency_unknown` 归入 `invalid_rows`，只能改源文件补币种，不能靠 resolution 修。
    let cur_raw = cell(cells, 13).trim();
    if !cur_raw.is_empty() {
        if let Err((code, _)) = cache.resolve_currency(cur_raw) {
            if is_missing_item_code(code) {
                let ambiguous = code == "currency_ambiguous";
                let candidates = if ambiguous {
                    live_currency_candidates(conn, cur_raw)?
                } else {
                    Vec::new()
                };
                add_missing_item(
                    list,
                    index,
                    missing_base("currency", cur_raw, 0, "", ambiguous, candidates),
                );
            }
        }
    }
    Ok(())
}

/// 计算小类跨父组同名冲突（同文件缺项上下文 + 当前账本存活小类全局唯一域）。
fn compute_category_conflicts(
    conn: &Connection,
    book_id: i64,
    list: &mut [ImportMissingItem],
) -> Result<(), StorageError> {
    let mut missing_parents: HashMap<(i64, String), BTreeSet<String>> = HashMap::new();
    for item in list.iter().filter(|i| i.kind == "category") {
        missing_parents
            .entry((item.detail_type, item.name.clone()))
            .or_default()
            .insert(item.parent_group_name.clone());
    }
    let mut existing_parents: HashMap<(i64, String), BTreeSet<String>> = HashMap::new();
    {
        let mut stmt = conn.prepare(
            "SELECT c.name, g.detail_type, g.name
             FROM categories c JOIN type_groups g ON g.id = c.group_id
             WHERE g.book_id = ?1 AND c.deleted = 0 AND g.deleted = 0",
        )?;
        let rows = stmt.query_map([book_id], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, i32>(1)?,
                r.get::<_, String>(2)?,
            ))
        })?;
        for row in rows {
            let (cat_name, dt, group_name) = row?;
            let key = (i64::from(dt), cat_name.trim().to_string());
            existing_parents
                .entry(key)
                .or_default()
                .insert(group_name.trim().to_string());
        }
    }
    for item in list.iter_mut().filter(|i| i.kind == "category") {
        let key = (item.detail_type, item.name.clone());
        let mut conflicting: BTreeSet<String> = BTreeSet::new();
        if let Some(parents) = missing_parents.get(&key) {
            if parents.len() > 1 {
                conflicting.extend(parents.iter().cloned());
            }
        }
        if let Some(parents) = existing_parents.get(&key) {
            conflicting.extend(parents.iter().cloned());
        }
        if !conflicting.is_empty() {
            if !item.parent_group_name.is_empty() {
                conflicting.insert(item.parent_group_name.clone());
            }
            item.name_conflict = true;
            item.conflicting_parent_groups = conflicting.into_iter().collect();
        }
    }
    Ok(())
}

fn collect_missing_items(
    conn: &Connection,
    book_id: i64,
    scan: &FlowScan,
    analysis: &Analysis,
) -> Result<(Vec<ImportMissingItem>, bool), StorageError> {
    collect_missing_items_excluding(conn, book_id, scan, analysis, &HashSet::new())
}

fn collect_missing_items_excluding(
    conn: &Connection,
    book_id: i64,
    scan: &FlowScan,
    analysis: &Analysis,
    excluded_lines: &HashSet<i64>,
) -> Result<(Vec<ImportMissingItem>, bool), StorageError> {
    let mut list = Vec::new();
    let mut index = HashMap::new();
    for (idx, row) in scan.rows.iter().enumerate() {
        if !analyses_is_pending(analysis.dispositions[idx]) {
            continue;
        }
        if excluded_lines.contains(&row.line) {
            continue;
        }
        extract_row_missing_items(
            conn,
            book_id,
            &row.cells,
            &scan.cache,
            &mut list,
            &mut index,
        )?;
    }
    compute_category_conflicts(conn, book_id, &mut list)?;
    let truncated = list.len() > MAX_ISSUES;
    if truncated {
        list.truncate(MAX_ISSUES);
    }
    Ok((list, truncated))
}

fn analyses_is_pending(disposition: RowDisposition) -> bool {
    matches!(
        disposition,
        RowDisposition::NeedsMapping | RowDisposition::BlankField
    )
}

/// 汇总缺大类/缺账户待确认项：按 `(kind, detail_type)` 唯一分组。
fn collect_blank_items(scan: &FlowScan, analysis: &Analysis) -> Vec<BlankFieldItem> {
    const SAMPLE_LIMIT: usize = 20;
    let mut grouped: BTreeMap<(String, i64), (i64, Vec<i64>)> = BTreeMap::new();
    for (idx, row) in scan.rows.iter().enumerate() {
        if row.q4_error.is_some() || analysis.forced_group_by_row[idx].is_some() {
            continue;
        }
        if row.blank_kinds.is_empty() {
            continue;
        }
        let Some((dtype, _)) = parse_type_token(cell(&row.cells, 0)) else {
            continue;
        };
        for kind in &row.blank_kinds {
            let detail_type = if *kind == "group" {
                i64::from(dtype)
            } else {
                0
            };
            let entry = grouped
                .entry(((*kind).to_string(), detail_type))
                .or_insert_with(|| (0, Vec::new()));
            entry.0 += 1;
            if entry.1.len() < SAMPLE_LIMIT {
                entry.1.push(row.line);
            }
        }
    }
    grouped
        .into_iter()
        .map(
            |((kind, detail_type), (affected_rows, sample_lines))| BlankFieldItem {
                kind,
                detail_type,
                affected_rows,
                sample_lines,
            },
        )
        .collect()
}

/// 只读 Q2 预检：在 Q4 报告基础上追加缺失项/歧义候选/跨父组冲突与截断标记。
pub fn import_preflight_plan_path(
    conn: &Connection,
    book_id: i64,
    path: &Path,
    now_ms: i64,
    utc_offset_ms: i64,
) -> Result<ImportPreflightPlan, StorageError> {
    let container = Container::detect(path);
    let bytes = read_source_bytes(path, container)?;
    let file_name = source_file_name(path, container);
    preflight_plan_bytes(
        conn,
        book_id,
        container,
        &file_name,
        &bytes,
        now_ms,
        utc_offset_ms,
    )
}

#[allow(clippy::too_many_arguments)]
fn preflight_plan_bytes(
    conn: &Connection,
    book_id: i64,
    container: Container,
    file_name: &str,
    bytes: &[u8],
    now_ms: i64,
    utc_offset_ms: i64,
) -> Result<ImportPreflightPlan, StorageError> {
    let scan = scan_source(
        conn,
        book_id,
        container,
        file_name,
        bytes,
        now_ms,
        utc_offset_ms,
        false,
    )?;
    let analysis = build_analysis(&scan, MissingItemPolicy::NeedsMapping);
    let (missing_items, missing_items_truncated) =
        collect_missing_items(conn, book_id, &scan, &analysis)?;
    let name = book_name(conn, book_id)?;
    let source_sha256 = sha256_hex(bytes);
    Ok(ImportPreflightPlan {
        book_id,
        book_name: name,
        format_version: scan.format_version.to_string(),
        source_sha256,
        total: scan.total,
        valid_rows: analysis.valid_rows,
        needs_mapping_rows: analysis.needs_mapping_rows,
        invalid_rows: analysis.invalid_rows,
        groups: analysis.groups,
        duplicate_batch_id: scan.duplicate_batch_id,
        issues: analysis.issues,
        issues_truncated: analysis.issues_truncated,
        missing_items,
        missing_items_truncated,
    })
}

/// 统一包账单成员预检结果（在 Q2 计划报告上追加待确认缺字段项与仅日期计数）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct UnifiedLedgerPreflight {
    pub(crate) plan: ImportPreflightPlan,
    pub(crate) blank_field_items: Vec<BlankFieldItem>,
    pub(crate) date_only_rows: i64,
}

/// 统一包账单成员只读预检：复用 Q2 缺项/冲突/跳过口径，按需启用 `compat_mode`。
#[allow(clippy::too_many_arguments)]
pub(crate) fn unified_preflight_bytes(
    conn: &Connection,
    book_id: i64,
    container: Container,
    file_name: &str,
    bytes: &[u8],
    now_ms: i64,
    utc_offset_ms: i64,
    compat_mode: bool,
    virtual_accounts: &[String],
) -> Result<UnifiedLedgerPreflight, StorageError> {
    let scan = scan_source_mode(
        conn,
        book_id,
        container,
        file_name,
        bytes,
        now_ms,
        utc_offset_ms,
        false,
        compat_mode,
        None,
        virtual_accounts,
    )?;
    let analysis = build_analysis(&scan, MissingItemPolicy::NeedsMapping);
    let (missing_items, missing_items_truncated) =
        collect_missing_items(conn, book_id, &scan, &analysis)?;
    let blank_field_items = if compat_mode {
        collect_blank_items(&scan, &analysis)
    } else {
        Vec::new()
    };
    let name = book_name(conn, book_id)?;
    let source_sha256 = sha256_hex(bytes);
    Ok(UnifiedLedgerPreflight {
        plan: ImportPreflightPlan {
            book_id,
            book_name: name,
            format_version: scan.format_version.to_string(),
            source_sha256,
            total: scan.total,
            valid_rows: analysis.valid_rows,
            needs_mapping_rows: analysis.needs_mapping_rows,
            invalid_rows: analysis.invalid_rows,
            groups: analysis.groups,
            duplicate_batch_id: scan.duplicate_batch_id,
            issues: analysis.issues,
            issues_truncated: analysis.issues_truncated,
            missing_items,
            missing_items_truncated,
        },
        blank_field_items,
        date_only_rows: scan.date_only_rows,
    })
}

/// 确认跳过后提交：重新读取源文件、重算 SHA、完整重校验，单事务写入未跳过行。
///
/// `skipped_lines` 必须升序无重复且完整覆盖全部坏行与必跳整组；`expected_source_sha256`
/// 必须等于提交时源文件字节 SHA-256，否则 `preflight_stale` 零写入。
pub fn import_commit_skipping_path(
    conn: &Connection,
    book_id: i64,
    path: &Path,
    now_ms: i64,
    utc_offset_ms: i64,
    allow_duplicate: bool,
    expected_source_sha256: &str,
    skipped_lines: &[i64],
) -> Result<ImportReport, StorageError> {
    let container = Container::detect(path);
    let bytes = read_source_bytes(path, container)?;
    let file_name = source_file_name(path, container);
    commit_skipping_bytes(
        conn,
        book_id,
        container,
        &file_name,
        &bytes,
        now_ms,
        utc_offset_ms,
        allow_duplicate,
        expected_source_sha256,
        skipped_lines,
        MissingItemPolicy::BaselineInvalid,
    )
}

/// Q2 合并边界的跳过提交：缺项行按 `needs_mapping_rows` 计数并在跳过提交时整单拒
/// `missing_item_unresolved`（零写入、提示改用计划确认）；不改变 Q4-only 基线入口。
pub fn import_commit_skipping_q2_path(
    conn: &Connection,
    book_id: i64,
    path: &Path,
    now_ms: i64,
    utc_offset_ms: i64,
    allow_duplicate: bool,
    expected_source_sha256: &str,
    skipped_lines: &[i64],
) -> Result<ImportReport, StorageError> {
    let container = Container::detect(path);
    let bytes = read_source_bytes(path, container)?;
    let file_name = source_file_name(path, container);
    commit_skipping_bytes(
        conn,
        book_id,
        container,
        &file_name,
        &bytes,
        now_ms,
        utc_offset_ms,
        allow_duplicate,
        expected_source_sha256,
        skipped_lines,
        MissingItemPolicy::NeedsMapping,
    )
}

#[allow(clippy::too_many_arguments)]
fn commit_skipping_bytes(
    conn: &Connection,
    book_id: i64,
    container: Container,
    file_name: &str,
    bytes: &[u8],
    now_ms: i64,
    utc_offset_ms: i64,
    allow_duplicate: bool,
    expected_source_sha256: &str,
    skipped_lines: &[i64],
    policy: MissingItemPolicy,
) -> Result<ImportReport, StorageError> {
    let prefix = container.err_prefix();
    let digest = sha256_hex(bytes);
    if expected_source_sha256 != digest {
        return Err(stable_err(
            prefix,
            "preflight_stale",
            "源文件已变化，请重新预检后再提交",
        ));
    }

    let scan = scan_source(
        conn,
        book_id,
        container,
        file_name,
        bytes,
        now_ms,
        utc_offset_ms,
        !allow_duplicate,
    )?;
    let analysis = build_analysis(&scan, policy);

    let line_to_idx: HashMap<i64, usize> = scan
        .rows
        .iter()
        .enumerate()
        .map(|(idx, row)| (row.line, idx))
        .collect();
    let mut prev_line: Option<i64> = None;
    for &line in skipped_lines {
        if let Some(prev) = prev_line {
            if line <= prev {
                return Err(stable_err(
                    prefix,
                    "skip_selection_invalid",
                    "跳过行号必须升序且无重复",
                ));
            }
        }
        if !line_to_idx.contains_key(&line) {
            return Err(stable_err(
                prefix,
                "skip_selection_invalid",
                "跳过行号超出数据行范围",
            ));
        }
        prev_line = Some(line);
    }
    if scan.total == 0 {
        return Ok(ImportReport {
            total: 0,
            imported: 0,
            skipped: 0,
            batch_id: 0,
            issues: Vec::new(),
        });
    }

    if analysis.needs_mapping_rows > 0 {
        return Err(stable_err(
            prefix,
            "missing_item_unresolved",
            "存在待映射或新建的缺项行，请改用导入计划确认",
        ));
    }
    if analysis.invalid_rows > MAX_ISSUES as i64 {
        return Err(stable_err(
            prefix,
            "too_many_invalid_rows",
            "待审阅或待跳过的行数超过 200，请修正源文件或拆分后重试",
        ));
    }

    let selected: HashSet<i64> = skipped_lines.iter().copied().collect();
    for &line in skipped_lines {
        let Some(&idx) = line_to_idx.get(&line) else {
            return Err(stable_err(
                prefix,
                "skip_selection_invalid",
                "跳过行号超出数据行范围",
            ));
        };
        let forced = analysis.forced_group_by_row[idx].is_some();
        if !forced && analysis.dispositions[idx] != RowDisposition::Q4Skippable {
            return Err(stable_err(
                prefix,
                "skip_line_not_invalid",
                "所选行并非可跳过的行级错误行",
            ));
        }
    }

    for (gi, group) in analysis.groups.iter().enumerate() {
        if !group.has_invalid_line {
            continue;
        }
        let selected_count = group
            .lines
            .iter()
            .filter(|line| selected.contains(line))
            .count();
        if selected_count > 0 && selected_count != group.lines.len() {
            return Err(stable_err(
                prefix,
                "skip_group_incomplete",
                "退款组或组合组必须整组列入跳过列表",
            ));
        }
        // 通过 forced_group_by_row 引用 gi 保持组与行的对应关系明确。
        let _ = gi;
    }

    let imported_count = analysis.valid_rows;
    let skipped_count = i64::try_from(skipped_lines.len())
        .map_err(|_| StorageError::Invalid("跳过行数溢出".into()))?;
    if imported_count == 0 {
        return Err(stable_err(prefix, "no_valid_rows", "没有可写入的有效行"));
    }

    let mut has_unskipped_invalid = false;
    for (idx, row) in scan.rows.iter().enumerate() {
        let invalid = matches!(
            analysis.dispositions[idx],
            RowDisposition::Q4Skippable
                | RowDisposition::MissingItemOnly
                | RowDisposition::ForcedGroupMember
        );
        if invalid && !selected.contains(&row.line) {
            has_unskipped_invalid = true;
            break;
        }
    }
    if has_unskipped_invalid {
        return Ok(ImportReport {
            total: scan.total,
            imported: 0,
            skipped: analysis.invalid_rows,
            batch_id: 0,
            issues: analysis.issues.clone(),
        });
    }

    if imported_count + skipped_count != scan.total {
        return Err(StorageError::Invalid("导入计数内部不一致".into()));
    }

    let mut issues: Vec<RowIssue> = Vec::with_capacity(skipped_lines.len());
    for &line in skipped_lines {
        let Some(&idx) = line_to_idx.get(&line) else {
            return Err(stable_err(
                prefix,
                "skip_selection_invalid",
                "跳过行号超出数据行范围",
            ));
        };
        let row = &scan.rows[idx];
        if analysis.forced_group_by_row[idx].is_some() {
            if let Some((code, reason)) = row.q4_error {
                issues.push(RowIssue {
                    line,
                    code: code.to_string(),
                    reason: reason.to_string(),
                });
            } else {
                issues.push(RowIssue {
                    line,
                    code: "skip_group_member".to_string(),
                    reason: "随整组一并跳过".to_string(),
                });
            }
        } else if let Some((code, reason)) = row.q4_error {
            issues.push(RowIssue {
                line,
                code: code.to_string(),
                reason: reason.to_string(),
            });
        } else {
            return Err(stable_err(
                prefix,
                "skip_line_not_invalid",
                "所选行并非可跳过的行级错误行",
            ));
        }
    }

    let opts = scan.opts.clone();
    let fp_key = scan.fp_key.clone();
    match scan.format_version {
        "v1" => {
            let mut rows = Vec::new();
            for (idx, row) in scan.rows.into_iter().enumerate() {
                if analysis.dispositions[idx] == RowDisposition::Valid {
                    if let Some(prepared) = row.v1_prepared {
                        rows.push(prepared);
                    } else {
                        return Err(StorageError::Invalid("有效行缺少预校验结果".into()));
                    }
                }
            }
            apply_v1_skip_rows(
                conn,
                book_id,
                scan.total,
                rows,
                skipped_count,
                &opts,
                &fp_key,
                issues,
            )
        }
        _ => {
            let mut rows = Vec::new();
            for (idx, row) in scan.rows.into_iter().enumerate() {
                if analysis.dispositions[idx] == RowDisposition::Valid {
                    if let Some(prepared) = row.v2_prepared {
                        rows.push(prepared);
                    } else {
                        return Err(StorageError::Invalid("有效行缺少预校验结果".into()));
                    }
                }
            }
            apply_v2_skip_rows(
                conn,
                book_id,
                scan.total,
                rows,
                skipped_count,
                &opts,
                &fp_key,
                issues,
            )
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ResolutionAction {
    MapExisting,
    Create,
}

#[derive(Debug, Clone)]
struct CheckedResolution {
    key: MissingKey,
    item: ImportMissingItem,
    res: ImportItemResolution,
    action: ResolutionAction,
    create_name: String,
    icon: Option<String>,
    account_kind: i32,
}

fn book_currency_id(conn: &Connection, book_id: i64) -> Result<i64, StorageError> {
    let id: Option<i64> = conn
        .query_row(
            "SELECT currency_id FROM books WHERE id = ?1",
            [book_id],
            |r| r.get(0),
        )
        .optional()?;
    Ok(id.unwrap_or(0))
}

fn live_groups_by_name(
    conn: &Connection,
    book_id: i64,
    detail_type: i64,
    name: &str,
) -> Result<Vec<i64>, StorageError> {
    let mut stmt = conn.prepare(
        "SELECT id, name FROM type_groups
         WHERE book_id = ?1 AND detail_type = ?2 AND deleted = 0 ORDER BY id",
    )?;
    let rows = stmt.query_map(rusqlite::params![book_id, detail_type], |r| {
        Ok((r.get::<_, i64>(0)?, r.get::<_, String>(1)?))
    })?;
    let mut out = Vec::new();
    for row in rows {
        let (id, candidate_name) = row?;
        if candidate_name.trim() == name {
            out.push(id);
        }
    }
    Ok(out)
}

fn existing_unique_group_id(
    conn: &Connection,
    book_id: i64,
    detail_type: i64,
    name: &str,
) -> Result<Option<i64>, StorageError> {
    let ids = live_groups_by_name(conn, book_id, detail_type, name)?;
    Ok((ids.len() == 1).then_some(ids[0]))
}

fn live_accounts_by_name(
    conn: &Connection,
    book_id: i64,
    name: &str,
) -> Result<Vec<i64>, StorageError> {
    let mut stmt = conn
        .prepare("SELECT id, name FROM accounts WHERE book_id = ?1 AND deleted = 0 ORDER BY id")?;
    let rows = stmt.query_map([book_id], |r| {
        Ok((r.get::<_, i64>(0)?, r.get::<_, String>(1)?))
    })?;
    let mut out = Vec::new();
    for row in rows {
        let (id, candidate_name) = row?;
        if candidate_name.trim() == name {
            out.push(id);
        }
    }
    Ok(out)
}

fn live_members_by_name(
    conn: &Connection,
    book_id: i64,
    name: &str,
) -> Result<Vec<i64>, StorageError> {
    let mut stmt = conn
        .prepare("SELECT id, name FROM members WHERE book_id = ?1 AND deleted = 0 ORDER BY id")?;
    let rows = stmt.query_map([book_id], |r| {
        Ok((r.get::<_, i64>(0)?, r.get::<_, String>(1)?))
    })?;
    let mut out = Vec::new();
    for row in rows {
        let (id, candidate_name) = row?;
        if candidate_name.trim() == name {
            out.push(id);
        }
    }
    Ok(out)
}

/// 当前账本同一 `detail_type` 下跨父组的存活小类同名项（`(id, group_id)`）。
fn live_categories_by_name_global(
    conn: &Connection,
    book_id: i64,
    detail_type: i64,
    name: &str,
) -> Result<Vec<(i64, i64)>, StorageError> {
    let mut stmt = conn.prepare(
        "SELECT c.id, c.group_id, c.name
         FROM categories c JOIN type_groups g ON g.id = c.group_id
         WHERE g.book_id = ?1 AND g.detail_type = ?2
           AND c.deleted = 0 AND g.deleted = 0
         ORDER BY c.id",
    )?;
    let rows = stmt.query_map(rusqlite::params![book_id, detail_type], |r| {
        Ok((
            r.get::<_, i64>(0)?,
            r.get::<_, i64>(1)?,
            r.get::<_, String>(2)?,
        ))
    })?;
    let mut out = Vec::new();
    for row in rows {
        let (id, group_id, candidate_name) = row?;
        if candidate_name.trim() == name {
            out.push((id, group_id));
        }
    }
    Ok(out)
}

fn fetch_valid_currency(conn: &Connection, id: i64) -> Result<Option<Currency>, StorageError> {
    let row = conn
        .query_row(
            "SELECT id, code, name, symbol, decimals, decimals_unknown, rate_x1000, rate_e8,
                    rate_source, rate_date, rate_updated_ms, use, deleted
             FROM currencies WHERE id = ?1",
            [id],
            |r| {
                Ok(Currency {
                    id: r.get(0)?,
                    code: r.get(1)?,
                    name: r.get(2)?,
                    symbol: r.get(3)?,
                    decimals: r.get(4)?,
                    decimals_unknown: r.get::<_, i64>(5)? != 0,
                    rate_x1000: r.get(6)?,
                    rate_e8: r.get(7)?,
                    rate_source: r.get(8)?,
                    rate_date: r.get(9)?,
                    rate_updated_ms: r.get(10)?,
                    enabled: r.get::<_, i64>(11)? != 0,
                    deleted: r.get::<_, i64>(12)? != 0,
                    ..Default::default()
                })
            },
        )
        .optional()?;
    Ok(row.filter(|c| {
        !c.deleted && c.enabled && !c.decimals_unknown && (c.decimals == 0 || c.decimals == 2)
    }))
}

fn ensure_ambiguous_choice(
    prefix: &str,
    item: &ImportMissingItem,
    existing_id: i64,
) -> Result<(), StorageError> {
    if item.ambiguous && !item.candidates.iter().any(|c| c.id == existing_id) {
        return Err(stable_err(
            prefix,
            "missing_item_ambiguous",
            "重名缺项必须显式选择候选实体",
        ));
    }
    Ok(())
}

fn check_resolutions(
    prefix: &str,
    expected: &[ImportMissingItem],
    resolutions: &[ImportItemResolution],
) -> Result<Vec<CheckedResolution>, StorageError> {
    let expected_by_key: HashMap<MissingKey, &ImportMissingItem> = expected
        .iter()
        .map(|item| (MissingKey::from_item(item), item))
        .collect();
    let mut seen: HashSet<MissingKey> = HashSet::with_capacity(resolutions.len());
    let mut checked = Vec::with_capacity(resolutions.len());
    for res in resolutions {
        let key = MissingKey::from_resolution(res);
        if !seen.insert(key.clone()) {
            return Err(stable_err(
                prefix,
                "missing_item_unresolved",
                "同一缺项只能提交一条确认选择",
            ));
        }
        let Some(item) = expected_by_key.get(&key).copied() else {
            return Err(stable_err(
                prefix,
                "missing_item_unresolved",
                "确认选择与预检缺项清单不匹配",
            ));
        };
        let action = match res.action.trim() {
            "map_existing" => ResolutionAction::MapExisting,
            "create" => ResolutionAction::Create,
            _ => {
                return Err(stable_err(
                    prefix,
                    "missing_item_choice_invalid",
                    "缺项确认动作非法",
                ));
            }
        };
        if key.kind == "currency" && action == ResolutionAction::Create {
            return Err(stable_err(
                prefix,
                "missing_item_choice_invalid",
                "币种不能自动新建，只能映射现有币种",
            ));
        }
        let mut create_name = String::new();
        let mut icon = None;
        let mut account_kind = 0i32;
        match action {
            ResolutionAction::MapExisting => {
                if res.existing_id <= 0 {
                    return Err(stable_err(
                        prefix,
                        "missing_item_choice_invalid",
                        "映射到现有实体必须给出有效 id",
                    ));
                }
            }
            ResolutionAction::Create => {
                if res.existing_id != 0 {
                    return Err(stable_err(
                        prefix,
                        "missing_item_choice_invalid",
                        "新建缺项时 existing_id 必须为 0",
                    ));
                }
                let icon_raw = res.create_icon.trim();
                if icon_raw.chars().count() > 64 {
                    return Err(stable_err(
                        prefix,
                        "missing_item_choice_invalid",
                        "新建图标超过 64 字符",
                    ));
                }
                if !icon_raw.is_empty() {
                    icon = Some(icon_raw.to_string());
                }
                if key.kind == "account" {
                    if !(0..=7).contains(&res.create_account_type) {
                        return Err(stable_err(
                            prefix,
                            "missing_item_choice_invalid",
                            "非法账户类型",
                        ));
                    }
                    account_kind = i32::try_from(res.create_account_type).map_err(|_| {
                        stable_err(prefix, "missing_item_choice_invalid", "非法账户类型")
                    })?;
                }
                let raw_name = res.create_name.trim();
                create_name = if raw_name.is_empty() {
                    item.name.clone()
                } else {
                    raw_name.to_string()
                };
                if create_name.is_empty() {
                    return Err(stable_err(
                        prefix,
                        "missing_item_choice_invalid",
                        "新建名称不能为空",
                    ));
                }
                if item.ambiguous && create_name == item.name {
                    return Err(stable_err(
                        prefix,
                        "create_name_duplicate",
                        "重名缺项不能用原名称新建，请改用不同名称或映射候选",
                    ));
                }
            }
        }
        checked.push(CheckedResolution {
            key,
            item: item.clone(),
            res: res.clone(),
            action,
            create_name,
            icon,
            account_kind,
        });
    }
    if seen.len() != expected.len() {
        return Err(stable_err(
            prefix,
            "missing_item_unresolved",
            "存在缺项未提交确认选择",
        ));
    }

    let mut category_targets: HashSet<(i64, String)> = HashSet::new();
    let mut other_targets: HashSet<(String, i64, String)> = HashSet::new();
    for c in &checked {
        if c.action != ResolutionAction::Create {
            continue;
        }
        if c.key.kind == "category" {
            if !category_targets.insert((c.item.detail_type, c.create_name.clone())) {
                return Err(stable_err(
                    prefix,
                    "missing_item_conflict",
                    "同一账单类型下多个小类新建名称冲突",
                ));
            }
        } else {
            let dt = if c.key.kind == "group" {
                c.item.detail_type
            } else {
                0
            };
            if !other_targets.insert((c.key.kind.clone(), dt, c.create_name.clone())) {
                return Err(stable_err(
                    prefix,
                    "create_name_duplicate",
                    "多个缺项选择了相同的新建名称",
                ));
            }
        }
    }
    Ok(checked)
}

fn validate_account_existing(
    tx: &Connection,
    book_id: i64,
    prefix: &str,
    item: &ImportMissingItem,
    res: &ImportItemResolution,
) -> Result<(), StorageError> {
    let row: Option<(i64, i64)> = tx
        .query_row(
            "SELECT book_id, deleted FROM accounts WHERE id = ?1",
            [res.existing_id],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()?;
    let valid = matches!(row, Some((b, deleted)) if b == book_id && deleted == 0);
    if !valid {
        return Err(stable_err(
            prefix,
            "missing_item_choice_invalid",
            "映射目标账户不存在、已删除或不属于当前账本",
        ));
    }
    ensure_ambiguous_choice(prefix, item, res.existing_id)
}

fn validate_group_existing(
    tx: &Connection,
    book_id: i64,
    prefix: &str,
    item: &ImportMissingItem,
    res: &ImportItemResolution,
) -> Result<(), StorageError> {
    let row: Option<(i64, i64, i32)> = tx
        .query_row(
            "SELECT book_id, deleted, detail_type FROM type_groups WHERE id = ?1",
            [res.existing_id],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .optional()?;
    let valid = matches!(
        row,
        Some((b, deleted, dt)) if b == book_id && deleted == 0 && i64::from(dt) == item.detail_type
    );
    if !valid {
        return Err(stable_err(
            prefix,
            "missing_item_choice_invalid",
            "映射目标大类不存在、已删除、类型不符或不属于当前账本",
        ));
    }
    ensure_ambiguous_choice(prefix, item, res.existing_id)
}

fn validate_member_existing(
    tx: &Connection,
    book_id: i64,
    prefix: &str,
    item: &ImportMissingItem,
    res: &ImportItemResolution,
) -> Result<(), StorageError> {
    let row: Option<(i64, i64)> = tx
        .query_row(
            "SELECT book_id, deleted FROM members WHERE id = ?1",
            [res.existing_id],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()?;
    let valid = matches!(row, Some((b, deleted)) if b == book_id && deleted == 0);
    if !valid {
        return Err(stable_err(
            prefix,
            "missing_item_choice_invalid",
            "映射目标成员不存在、已删除或不属于当前账本",
        ));
    }
    ensure_ambiguous_choice(prefix, item, res.existing_id)
}

struct CategoryExistingRow {
    c_book: i64,
    c_deleted: i64,
    c_dt: i32,
    c_gid: i64,
    g_book: Option<i64>,
    g_deleted: Option<i64>,
    g_dt: Option<i32>,
}

fn validate_category_existing(
    tx: &Connection,
    book_id: i64,
    prefix: &str,
    item: &ImportMissingItem,
    res: &ImportItemResolution,
    parent_group_id: i64,
) -> Result<(), StorageError> {
    let row: Option<CategoryExistingRow> = tx
        .query_row(
            "SELECT c.book_id, c.deleted, c.detail_type, c.group_id,
                    g.book_id, g.deleted, g.detail_type
             FROM categories c LEFT JOIN type_groups g ON g.id = c.group_id
             WHERE c.id = ?1",
            [res.existing_id],
            |r| {
                Ok(CategoryExistingRow {
                    c_book: r.get(0)?,
                    c_deleted: r.get(1)?,
                    c_dt: r.get(2)?,
                    c_gid: r.get(3)?,
                    g_book: r.get(4)?,
                    g_deleted: r.get(5)?,
                    g_dt: r.get(6)?,
                })
            },
        )
        .optional()?;
    let valid = matches!(
        row,
        Some(CategoryExistingRow {
            c_book,
            c_deleted,
            c_dt,
            c_gid,
            g_book: Some(g_book),
            g_deleted: Some(g_deleted),
            g_dt: Some(g_dt),
        }) if c_book == book_id
            && c_deleted == 0
            && i64::from(c_dt) == item.detail_type
            && c_gid == parent_group_id
            && g_book == book_id
            && g_deleted == 0
            && i64::from(g_dt) == item.detail_type
    );
    if !valid {
        return Err(stable_err(
            prefix,
            "missing_item_choice_invalid",
            "映射目标小类不存在、已删除、父组或类型不符或不属于当前账本",
        ));
    }
    ensure_ambiguous_choice(prefix, item, res.existing_id)
}

fn validate_currency_existing(
    tx: &Connection,
    prefix: &str,
    item: &ImportMissingItem,
    res: &ImportItemResolution,
) -> Result<Currency, StorageError> {
    let Some(cur) = fetch_valid_currency(tx, res.existing_id)? else {
        return Err(stable_err(
            prefix,
            "missing_item_choice_invalid",
            "映射目标币种不存在、已删除、已停用或小数位不受支持",
        ));
    };
    ensure_ambiguous_choice(prefix, item, res.existing_id)?;
    Ok(cur)
}

/// 在已开启事务内应用确认选择并导入：建项/映射 + 重校验 + 明细/批次/指纹同一事务。
#[allow(clippy::too_many_arguments)]
fn commit_with_plan_in_tx(
    tx: &Connection,
    book_id: i64,
    container: Container,
    file_name: &str,
    bytes: &[u8],
    now_ms: i64,
    utc_offset_ms: i64,
    allow_duplicate: bool,
    item_resolutions: &[ImportItemResolution],
    skipped_lines: &[i64],
) -> Result<ImportPlanCommit, StorageError> {
    let prefix = container.err_prefix();
    let scan = scan_source(
        tx,
        book_id,
        container,
        file_name,
        bytes,
        now_ms,
        utc_offset_ms,
        !allow_duplicate,
    )?;
    let analysis = build_analysis(&scan, MissingItemPolicy::NeedsMapping);

    let line_to_idx: HashMap<i64, usize> = scan
        .rows
        .iter()
        .enumerate()
        .map(|(idx, row)| (row.line, idx))
        .collect();
    let mut prev_line: Option<i64> = None;
    for &line in skipped_lines {
        if let Some(prev) = prev_line {
            if line <= prev {
                return Err(stable_err(
                    prefix,
                    "skip_selection_invalid",
                    "跳过行号必须升序且无重复",
                ));
            }
        }
        if !line_to_idx.contains_key(&line) {
            return Err(stable_err(
                prefix,
                "skip_selection_invalid",
                "跳过行号超出数据行范围",
            ));
        }
        prev_line = Some(line);
    }

    let (missing_items, missing_items_truncated) =
        collect_missing_items(tx, book_id, &scan, &analysis)?;
    if missing_items_truncated {
        return Err(stable_err(
            prefix,
            "too_many_missing_items",
            "待确认缺项超过 200 个，请先补充或拆分文件后重试",
        ));
    }
    if analysis.invalid_rows > MAX_ISSUES as i64 {
        return Err(stable_err(
            prefix,
            "too_many_invalid_rows",
            "待审阅或待跳过的行数超过 200，请修正源文件或拆分后重试",
        ));
    }
    let checked = check_resolutions(prefix, &missing_items, item_resolutions)?;
    if scan.total == 0 {
        return Ok(ImportPlanCommit {
            report: ImportReport {
                total: 0,
                imported: 0,
                skipped: 0,
                batch_id: 0,
                issues: Vec::new(),
            },
            created_accounts: 0,
            created_groups: 0,
            created_categories: 0,
            created_members: 0,
        });
    }

    let selected: HashSet<i64> = skipped_lines.iter().copied().collect();
    for &line in skipped_lines {
        let Some(&idx) = line_to_idx.get(&line) else {
            return Err(stable_err(
                prefix,
                "skip_selection_invalid",
                "跳过行号超出数据行范围",
            ));
        };
        let forced = analysis.forced_group_by_row[idx].is_some();
        if !forced && analysis.dispositions[idx] != RowDisposition::Q4Skippable {
            return Err(stable_err(
                prefix,
                "skip_line_not_invalid",
                "所选行并非可跳过的行级错误行",
            ));
        }
    }
    for group in analysis.groups.iter().filter(|g| g.has_invalid_line) {
        let selected_count = group
            .lines
            .iter()
            .filter(|line| selected.contains(line))
            .count();
        if selected_count > 0 && selected_count != group.lines.len() {
            return Err(stable_err(
                prefix,
                "skip_group_incomplete",
                "退款组或组合组必须整组列入跳过列表",
            ));
        }
    }

    let importable_before = analysis.valid_rows + analysis.needs_mapping_rows;
    if importable_before == 0 {
        return Err(stable_err(prefix, "no_valid_rows", "没有可写入的有效行"));
    }
    let has_unskipped_invalid = scan.rows.iter().enumerate().any(|(idx, row)| {
        matches!(
            analysis.dispositions[idx],
            RowDisposition::Q4Skippable
                | RowDisposition::MissingItemOnly
                | RowDisposition::ForcedGroupMember
        ) && !selected.contains(&row.line)
    });
    if has_unskipped_invalid {
        return Ok(ImportPlanCommit {
            report: ImportReport {
                total: scan.total,
                imported: 0,
                skipped: analysis.invalid_rows,
                batch_id: 0,
                issues: analysis.issues.clone(),
            },
            created_accounts: 0,
            created_groups: 0,
            created_categories: 0,
            created_members: 0,
        });
    }
    let skipped_count = i64::try_from(skipped_lines.len())
        .map_err(|_| StorageError::Invalid("跳过行数溢出".into()))?;
    if skipped_count != analysis.invalid_rows {
        return Err(StorageError::Invalid("导入计数内部不一致".into()));
    }

    let mut augmented_cache = scan.cache.clone();
    let mut created_accounts = 0i64;
    let mut created_groups = 0i64;
    let mut created_categories = 0i64;
    let mut created_members = 0i64;

    // 先解析/新建大类，记录缺项键对应 id 供小类挂靠与缓存注入。
    let mut group_ids: HashMap<MissingKey, i64> = HashMap::new();
    for c in checked.iter().filter(|c| c.key.kind == "group") {
        let dt = i32::try_from(c.item.detail_type)
            .map_err(|_| stable_err(prefix, "missing_item_choice_invalid", "非法账单类型"))?;
        let id = match c.action {
            ResolutionAction::MapExisting => {
                validate_group_existing(tx, book_id, prefix, &c.item, &c.res)?;
                c.res.existing_id
            }
            ResolutionAction::Create => {
                let existing =
                    live_groups_by_name(tx, book_id, c.item.detail_type, &c.create_name)?;
                match existing.as_slice() {
                    [] => {
                        let repo = CategoryRepo::new(tx);
                        let sort = repo.next_group_sort(book_id, dt)?;
                        let id = repo.insert_group(&CategoryGroup {
                            id: 0,
                            book_id,
                            detail_type: dt,
                            icon: c.icon.clone(),
                            name: c.create_name.clone(),
                            color: None,
                            sort,
                            deleted: false,
                        })?;
                        created_groups += 1;
                        id
                    }
                    [id] => *id,
                    _ => {
                        return Err(stable_err(
                            prefix,
                            "missing_item_ambiguous",
                            "新建大类名称在当前账本存在多个同名存活项",
                        ));
                    }
                }
            }
        };
        group_ids.insert(c.key.clone(), id);
        augmented_cache
            .groups
            .insert((dt, c.item.name.clone()), NameLookup::Unique(id));
    }

    // 再解析/新建小类：父组须来自本次大类解析或当前账本唯一存活组。
    for c in checked.iter().filter(|c| c.key.kind == "category") {
        let parent_group_name = c.item.parent_group_name.as_str();
        let group_key = MissingKey::new("group", parent_group_name, c.item.detail_type, "");
        let parent_id = if let Some(&id) = group_ids.get(&group_key) {
            id
        } else {
            let Some(id) =
                existing_unique_group_id(tx, book_id, c.item.detail_type, parent_group_name)?
            else {
                return Err(stable_err(
                    prefix,
                    "category_parent_unresolved",
                    "小类所属大类未解析或账单类型不符",
                ));
            };
            id
        };
        let dt = i32::try_from(c.item.detail_type)
            .map_err(|_| stable_err(prefix, "category_parent_unresolved", "小类账单类型非法"))?;
        let id = match c.action {
            ResolutionAction::MapExisting => {
                validate_category_existing(tx, book_id, prefix, &c.item, &c.res, parent_id)?;
                c.res.existing_id
            }
            ResolutionAction::Create => {
                let existing = live_categories_by_name_global(
                    tx,
                    book_id,
                    c.item.detail_type,
                    &c.create_name,
                )?;
                match existing.as_slice() {
                    [] => {
                        let repo = CategoryRepo::new(tx);
                        let sort = repo.next_category_sort(parent_id)?;
                        let id = repo.insert_category(&Category {
                            id: 0,
                            book_id,
                            detail_type: dt,
                            group_id: parent_id,
                            icon: c.icon.clone(),
                            name: c.create_name.clone(),
                            color: None,
                            sort,
                            common_sort: sort,
                            use_count: 0,
                            deleted: false,
                        })?;
                        created_categories += 1;
                        id
                    }
                    [(existing_id, existing_group_id)] => {
                        if *existing_group_id == parent_id {
                            *existing_id
                        } else {
                            return Err(stable_err(
                                prefix,
                                "create_name_duplicate",
                                "新建小类名称与当前账本存活项重名或挂靠父组不一致",
                            ));
                        }
                    }
                    _ => {
                        return Err(stable_err(
                            prefix,
                            "missing_item_ambiguous",
                            "新建小类名称在当前账本存在多个同名存活项",
                        ));
                    }
                }
            }
        };
        augmented_cache
            .categories
            .insert((parent_id, c.item.name.clone()), NameLookup::Unique(id));
    }

    for c in checked.iter().filter(|c| c.key.kind == "account") {
        let id = match c.action {
            ResolutionAction::MapExisting => {
                validate_account_existing(tx, book_id, prefix, &c.item, &c.res)?;
                c.res.existing_id
            }
            ResolutionAction::Create => {
                let existing = live_accounts_by_name(tx, book_id, &c.create_name)?;
                match existing.as_slice() {
                    [] => {
                        let repo = AccountRepo::new(tx);
                        let sort = repo
                            .list_by_book(book_id)?
                            .iter()
                            .map(|a| a.sort)
                            .max()
                            .unwrap_or(0)
                            .saturating_add(1);
                        let id = repo.insert(&Account {
                            book_id,
                            kind: c.account_kind,
                            name: c.create_name.clone(),
                            icon: c.icon.clone(),
                            currency_id: book_currency_id(tx, book_id)?,
                            balance_cents: 0,
                            opening_balance_cents: 0,
                            include_in_net: true,
                            hide_type: 0,
                            billing_day_mode: 0,
                            repay_day_type: Some(0),
                            sort,
                            ..Default::default()
                        })?;
                        created_accounts += 1;
                        id
                    }
                    [id] => *id,
                    _ => {
                        return Err(stable_err(
                            prefix,
                            "missing_item_ambiguous",
                            "新建账户名称在当前账本存在多个同名存活项",
                        ));
                    }
                }
            }
        };
        augmented_cache
            .accounts
            .insert(c.item.name.clone(), NameLookup::Unique(id));
    }

    for c in checked.iter().filter(|c| c.key.kind == "member") {
        let id = match c.action {
            ResolutionAction::MapExisting => {
                validate_member_existing(tx, book_id, prefix, &c.item, &c.res)?;
                c.res.existing_id
            }
            ResolutionAction::Create => {
                let existing = live_members_by_name(tx, book_id, &c.create_name)?;
                match existing.as_slice() {
                    [] => {
                        let id = MemberRepo::new(tx).insert(&Member {
                            id: 0,
                            book_id,
                            name: c.create_name.clone(),
                            is_default: false,
                            avatar_path: None,
                            deleted: false,
                        })?;
                        created_members += 1;
                        id
                    }
                    [id] => *id,
                    _ => {
                        return Err(stable_err(
                            prefix,
                            "missing_item_ambiguous",
                            "新建成员名称在当前账本存在多个同名存活项",
                        ));
                    }
                }
            }
        };
        augmented_cache
            .members
            .insert(c.item.name.clone(), NameLookup::Unique(id));
    }

    for c in checked.iter().filter(|c| c.key.kind == "currency") {
        let cur = validate_currency_existing(tx, prefix, &c.item, &c.res)?;
        let token = c.item.name.clone();
        augmented_cache
            .currencies_by_code
            .insert(token.to_ascii_uppercase(), NameLookup::Unique(cur.clone()));
        augmented_cache
            .currencies_by_name
            .insert(token, NameLookup::Unique(cur));
    }

    let raw_rows: Vec<(i64, Vec<String>)> = scan
        .rows
        .iter()
        .map(|row| (row.line, row.cells.clone()))
        .collect();
    let fresh = scan_rows_with_cache(
        tx,
        book_id,
        scan.version,
        &raw_rows,
        scan.opts.clone(),
        augmented_cache,
        scan.fp_key.clone(),
        scan.duplicate_batch_id,
    )?;
    let fresh_analysis = build_analysis(&fresh, MissingItemPolicy::NeedsMapping);
    let mut prepared_v1: Vec<PreparedRow> = Vec::new();
    let mut prepared_v2: Vec<PreparedV2Row> = Vec::new();
    for idx in 0..fresh.rows.len() {
        if analysis.dispositions[idx] == RowDisposition::NeedsMapping {
            match fresh_analysis.dispositions[idx] {
                RowDisposition::Valid => {}
                RowDisposition::NeedsMapping => {
                    return Err(stable_err(
                        prefix,
                        "missing_item_unresolved",
                        "存在未解析缺项",
                    ));
                }
                _ => {
                    return Err(stable_err(
                        prefix,
                        "missing_item_choice_invalid",
                        "缺项映射导致行引用非法",
                    ));
                }
            }
        }
    }
    if fresh_analysis.needs_mapping_rows != 0 {
        return Err(stable_err(
            prefix,
            "missing_item_unresolved",
            "存在未解析缺项",
        ));
    }
    let expected_imported = analysis.valid_rows + analysis.needs_mapping_rows;
    if fresh_analysis.valid_rows != expected_imported {
        return Err(stable_err(
            prefix,
            "missing_item_choice_invalid",
            "确认选择应用后有效行数不一致",
        ));
    }

    let mut issues: Vec<RowIssue> = Vec::with_capacity(skipped_lines.len());
    for &line in skipped_lines {
        let Some(&idx) = line_to_idx.get(&line) else {
            return Err(stable_err(
                prefix,
                "skip_selection_invalid",
                "跳过行号超出数据行范围",
            ));
        };
        let row = &scan.rows[idx];
        if analysis.forced_group_by_row[idx].is_some() {
            if let Some((code, reason)) = row.q4_error {
                issues.push(RowIssue {
                    line,
                    code: code.to_string(),
                    reason: reason.to_string(),
                });
            } else {
                issues.push(RowIssue {
                    line,
                    code: "skip_group_member".to_string(),
                    reason: "随整组一并跳过".to_string(),
                });
            }
        } else if let Some((code, reason)) = row.q4_error {
            issues.push(RowIssue {
                line,
                code: code.to_string(),
                reason: reason.to_string(),
            });
        } else {
            return Err(stable_err(
                prefix,
                "skip_line_not_invalid",
                "所选行并非可跳过的行级错误行",
            ));
        }
    }

    let mut fresh_rows = fresh.rows;
    let report = match scan.version {
        LedgerVersion::V1 => {
            for (idx, row) in fresh_rows.drain(..).enumerate() {
                if fresh_analysis.dispositions[idx] == RowDisposition::Valid {
                    if let Some(prepared) = row.v1_prepared {
                        prepared_v1.push(prepared);
                    } else {
                        return Err(StorageError::Invalid("有效行缺少预校验结果".into()));
                    }
                }
            }
            write_v1_rows_in_tx(
                tx,
                book_id,
                scan.total,
                prepared_v1,
                skipped_count,
                &scan.opts,
                &scan.fp_key,
                issues,
                None,
            )?
        }
        LedgerVersion::V2 => {
            for (idx, row) in fresh_rows.drain(..).enumerate() {
                if fresh_analysis.dispositions[idx] == RowDisposition::Valid {
                    if let Some(prepared) = row.v2_prepared {
                        prepared_v2.push(prepared);
                    } else {
                        return Err(StorageError::Invalid("有效行缺少预校验结果".into()));
                    }
                }
            }
            write_v2_rows_in_tx(
                tx,
                book_id,
                scan.total,
                prepared_v2,
                skipped_count,
                &scan.opts,
                &scan.fp_key,
                issues,
                None,
            )?
        }
    };
    if report.total != report.imported + report.skipped {
        return Err(StorageError::Invalid("导入计数内部不一致".into()));
    }
    Ok(ImportPlanCommit {
        report,
        created_accounts,
        created_groups,
        created_categories,
        created_members,
    })
}

#[allow(clippy::too_many_arguments)]
fn commit_with_plan_bytes(
    conn: &Connection,
    book_id: i64,
    container: Container,
    file_name: &str,
    bytes: &[u8],
    now_ms: i64,
    utc_offset_ms: i64,
    allow_duplicate: bool,
    expected_source_sha256: &str,
    item_resolutions: &[ImportItemResolution],
    skipped_lines: &[i64],
) -> Result<ImportPlanCommit, StorageError> {
    let prefix = container.err_prefix();
    let digest = sha256_hex(bytes);
    if expected_source_sha256 != digest {
        return Err(stable_err(
            prefix,
            "preflight_stale",
            "源文件已变化，请重新预检后再提交",
        ));
    }
    let tx = conn.unchecked_transaction()?;
    match commit_with_plan_in_tx(
        &tx,
        book_id,
        container,
        file_name,
        bytes,
        now_ms,
        utc_offset_ms,
        allow_duplicate,
        item_resolutions,
        skipped_lines,
    ) {
        Ok(commit) => {
            tx.commit()?;
            Ok(commit)
        }
        Err(err) => Err(err),
    }
}

/// 同一事务内先建项/映射再导入（Q2 确认计划）；任何失败整单回滚零残留。
#[allow(clippy::too_many_arguments)]
pub fn import_commit_with_plan_path(
    conn: &Connection,
    book_id: i64,
    path: &Path,
    now_ms: i64,
    utc_offset_ms: i64,
    allow_duplicate: bool,
    expected_source_sha256: &str,
    item_resolutions: &[ImportItemResolution],
    skipped_lines: &[i64],
) -> Result<ImportPlanCommit, StorageError> {
    let container = Container::detect(path);
    let bytes = read_source_bytes(path, container)?;
    let file_name = source_file_name(path, container);
    commit_with_plan_bytes(
        conn,
        book_id,
        container,
        &file_name,
        &bytes,
        now_ms,
        utc_offset_ms,
        allow_duplicate,
        expected_source_sha256,
        item_resolutions,
        skipped_lines,
    )
}

#[allow(clippy::too_many_arguments)]
fn apply_v1_skip_rows(
    conn: &Connection,
    book_id: i64,
    total: i64,
    rows: Vec<PreparedRow>,
    skipped: i64,
    opts: &TabularImportOptions,
    fp_key: &str,
    issues: Vec<RowIssue>,
) -> Result<ImportReport, StorageError> {
    let tx = conn.unchecked_transaction()?;
    let report = write_v1_rows_in_tx(
        &tx, book_id, total, rows, skipped, opts, fp_key, issues, None,
    )?;
    tx.commit()?;
    Ok(report)
}

#[allow(clippy::too_many_arguments)]
fn write_v1_rows_in_tx(
    tx: &Connection,
    book_id: i64,
    total: i64,
    rows: Vec<PreparedRow>,
    skipped: i64,
    opts: &TabularImportOptions,
    fp_key: &str,
    issues: Vec<RowIssue>,
    img_jsons: Option<&[Option<String>]>,
) -> Result<ImportReport, StorageError> {
    let imported =
        i64::try_from(rows.len()).map_err(|_| StorageError::Invalid("导入行数溢出".into()))?;
    tx.execute(
        "INSERT INTO import_batches(book_id, source, file_name, created_ms, total, imported, skipped, status, deleted)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, 1, 0)",
        rusqlite::params![
            book_id,
            opts.source,
            opts.file_name,
            opts.now_ms,
            total,
            imported,
            skipped
        ],
    )?;
    let batch_id = tx.last_insert_rowid();
    let d_repo = DetailRepo::new(tx);
    let m_repo = MemberRepo::new(tx);
    let mut affected_accounts = BTreeSet::new();
    for (row_index, mut item) in rows.into_iter().enumerate() {
        item.detail.import_batch_id = Some(batch_id);
        if let Some(Some(json)) = img_jsons.and_then(|all| all.get(row_index)) {
            item.detail.img_json = Some(json.clone());
        }
        if let Some(a) = item.detail.account_id {
            affected_accounts.insert(a);
        }
        if let Some(t) = item.detail.target_account_id {
            affected_accounts.insert(t);
        }
        let id = d_repo.insert(&item.detail)?;
        d_repo.set_currency_snapshot(
            id,
            item.currency_rate_e8,
            "",
            item.currency_rate_source,
            item.currency_rate_est,
        )?;
        if let Some(mid) = item.counterparty_member_id {
            m_repo.set_detail_counterparty(id, Some(mid))?;
        }
    }
    let a_repo = AccountRepo::new(tx);
    for acc_id in affected_accounts {
        a_repo.recalc_balance(acc_id)?;
    }
    ConfigRepo::new(tx).set(fp_key, &batch_id.to_string())?;
    Ok(ImportReport {
        total,
        imported,
        skipped,
        batch_id,
        issues,
    })
}

#[allow(clippy::too_many_arguments)]
fn apply_v2_skip_rows(
    conn: &Connection,
    book_id: i64,
    total: i64,
    rows: Vec<PreparedV2Row>,
    skipped: i64,
    opts: &TabularImportOptions,
    fp_key: &str,
    issues: Vec<RowIssue>,
) -> Result<ImportReport, StorageError> {
    let tx = conn.unchecked_transaction()?;
    let report = write_v2_rows_in_tx(
        &tx, book_id, total, rows, skipped, opts, fp_key, issues, None,
    )?;
    tx.commit()?;
    Ok(report)
}

#[allow(clippy::too_many_arguments)]
fn write_v2_rows_in_tx(
    tx: &Connection,
    book_id: i64,
    total: i64,
    rows: Vec<PreparedV2Row>,
    skipped: i64,
    opts: &TabularImportOptions,
    fp_key: &str,
    issues: Vec<RowIssue>,
    img_jsons: Option<&[Option<String>]>,
) -> Result<ImportReport, StorageError> {
    let imported =
        i64::try_from(rows.len()).map_err(|_| StorageError::Invalid("导入行数溢出".into()))?;
    tx.execute(
        "INSERT INTO import_batches(book_id, source, file_name, created_ms, total, imported, skipped, status, deleted)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, 1, 0)",
        rusqlite::params![
            book_id,
            opts.source,
            opts.file_name,
            opts.now_ms,
            total,
            imported,
            skipped
        ],
    )?;
    let batch_id = tx.last_insert_rowid();
    let d_repo = DetailRepo::new(tx);
    let m_repo = MemberRepo::new(tx);
    let mut affected_accounts: BTreeSet<i64> = BTreeSet::new();
    let (ordinary, refunds): (Vec<_>, Vec<_>) = rows
        .into_iter()
        .partition(|row| row.role == V2Role::Ordinary);
    let mut key_to_new_id: HashMap<String, i64> = HashMap::new();
    let mut combo_anchors: HashMap<String, i64> = HashMap::new();
    for (ordinary_index, mut row) in ordinary.into_iter().enumerate() {
        row.detail.import_batch_id = Some(batch_id);
        if let Some(Some(json)) = img_jsons.and_then(|all| all.get(ordinary_index)) {
            row.detail.img_json = Some(json.clone());
        }
        if let Some(a) = row.detail.account_id {
            affected_accounts.insert(a);
        }
        if let Some(t) = row.detail.target_account_id {
            affected_accounts.insert(t);
        }
        let combo_key = row.combo_key.clone();
        if let Some(key) = combo_key.as_deref() {
            if let Some(&anchor) = combo_anchors.get(key) {
                row.detail.combo_group_id = Some(anchor);
            }
        }
        let id = d_repo.insert(&row.detail)?;
        if let Some(key) = combo_key {
            if let std::collections::hash_map::Entry::Vacant(entry) = combo_anchors.entry(key) {
                tx.execute("UPDATE details SET combo_group_id = ?1 WHERE id = ?1", [id])?;
                entry.insert(id);
            }
        }
        d_repo.set_currency_snapshot(
            id,
            row.currency_rate_e8,
            "",
            row.currency_rate_source,
            row.currency_rate_est,
        )?;
        if let Some(mid) = row.counterparty_member_id {
            m_repo.set_detail_counterparty(id, Some(mid))?;
        }
        key_to_new_id.insert(row.row_key, id);
    }
    let mut child_abs_by_parent: HashMap<String, i64> = HashMap::new();
    let mut refund_parent_keys: BTreeSet<String> = BTreeSet::new();
    for mut row in refunds {
        let Some(parent_key) = row.parent_key.clone() else {
            return Err(StorageError::Invalid("退款行缺少父行键".into()));
        };
        let Some(&parent_id) = key_to_new_id.get(&parent_key) else {
            return Err(StorageError::Invalid("退款行父单未写入".into()));
        };
        refund_parent_keys.insert(parent_key.clone());
        row.detail.import_batch_id = Some(batch_id);
        row.detail.refund_parent_id = Some(parent_id);
        if let Some(a) = row.detail.account_id {
            affected_accounts.insert(a);
        }
        let id = d_repo.insert(&row.detail)?;
        d_repo.set_currency_snapshot(
            id,
            row.currency_rate_e8,
            "",
            row.currency_rate_source,
            row.currency_rate_est,
        )?;
        if row.role == V2Role::RefundChild {
            let abs = row.detail.amount_cents.unsigned_abs();
            let abs =
                i64::try_from(abs).map_err(|_| StorageError::Invalid("退款金额溢出".into()))?;
            let entry = child_abs_by_parent.entry(parent_key).or_insert(0);
            *entry = entry.saturating_add(abs);
        }
    }
    for parent_key in refund_parent_keys {
        let Some(&parent_id) = key_to_new_id.get(&parent_key) else {
            continue;
        };
        let total_refund = child_abs_by_parent.get(&parent_key).copied().unwrap_or(0);
        tx.execute(
            "UPDATE details SET refund_amount_cents = ?1 WHERE id = ?2",
            rusqlite::params![total_refund, parent_id],
        )?;
    }
    let a_repo = AccountRepo::new(tx);
    for acc_id in affected_accounts {
        a_repo.recalc_balance(acc_id)?;
    }
    ConfigRepo::new(tx).set(fp_key, &batch_id.to_string())?;
    Ok(ImportReport {
        total,
        imported,
        skipped,
        batch_id,
        issues,
    })
}

// ---------------------------------------------------------------------------
// 统一包（ledger-package-v1）账单成员统一提交
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum BlankAction {
    MapExisting,
    Create,
    Skip,
}

#[derive(Debug, Clone)]
struct CheckedBlankResolution {
    item: BlankFieldItem,
    action: BlankAction,
    existing_id: i64,
    create_name: String,
    icon: Option<String>,
    account_kind: i32,
}

fn check_blank_resolutions(
    prefix: &str,
    expected: &[BlankFieldItem],
    resolutions: &[BlankFieldResolution],
) -> Result<Vec<CheckedBlankResolution>, StorageError> {
    let key_of_item = |item: &BlankFieldItem| (item.kind.trim().to_string(), item.detail_type);
    let key_of_res = |res: &BlankFieldResolution| (res.kind.trim().to_string(), res.detail_type);
    let expected_map: HashMap<(String, i64), &BlankFieldItem> = expected
        .iter()
        .map(|item| (key_of_item(item), item))
        .collect();
    let mut by_key: HashMap<(String, i64), &BlankFieldResolution> = HashMap::new();
    for res in resolutions {
        let key = key_of_res(res);
        if !expected_map.contains_key(&key) || by_key.insert(key, res).is_some() {
            return Err(stable_err(
                prefix,
                "blank_field_unresolved",
                "缺字段确认与预检待确认项不匹配或重复",
            ));
        }
    }
    let mut checked = Vec::with_capacity(expected.len());
    for item in expected {
        let key = key_of_item(item);
        let Some(res) = by_key.get(&key).copied() else {
            return Err(stable_err(
                prefix,
                "blank_field_unresolved",
                "存在缺字段项未提交确认选择",
            ));
        };
        let action = match res.action.trim() {
            "map_existing" => BlankAction::MapExisting,
            "create" => BlankAction::Create,
            "skip" => BlankAction::Skip,
            _ => {
                return Err(stable_err(
                    prefix,
                    "missing_item_choice_invalid",
                    "缺字段确认动作非法",
                ));
            }
        };
        let mut create_name = String::new();
        let mut icon = None;
        let mut account_kind = 0i32;
        match action {
            BlankAction::MapExisting => {
                if res.existing_id <= 0 {
                    return Err(stable_err(
                        prefix,
                        "missing_item_choice_invalid",
                        "映射到现有实体必须给出有效 id",
                    ));
                }
            }
            BlankAction::Create => {
                if res.existing_id != 0 {
                    return Err(stable_err(
                        prefix,
                        "missing_item_choice_invalid",
                        "新建缺字段时 existing_id 必须为 0",
                    ));
                }
                let icon_raw = res.create_icon.trim();
                if icon_raw.chars().count() > 64 {
                    return Err(stable_err(
                        prefix,
                        "missing_item_choice_invalid",
                        "新建图标超过 64 字符",
                    ));
                }
                if !icon_raw.is_empty() {
                    icon = Some(icon_raw.to_string());
                }
                create_name = res.create_name.trim().to_string();
                if create_name.is_empty() {
                    return Err(stable_err(
                        prefix,
                        "missing_item_choice_invalid",
                        "新建名称不能为空",
                    ));
                }
                if item.kind == "account" {
                    if !(0..=7).contains(&res.create_account_type) {
                        return Err(stable_err(
                            prefix,
                            "missing_item_choice_invalid",
                            "非法账户类型",
                        ));
                    }
                    account_kind = i32::try_from(res.create_account_type).map_err(|_| {
                        stable_err(prefix, "missing_item_choice_invalid", "非法账户类型")
                    })?;
                }
            }
            BlankAction::Skip => {}
        }
        checked.push(CheckedBlankResolution {
            item: item.clone(),
            action,
            existing_id: res.existing_id,
            create_name,
            icon,
            account_kind,
        });
    }
    let mut targets: HashSet<(String, i64, String)> = HashSet::new();
    for cb in &checked {
        if cb.action != BlankAction::Create {
            continue;
        }
        let key = (
            cb.item.kind.clone(),
            if cb.item.kind == "group" {
                cb.item.detail_type
            } else {
                0
            },
            cb.create_name.clone(),
        );
        if !targets.insert(key) {
            return Err(stable_err(
                prefix,
                "create_name_duplicate",
                "多个缺字段项选择了相同的新建名称",
            ));
        }
    }
    Ok(checked)
}

fn validate_blank_group_existing(
    tx: &Connection,
    book_id: i64,
    prefix: &str,
    detail_type: i64,
    existing_id: i64,
) -> Result<i64, StorageError> {
    let row: Option<(i64, i64, i32)> = tx
        .query_row(
            "SELECT book_id, deleted, detail_type FROM type_groups WHERE id = ?1",
            [existing_id],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .optional()?;
    let valid = matches!(
        row,
        Some((b, deleted, dt)) if b == book_id && deleted == 0 && i64::from(dt) == detail_type
    );
    if !valid {
        return Err(stable_err(
            prefix,
            "missing_item_choice_invalid",
            "映射目标大类不存在、已删除、类型不符或不属于当前账本",
        ));
    }
    Ok(existing_id)
}

fn validate_blank_account_existing(
    tx: &Connection,
    book_id: i64,
    prefix: &str,
    existing_id: i64,
) -> Result<i64, StorageError> {
    let row: Option<(i64, i64)> = tx
        .query_row(
            "SELECT book_id, deleted FROM accounts WHERE id = ?1",
            [existing_id],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()?;
    let valid = matches!(row, Some((b, deleted)) if b == book_id && deleted == 0);
    if !valid {
        return Err(stable_err(
            prefix,
            "missing_item_choice_invalid",
            "映射目标账户不存在、已删除或不属于当前账本",
        ));
    }
    Ok(existing_id)
}

struct UnifiedApplyCounts {
    created_accounts: i64,
    created_groups: i64,
    created_categories: i64,
    created_members: i64,
}

#[allow(clippy::too_many_arguments)]
fn apply_unified_resolutions(
    tx: &Connection,
    book_id: i64,
    prefix: &str,
    scan: &FlowScan,
    checked: &[CheckedResolution],
    checked_blanks: &[CheckedBlankResolution],
) -> Result<(LookupCache, UnifiedApplyCounts), StorageError> {
    let mut augmented_cache = scan.cache.clone();
    let mut created_accounts = 0i64;
    let mut created_groups = 0i64;
    let mut created_categories = 0i64;
    let mut created_members = 0i64;

    let mut group_ids: HashMap<MissingKey, i64> = HashMap::new();
    for c in checked.iter().filter(|c| c.key.kind == "group") {
        let dt = i32::try_from(c.item.detail_type)
            .map_err(|_| stable_err(prefix, "missing_item_choice_invalid", "非法账单类型"))?;
        let id = match c.action {
            ResolutionAction::MapExisting => {
                validate_group_existing(tx, book_id, prefix, &c.item, &c.res)?;
                c.res.existing_id
            }
            ResolutionAction::Create => {
                let existing =
                    live_groups_by_name(tx, book_id, c.item.detail_type, &c.create_name)?;
                match existing.as_slice() {
                    [] => {
                        let repo = CategoryRepo::new(tx);
                        let sort = repo.next_group_sort(book_id, dt)?;
                        let id = repo.insert_group(&CategoryGroup {
                            id: 0,
                            book_id,
                            detail_type: dt,
                            icon: c.icon.clone(),
                            name: c.create_name.clone(),
                            color: None,
                            sort,
                            deleted: false,
                        })?;
                        created_groups += 1;
                        id
                    }
                    [id] => *id,
                    _ => {
                        return Err(stable_err(
                            prefix,
                            "missing_item_ambiguous",
                            "新建大类名称在当前账本存在多个同名存活项",
                        ));
                    }
                }
            }
        };
        group_ids.insert(c.key.clone(), id);
        augmented_cache
            .groups
            .insert((dt, c.item.name.clone()), NameLookup::Unique(id));
    }

    let mut blank_group_ids: HashMap<i64, i64> = HashMap::new();
    for cb in checked_blanks
        .iter()
        .filter(|cb| cb.item.kind == "group" && cb.action != BlankAction::Skip)
    {
        let dt = i32::try_from(cb.item.detail_type)
            .map_err(|_| stable_err(prefix, "missing_item_choice_invalid", "非法账单类型"))?;
        let id = match cb.action {
            BlankAction::MapExisting => validate_blank_group_existing(
                tx,
                book_id,
                prefix,
                cb.item.detail_type,
                cb.existing_id,
            )?,
            BlankAction::Create => {
                let existing =
                    live_groups_by_name(tx, book_id, cb.item.detail_type, &cb.create_name)?;
                match existing.as_slice() {
                    [] => {
                        let repo = CategoryRepo::new(tx);
                        let sort = repo.next_group_sort(book_id, dt)?;
                        let id = repo.insert_group(&CategoryGroup {
                            id: 0,
                            book_id,
                            detail_type: dt,
                            icon: cb.icon.clone(),
                            name: cb.create_name.clone(),
                            color: None,
                            sort,
                            deleted: false,
                        })?;
                        created_groups += 1;
                        id
                    }
                    [id] => *id,
                    _ => {
                        return Err(stable_err(
                            prefix,
                            "missing_item_ambiguous",
                            "新建大类名称在当前账本存在多个同名存活项",
                        ));
                    }
                }
            }
            BlankAction::Skip => unreachable!(),
        };
        blank_group_ids.insert(cb.item.detail_type, id);
        augmented_cache
            .groups
            .insert((dt, String::new()), NameLookup::Unique(id));
    }

    for c in checked.iter().filter(|c| c.key.kind == "category") {
        let parent_group_name = c.item.parent_group_name.as_str();
        let group_key = MissingKey::new("group", parent_group_name, c.item.detail_type, "");
        let parent_id = if parent_group_name.is_empty() {
            let Some(&id) = blank_group_ids.get(&c.item.detail_type) else {
                return Err(stable_err(
                    prefix,
                    "category_parent_unresolved",
                    "小类所属大类未解析或账单类型不符",
                ));
            };
            id
        } else if let Some(&id) = group_ids.get(&group_key) {
            id
        } else {
            let Some(id) =
                existing_unique_group_id(tx, book_id, c.item.detail_type, parent_group_name)?
            else {
                return Err(stable_err(
                    prefix,
                    "category_parent_unresolved",
                    "小类所属大类未解析或账单类型不符",
                ));
            };
            id
        };
        let dt = i32::try_from(c.item.detail_type)
            .map_err(|_| stable_err(prefix, "category_parent_unresolved", "小类账单类型非法"))?;
        let id = match c.action {
            ResolutionAction::MapExisting => {
                validate_category_existing(tx, book_id, prefix, &c.item, &c.res, parent_id)?;
                c.res.existing_id
            }
            ResolutionAction::Create => {
                let existing = live_categories_by_name_global(
                    tx,
                    book_id,
                    c.item.detail_type,
                    &c.create_name,
                )?;
                match existing.as_slice() {
                    [] => {
                        let repo = CategoryRepo::new(tx);
                        let sort = repo.next_category_sort(parent_id)?;
                        let id = repo.insert_category(&Category {
                            id: 0,
                            book_id,
                            detail_type: dt,
                            group_id: parent_id,
                            icon: c.icon.clone(),
                            name: c.create_name.clone(),
                            color: None,
                            sort,
                            common_sort: sort,
                            use_count: 0,
                            deleted: false,
                        })?;
                        created_categories += 1;
                        id
                    }
                    [(existing_id, existing_group_id)] => {
                        if *existing_group_id == parent_id {
                            *existing_id
                        } else {
                            return Err(stable_err(
                                prefix,
                                "create_name_duplicate",
                                "新建小类名称与当前账本存活项重名或挂靠父组不一致",
                            ));
                        }
                    }
                    _ => {
                        return Err(stable_err(
                            prefix,
                            "missing_item_ambiguous",
                            "新建小类名称在当前账本存在多个同名存活项",
                        ));
                    }
                }
            }
        };
        augmented_cache
            .categories
            .insert((parent_id, c.item.name.clone()), NameLookup::Unique(id));
    }

    for c in checked.iter().filter(|c| c.key.kind == "account") {
        let id = match c.action {
            ResolutionAction::MapExisting => {
                validate_account_existing(tx, book_id, prefix, &c.item, &c.res)?;
                c.res.existing_id
            }
            ResolutionAction::Create => {
                let existing = live_accounts_by_name(tx, book_id, &c.create_name)?;
                match existing.as_slice() {
                    [] => {
                        let repo = AccountRepo::new(tx);
                        let sort = repo
                            .list_by_book(book_id)?
                            .iter()
                            .map(|a| a.sort)
                            .max()
                            .unwrap_or(0)
                            .saturating_add(1);
                        let id = repo.insert(&Account {
                            book_id,
                            kind: c.account_kind,
                            name: c.create_name.clone(),
                            icon: c.icon.clone(),
                            currency_id: book_currency_id(tx, book_id)?,
                            balance_cents: 0,
                            opening_balance_cents: 0,
                            include_in_net: true,
                            hide_type: 0,
                            billing_day_mode: 0,
                            repay_day_type: Some(0),
                            sort,
                            ..Default::default()
                        })?;
                        created_accounts += 1;
                        id
                    }
                    [id] => *id,
                    _ => {
                        return Err(stable_err(
                            prefix,
                            "missing_item_ambiguous",
                            "新建账户名称在当前账本存在多个同名存活项",
                        ));
                    }
                }
            }
        };
        augmented_cache
            .accounts
            .insert(c.item.name.clone(), NameLookup::Unique(id));
    }

    for c in checked.iter().filter(|c| c.key.kind == "member") {
        let id = match c.action {
            ResolutionAction::MapExisting => {
                validate_member_existing(tx, book_id, prefix, &c.item, &c.res)?;
                c.res.existing_id
            }
            ResolutionAction::Create => {
                let existing = live_members_by_name(tx, book_id, &c.create_name)?;
                match existing.as_slice() {
                    [] => {
                        let id = MemberRepo::new(tx).insert(&Member {
                            id: 0,
                            book_id,
                            name: c.create_name.clone(),
                            is_default: false,
                            avatar_path: None,
                            deleted: false,
                        })?;
                        created_members += 1;
                        id
                    }
                    [id] => *id,
                    _ => {
                        return Err(stable_err(
                            prefix,
                            "missing_item_ambiguous",
                            "新建成员名称在当前账本存在多个同名存活项",
                        ));
                    }
                }
            }
        };
        augmented_cache
            .members
            .insert(c.item.name.clone(), NameLookup::Unique(id));
    }

    for c in checked.iter().filter(|c| c.key.kind == "currency") {
        let cur = validate_currency_existing(tx, prefix, &c.item, &c.res)?;
        let token = c.item.name.clone();
        augmented_cache
            .currencies_by_code
            .insert(token.to_ascii_uppercase(), NameLookup::Unique(cur.clone()));
        augmented_cache
            .currencies_by_name
            .insert(token, NameLookup::Unique(cur));
    }

    for cb in checked_blanks
        .iter()
        .filter(|cb| cb.item.kind == "account" && cb.action != BlankAction::Skip)
    {
        let id = match cb.action {
            BlankAction::MapExisting => {
                validate_blank_account_existing(tx, book_id, prefix, cb.existing_id)?
            }
            BlankAction::Create => {
                let existing = live_accounts_by_name(tx, book_id, &cb.create_name)?;
                match existing.as_slice() {
                    [] => {
                        let repo = AccountRepo::new(tx);
                        let sort = repo
                            .list_by_book(book_id)?
                            .iter()
                            .map(|a| a.sort)
                            .max()
                            .unwrap_or(0)
                            .saturating_add(1);
                        let id = repo.insert(&Account {
                            book_id,
                            kind: cb.account_kind,
                            name: cb.create_name.clone(),
                            icon: cb.icon.clone(),
                            currency_id: book_currency_id(tx, book_id)?,
                            balance_cents: 0,
                            opening_balance_cents: 0,
                            include_in_net: true,
                            hide_type: 0,
                            billing_day_mode: 0,
                            repay_day_type: Some(0),
                            sort,
                            ..Default::default()
                        })?;
                        created_accounts += 1;
                        id
                    }
                    [id] => *id,
                    _ => {
                        return Err(stable_err(
                            prefix,
                            "missing_item_ambiguous",
                            "新建账户名称在当前账本存在多个同名存活项",
                        ));
                    }
                }
            }
            BlankAction::Skip => unreachable!(),
        };
        augmented_cache
            .accounts
            .insert(String::new(), NameLookup::Unique(id));
    }

    Ok((
        augmented_cache,
        UnifiedApplyCounts {
            created_accounts,
            created_groups,
            created_categories,
            created_members,
        },
    ))
}

/// 统一包提交时在写入前落位照片的回调。
pub(crate) type UnifiedBeforeWrite<'a> =
    dyn FnMut(&Connection, &[i64]) -> Result<(), StorageError> + 'a;

/// 统一包账单成员单事务提交结果。
pub(crate) struct UnifiedCommitOutcome {
    pub(crate) report: ImportReport,
    pub(crate) created_accounts: i64,
    pub(crate) created_groups: i64,
    pub(crate) created_categories: i64,
    pub(crate) created_members: i64,
}

/// 在调用方已开启的事务内校验并写入统一包账单成员（含缺项/缺字段确认与挂图键）。
#[allow(clippy::too_many_arguments)]
pub(crate) fn commit_unified_in_tx(
    tx: &Connection,
    book_id: i64,
    container: Container,
    file_name: &str,
    bytes: &[u8],
    now_ms: i64,
    utc_offset_ms: i64,
    allow_duplicate: bool,
    expected_source_sha256: &str,
    compat_mode: bool,
    item_resolutions: &[ImportItemResolution],
    blank_resolutions: &[BlankFieldResolution],
    skipped_lines: &[i64],
    keys_by_data_row: &HashMap<i64, Vec<String>>,
    before_write: &mut UnifiedBeforeWrite<'_>,
) -> Result<UnifiedCommitOutcome, StorageError> {
    let prefix = "LEDGER_PKG_ERR:";
    let digest = sha256_hex(bytes);
    if expected_source_sha256 != digest {
        return Err(stable_err(
            prefix,
            "preflight_stale",
            "源文件已变化，请重新预检后再提交",
        ));
    }
    let source: &'static str = match container {
        Container::Csv => "package_csv",
        Container::Xlsx => "package_xlsx",
    };
    let scan = scan_source_mode(
        tx,
        book_id,
        container,
        file_name,
        bytes,
        now_ms,
        utc_offset_ms,
        !allow_duplicate,
        compat_mode,
        Some(source),
        &[],
    )?;
    let analysis = build_analysis(&scan, MissingItemPolicy::NeedsMapping);

    let line_to_idx: HashMap<i64, usize> = scan
        .rows
        .iter()
        .enumerate()
        .map(|(idx, row)| (row.line, idx))
        .collect();
    let mut prev_line: Option<i64> = None;
    for &line in skipped_lines {
        if let Some(prev) = prev_line {
            if line <= prev {
                return Err(stable_err(
                    prefix,
                    "skip_selection_invalid",
                    "跳过行号必须升序且无重复",
                ));
            }
        }
        if !line_to_idx.contains_key(&line) {
            return Err(stable_err(
                prefix,
                "skip_selection_invalid",
                "跳过行号超出数据行范围",
            ));
        }
        prev_line = Some(line);
    }
    if scan.total == 0 {
        return Ok(UnifiedCommitOutcome {
            report: ImportReport {
                total: 0,
                imported: 0,
                skipped: 0,
                batch_id: 0,
                issues: Vec::new(),
            },
            created_accounts: 0,
            created_groups: 0,
            created_categories: 0,
            created_members: 0,
        });
    }

    let blank_items = if compat_mode {
        collect_blank_items(&scan, &analysis)
    } else {
        Vec::new()
    };
    let checked_blanks = check_blank_resolutions(prefix, &blank_items, blank_resolutions)?;
    let mut auto_skip: HashSet<i64> = HashSet::new();
    for cb in checked_blanks
        .iter()
        .filter(|cb| cb.action == BlankAction::Skip)
    {
        for (idx, row) in scan.rows.iter().enumerate() {
            if analysis.forced_group_by_row[idx].is_some() || row.q4_error.is_some() {
                continue;
            }
            if !row.blank_kinds.contains(&cb.item.kind.as_str()) {
                continue;
            }
            let Some((dtype, _)) = parse_type_token(cell(&row.cells, 0)) else {
                continue;
            };
            let dt = if cb.item.kind == "group" {
                i64::from(dtype)
            } else {
                0
            };
            if dt == cb.item.detail_type {
                auto_skip.insert(row.line);
            }
        }
    }
    if !auto_skip.is_empty() {
        let mut expanded = auto_skip.clone();
        for group in &scan.raw_groups {
            if group.lines.iter().any(|line| auto_skip.contains(line)) {
                expanded.extend(group.lines.iter().copied());
            }
        }
        auto_skip = expanded;
    }

    let selected: HashSet<i64> = skipped_lines.iter().copied().collect();
    for &line in skipped_lines {
        let Some(&idx) = line_to_idx.get(&line) else {
            return Err(stable_err(
                prefix,
                "skip_selection_invalid",
                "跳过行号超出数据行范围",
            ));
        };
        let forced = analysis.forced_group_by_row[idx].is_some();
        if !forced && analysis.dispositions[idx] != RowDisposition::Q4Skippable {
            return Err(stable_err(
                prefix,
                "skip_line_not_invalid",
                "所选行并非可跳过的行级错误行",
            ));
        }
    }
    for group in analysis.groups.iter().filter(|g| g.has_invalid_line) {
        let selected_count = group
            .lines
            .iter()
            .filter(|line| selected.contains(line))
            .count();
        if selected_count > 0 && selected_count != group.lines.len() {
            return Err(stable_err(
                prefix,
                "skip_group_incomplete",
                "退款组或组合组必须整组列入跳过列表",
            ));
        }
    }

    let (missing_items, missing_items_truncated) =
        collect_missing_items_excluding(tx, book_id, &scan, &analysis, &auto_skip)?;
    if missing_items_truncated {
        return Err(stable_err(
            prefix,
            "too_many_missing_items",
            "待确认缺项超过 200 个，请先补充或拆分文件后重试",
        ));
    }
    if analysis.invalid_rows > MAX_ISSUES as i64 {
        return Err(stable_err(
            prefix,
            "too_many_invalid_rows",
            "待审阅或待跳过的行数超过 200，请修正源文件或拆分后重试",
        ));
    }
    let checked = check_resolutions(prefix, &missing_items, item_resolutions)?;

    let has_unskipped_invalid = scan.rows.iter().enumerate().any(|(idx, row)| {
        matches!(
            analysis.dispositions[idx],
            RowDisposition::Q4Skippable
                | RowDisposition::MissingItemOnly
                | RowDisposition::ForcedGroupMember
        ) && !selected.contains(&row.line)
    });
    if has_unskipped_invalid {
        return Ok(UnifiedCommitOutcome {
            report: ImportReport {
                total: scan.total,
                imported: 0,
                skipped: analysis.invalid_rows,
                batch_id: 0,
                issues: analysis.issues.clone(),
            },
            created_accounts: 0,
            created_groups: 0,
            created_categories: 0,
            created_members: 0,
        });
    }
    if i64::try_from(selected.len()).unwrap_or(i64::MAX) != analysis.invalid_rows {
        return Err(stable_err(
            prefix,
            "internal_error",
            "跳过行与坏行计数不一致",
        ));
    }
    let mut effective_skipped = selected.clone();
    effective_skipped.extend(auto_skip.iter().copied());
    let effective_skipped_len = i64::try_from(effective_skipped.len())
        .map_err(|_| stable_err(prefix, "internal_error", "跳过行数溢出"))?;
    let imported_count = scan.total - effective_skipped_len;
    if imported_count < 0 {
        return Err(stable_err(prefix, "internal_error", "导入行计数不一致"));
    }
    if imported_count == 0 {
        return Err(stable_err(prefix, "no_valid_rows", "没有可写入的有效行"));
    }

    let (augmented_cache, counts) =
        apply_unified_resolutions(tx, book_id, prefix, &scan, &checked, &checked_blanks)?;

    let raw_rows: Vec<(i64, Vec<String>)> = scan
        .rows
        .iter()
        .map(|row| (row.line, row.cells.clone()))
        .collect();
    let fresh = scan_rows_with_cache_mode(
        tx,
        book_id,
        scan.version,
        &raw_rows,
        scan.opts.clone(),
        augmented_cache,
        scan.fp_key.clone(),
        scan.duplicate_batch_id,
        compat_mode,
    )?;
    let fresh_analysis = build_analysis(&fresh, MissingItemPolicy::NeedsMapping);

    let mut prepared_v1: Vec<PreparedRow> = Vec::new();
    let mut images_v1: Vec<Option<String>> = Vec::new();
    let mut prepared_v2: Vec<PreparedV2Row> = Vec::new();
    let mut images_v2_ordinary: Vec<Option<String>> = Vec::new();
    let mut imported_data_rows: Vec<i64> = Vec::new();
    for (idx, mut row) in fresh.rows.into_iter().enumerate() {
        let line = row.line;
        if effective_skipped.contains(&line) {
            continue;
        }
        let disposition = fresh_analysis.dispositions[idx];
        if disposition != RowDisposition::Valid {
            let code = if disposition == RowDisposition::BlankField
                || (disposition == RowDisposition::NeedsMapping && row.missing_error.is_none())
            {
                "blank_field_unresolved"
            } else if disposition == RowDisposition::NeedsMapping {
                "missing_item_unresolved"
            } else {
                "missing_item_choice_invalid"
            };
            return Err(stable_err(
                prefix,
                code,
                "确认选择应用后仍存在未解析或缺字段行",
            ));
        }
        let data_row = i64::try_from(idx.saturating_add(1))
            .map_err(|_| stable_err(prefix, "internal_error", "数据行号溢出"))?;
        let img_json = keys_by_data_row
            .get(&data_row)
            .and_then(|keys| crate::photo_package::encode_img_json(keys));
        match scan.version {
            LedgerVersion::V1 => {
                let Some(prepared) = row.v1_prepared.take() else {
                    return Err(stable_err(prefix, "internal_error", "有效行缺少预校验结果"));
                };
                prepared_v1.push(prepared);
                images_v1.push(img_json);
            }
            LedgerVersion::V2 => {
                let Some(prepared) = row.v2_prepared.take() else {
                    return Err(stable_err(prefix, "internal_error", "有效行缺少预校验结果"));
                };
                let is_ordinary = prepared.role == V2Role::Ordinary;
                prepared_v2.push(prepared);
                if is_ordinary {
                    images_v2_ordinary.push(img_json);
                }
            }
        }
        imported_data_rows.push(data_row);
    }
    if i64::try_from(imported_data_rows.len()).unwrap_or(i64::MAX) != imported_count {
        return Err(stable_err(
            prefix,
            "internal_error",
            "确认选择应用后有效行数不一致",
        ));
    }

    before_write(tx, &imported_data_rows)?;

    let mut issues: Vec<RowIssue> = Vec::new();
    for &line in skipped_lines {
        let Some(&idx) = line_to_idx.get(&line) else {
            return Err(stable_err(
                prefix,
                "skip_selection_invalid",
                "跳过行号超出数据行范围",
            ));
        };
        let row = &scan.rows[idx];
        if analysis.forced_group_by_row[idx].is_some() {
            if let Some((code, reason)) = row.q4_error {
                issues.push(RowIssue {
                    line,
                    code: code.to_string(),
                    reason: reason.to_string(),
                });
            } else if issues.len() < MAX_ISSUES {
                issues.push(RowIssue {
                    line,
                    code: "skip_group_member".to_string(),
                    reason: "随整组一并跳过".to_string(),
                });
            }
        } else if let Some((code, reason)) = row.q4_error {
            issues.push(RowIssue {
                line,
                code: code.to_string(),
                reason: reason.to_string(),
            });
        }
    }
    let mut auto_skip_sorted: Vec<i64> = auto_skip.into_iter().collect();
    auto_skip_sorted.sort_unstable();
    for line in auto_skip_sorted {
        if issues.len() < MAX_ISSUES {
            issues.push(RowIssue {
                line,
                code: "blank_field_skipped".to_string(),
                reason: "缺字段行按确认跳过".to_string(),
            });
        }
    }

    let report = match scan.version {
        LedgerVersion::V1 => write_v1_rows_in_tx(
            tx,
            book_id,
            scan.total,
            prepared_v1,
            effective_skipped_len,
            &scan.opts,
            &scan.fp_key,
            issues,
            Some(&images_v1),
        )?,
        LedgerVersion::V2 => write_v2_rows_in_tx(
            tx,
            book_id,
            scan.total,
            prepared_v2,
            effective_skipped_len,
            &scan.opts,
            &scan.fp_key,
            issues,
            Some(&images_v2_ordinary),
        )?,
    };
    if report.total != report.imported + report.skipped {
        return Err(stable_err(prefix, "internal_error", "导入计数内部不一致"));
    }
    Ok(UnifiedCommitOutcome {
        report,
        created_accounts: counts.created_accounts,
        created_groups: counts.created_groups,
        created_categories: counts.created_categories,
        created_members: counts.created_members,
    })
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used, clippy::expect_used)]
    use super::*;
    use crate::{open_memory, seed};
    use std::sync::atomic::{AtomicUsize, Ordering};

    static SEQ: AtomicUsize = AtomicUsize::new(0);

    fn temp_dir(tag: &str) -> std::path::PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "rstar-preflight-{tag}-{}-{}",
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

    fn csv_text(rows: &[&str]) -> String {
        format!(
            "{}\r\n{}\r\n",
            crate::tabular_import::STANDARD_HEADER_LINE,
            rows.join("\r\n")
        )
    }

    #[test]
    fn seam_needs_mapping_counts_and_missing_item_unresolved_guard() {
        let dir = temp_dir("seam");
        let path = dir.join("missing.csv");
        let text = csv_text(&[
            "支出,2026-11-01 08:00:00,餐饮,早餐,10.00,无此账户,,,,,,,,CNY,,,,",
            "支出,2026-11-02 08:00:00,餐饮,早餐,20.00,现金,,,,,,,,CNY,,,,",
        ]);
        std::fs::write(&path, &text).unwrap();
        let conn = seeded();
        let bytes = text.as_bytes();
        let pre = preflight_bytes(
            &conn,
            1,
            Container::Csv,
            "missing.csv",
            bytes,
            1_000,
            0,
            MissingItemPolicy::NeedsMapping,
        )
        .unwrap();
        assert_eq!(
            (
                pre.total,
                pre.valid_rows,
                pre.needs_mapping_rows,
                pre.invalid_rows
            ),
            (2, 1, 1, 0)
        );
        assert_eq!(
            pre.total,
            pre.valid_rows + pre.needs_mapping_rows + pre.invalid_rows
        );
        let sha = sha256_hex(bytes);
        let err = commit_skipping_bytes(
            &conn,
            1,
            Container::Csv,
            "missing.csv",
            bytes,
            1_000,
            0,
            false,
            &sha,
            &[],
            MissingItemPolicy::NeedsMapping,
        )
        .unwrap_err();
        assert!(
            err.to_string().contains("CSV_ERR:missing_item_unresolved:"),
            "{err}"
        );
        assert_eq!(
            conn.query_row("SELECT COUNT(*) FROM import_batches", [], |r| r
                .get::<_, i64>(0))
                .unwrap(),
            0
        );
        assert_eq!(
            conn.query_row("SELECT COUNT(*) FROM details", [], |r| r.get::<_, i64>(0))
                .unwrap(),
            0
        );
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn preflight_base_is_read_only_and_conserves_counts() {
        let dir = temp_dir("readonly");
        let path = dir.join("mixed.csv");
        std::fs::write(
            &path,
            csv_text(&[
                "支出,2026-11-01 08:00:00,餐饮,早餐,10.00,现金,,,,,,,,CNY,,,,",
                "支出,坏日期,餐饮,早餐,10.00,现金,,,,,,,,CNY,,,,",
                "支出,2026-11-03 08:00:00,餐饮,早餐,10.00,现金,,,,,,,,CNY,,,,",
            ]),
        )
        .unwrap();
        let conn = seeded();
        let before_cfg: i64 = conn
            .query_row("SELECT COUNT(*) FROM configs", [], |r| r.get(0))
            .unwrap();
        let pre = import_preflight_path(&conn, 1, &path, 1_000, 0).unwrap();
        assert_eq!(pre.format_version, "v1");
        assert_eq!(
            (
                pre.total,
                pre.valid_rows,
                pre.needs_mapping_rows,
                pre.invalid_rows
            ),
            (3, 2, 0, 1)
        );
        assert_eq!(pre.issues.len(), 1);
        assert_eq!(pre.issues[0].line, 3);
        assert_eq!(pre.issues[0].code, "date_invalid");
        assert!(!pre.issues_truncated);
        assert_eq!(pre.duplicate_batch_id, 0);
        assert_eq!(
            conn.query_row("SELECT COUNT(*) FROM details", [], |r| r.get::<_, i64>(0))
                .unwrap(),
            0
        );
        assert_eq!(
            conn.query_row("SELECT COUNT(*) FROM import_batches", [], |r| r
                .get::<_, i64>(0))
                .unwrap(),
            0
        );
        let after_cfg: i64 = conn
            .query_row("SELECT COUNT(*) FROM configs", [], |r| r.get(0))
            .unwrap();
        assert_eq!(before_cfg, after_cfg);
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
