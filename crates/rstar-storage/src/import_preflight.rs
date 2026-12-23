//! 导入只读预检与确认跳过提交（ADR-0096）。
//!
//! - 预检只读：解析/校验标准 CSV/XLSX（v1/v2），不写 DB/config/指纹/明细；
//! - 计数守恒：`total = valid_rows + needs_mapping_rows + invalid_rows`；
//! - 跳过仅接受纯行级 Q4 错误与必跳整组（退款组/组合组）全部成员；
//! - 缺项旧码按非可跳坏行计数；[`MissingItemPolicy`] 留出缺项映射策略 seam，
//!   使后续 Q2 合流可切换分类并复用 `needs_mapping_rows`/`missing_item_unresolved` 守卫。

use std::collections::{BTreeSet, HashMap, HashSet};
use std::path::Path;

use rusqlite::{Connection, OptionalExtension};

use crate::csvio::parse_standard_csv_versioned;
use crate::repo::account::AccountRepo;
use crate::repo::config::ConfigRepo;
use crate::repo::detail::DetailRepo;
use crate::repo::member::MemberRepo;
use crate::tabular_import::{
    find_active_import_batch, fingerprint_key, load_lookup_cache, sha256_hex, validate_header,
    validate_row_collect, ImportReport, PreparedRow, RowIssue, TabularImportOptions,
    ERR_PREFIX_CSV, ERR_PREFIX_XLSX, MAX_DATA_ROWS, MAX_ISSUES,
};
use crate::tabular_v2::{scan_v2_rows, validate_v2_header, LedgerVersion, PreparedV2Row, V2Role};
use crate::xlsx_import::{parse_standard_xlsx_versioned, MAX_FILE_BYTES};
use crate::StorageError;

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
enum Container {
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
    q4_error: Option<(&'static str, &'static str)>,
    missing_error: Option<(&'static str, &'static str)>,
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
    format_version: &'static str,
    total: i64,
    rows: Vec<ScannedRow>,
    raw_groups: Vec<RawGroup>,
    fp_key: String,
    duplicate_batch_id: i64,
    opts: TabularImportOptions,
}

type CodedError = (&'static str, &'static str);
type PartitionedErrors = (Option<CodedError>, Option<CodedError>);
type VersionedSource = (LedgerVersion, Vec<String>, Vec<(i64, Vec<String>)>);

fn partition_errors(errors: Vec<CodedError>) -> PartitionedErrors {
    let mut q4 = None;
    let mut missing = None;
    for (code, reason) in errors {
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
    let prefix = container.err_prefix();
    let opts = TabularImportOptions {
        source: container.source(),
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

    let format_version = match version {
        LedgerVersion::V1 => "v1",
        LedgerVersion::V2 => "v2",
    };
    let total =
        i64::try_from(rows.len()).map_err(|_| StorageError::Invalid("数据行数溢出".into()))?;
    if rows.is_empty() {
        return Ok(FlowScan {
            format_version,
            total: 0,
            rows: Vec::new(),
            raw_groups: Vec::new(),
            fp_key,
            duplicate_batch_id,
            opts,
        });
    }

    let cache = load_lookup_cache(conn, book_id)?;
    match version {
        LedgerVersion::V1 => {
            let mut scanned = Vec::with_capacity(rows.len());
            for (line, cells) in rows {
                match validate_row_collect(&cells, &cache, book_id, &opts) {
                    Ok(prepared) => scanned.push(ScannedRow {
                        line,
                        q4_error: None,
                        missing_error: None,
                        v1_prepared: Some(prepared),
                        v2_prepared: None,
                    }),
                    Err(errors) => {
                        let (q4_error, missing_error) = partition_errors(errors);
                        scanned.push(ScannedRow {
                            line,
                            q4_error,
                            missing_error,
                            v1_prepared: None,
                            v2_prepared: None,
                        });
                    }
                }
            }
            Ok(FlowScan {
                format_version,
                total,
                rows: scanned,
                raw_groups: Vec::new(),
                fp_key,
                duplicate_batch_id,
                opts,
            })
        }
        LedgerVersion::V2 => {
            let v2_scan = scan_v2_rows(conn, book_id, rows, &opts, &cache)?;
            let mut scanned = Vec::with_capacity(v2_scan.rows.len());
            for row in v2_scan.rows {
                let (q4_error, missing_error) = partition_errors(row.errors);
                let has_errors = q4_error.is_some() || missing_error.is_some();
                scanned.push(ScannedRow {
                    line: row.line,
                    q4_error,
                    missing_error,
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
                format_version,
                total,
                rows: scanned,
                raw_groups,
                fp_key,
                duplicate_batch_id,
                opts,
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
    let imported =
        i64::try_from(rows.len()).map_err(|_| StorageError::Invalid("导入行数溢出".into()))?;
    let tx = conn.unchecked_transaction()?;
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
    let d_repo = DetailRepo::new(&tx);
    let m_repo = MemberRepo::new(&tx);
    let mut affected_accounts = BTreeSet::new();
    for mut item in rows {
        item.detail.import_batch_id = Some(batch_id);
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
    let a_repo = AccountRepo::new(&tx);
    for acc_id in affected_accounts {
        a_repo.recalc_balance(acc_id)?;
    }
    ConfigRepo::new(&tx).set(fp_key, &batch_id.to_string())?;
    tx.commit()?;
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
    let imported =
        i64::try_from(rows.len()).map_err(|_| StorageError::Invalid("导入行数溢出".into()))?;
    let tx = conn.unchecked_transaction()?;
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
    let d_repo = DetailRepo::new(&tx);
    let m_repo = MemberRepo::new(&tx);
    let mut affected_accounts: BTreeSet<i64> = BTreeSet::new();
    let (ordinary, refunds): (Vec<_>, Vec<_>) = rows
        .into_iter()
        .partition(|row| row.role == V2Role::Ordinary);
    let mut key_to_new_id: HashMap<String, i64> = HashMap::new();
    let mut combo_anchors: HashMap<String, i64> = HashMap::new();
    for mut row in ordinary {
        row.detail.import_batch_id = Some(batch_id);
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
    let a_repo = AccountRepo::new(&tx);
    for acc_id in affected_accounts {
        a_repo.recalc_balance(acc_id)?;
    }
    ConfigRepo::new(&tx).set(fp_key, &batch_id.to_string())?;
    tx.commit()?;
    Ok(ImportReport {
        total,
        imported,
        skipped,
        batch_id,
        issues,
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
