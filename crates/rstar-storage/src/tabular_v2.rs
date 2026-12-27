//! 标准 29 列单表 `standard-ledger-v2` 解析、校验与入库（ADR-0095）。
//!
//! 结构/业务重复错误直接返回稳定码；纯行级字段错误沿用整单拒绝报告。
//! 退款子单/差额行与父单同批写入，父单 `refund_amount_cents` 由有效子单重算。

use std::collections::{BTreeSet, HashMap};

use rusqlite::{Connection, OptionalExtension};

use rstar_core::currency::MAX_CONVERT_AMOUNT_CENTS;
use rstar_core::{detail_type, source};

use crate::repo::account::AccountRepo;
use crate::repo::config::ConfigRepo;
use crate::repo::detail::{Detail, DetailRepo};
use crate::repo::member::MemberRepo;
use crate::tabular_import::{
    cell, find_active_import_batch, fingerprint_key, load_lookup_cache, parse_date_only_local,
    parse_strict_datetime_local, parse_type_token, push_issue, sha256_hex,
    validate_row_collect_mode, ImportReport, LookupCache, NameLookup, PreparedRow, RowIssue,
    TabularImportOptions, MAX_DATA_ROWS,
};
use crate::StorageError;

/// v2 版本标记（首条非空记录单格）。
pub const STANDARD_V2_MARKER: &str = "#rstar-standard-ledger-v2";

/// v2 精确列数。
pub const STANDARD_V2_COLUMN_COUNT: usize = 29;

/// v2 精确 29 列表头（冻结自 `docs/import/standard-ledger-v2.md`）。
pub const STANDARD_V2_HEADERS: [&str; STANDARD_V2_COLUMN_COUNT] = [
    "类型",
    "日期",
    "大类",
    "小类",
    "金额",
    "账户",
    "对方账户",
    "报销",
    "不计收支",
    "不计预算",
    "收付状态",
    "借贷对方",
    "备注",
    "币种",
    "优惠",
    "手续费",
    "原币金额",
    "汇率x1000",
    "行角色",
    "行键",
    "父行键",
    "组合组键",
    "组合组名",
    "借贷方向",
    "对方金额",
    "到期还款日",
    "手续费含金额",
    "导入键",
    "是否报销",
];

/// v2 CSV 表头行。
pub const STANDARD_V2_HEADER_LINE: &str = "类型,日期,大类,小类,金额,账户,对方账户,报销,不计收支,不计预算,收付状态,借贷对方,备注,币种,优惠,手续费,原币金额,汇率x1000,行角色,行键,父行键,组合组键,组合组名,借贷方向,对方金额,到期还款日,手续费含金额,导入键,是否报销";

/// 标准表版本。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LedgerVersion {
    /// 标准 18 列 v1。
    V1,
    /// 标准 29 列 v2。
    V2,
}

/// v2 行角色。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum V2Role {
    Ordinary,
    RefundChild,
    RefundDiff,
}

impl V2Role {
    fn from_cell(raw: &str) -> Option<Self> {
        match raw {
            "普通" => Some(Self::Ordinary),
            "退款子单" => Some(Self::RefundChild),
            "退款差额" => Some(Self::RefundDiff),
            _ => None,
        }
    }
}

/// 校验 v2 表头是否精确 29 列。
pub fn validate_v2_header(header: &[String], err_prefix: &str) -> Result<(), StorageError> {
    if header.len() != STANDARD_V2_COLUMN_COUNT {
        return Err(StorageError::Invalid(format!(
            "{err_prefix}invalid_header: v2 表头列数为 {}，须为精确 29 列标准表头",
            header.len()
        )));
    }
    for (idx, (got, expected)) in header.iter().zip(STANDARD_V2_HEADERS.iter()).enumerate() {
        if got.trim() != *expected {
            return Err(StorageError::Invalid(format!(
                "{err_prefix}invalid_header: v2 第 {} 列名不匹配（须为精确 29 列标准表头）",
                idx + 1
            )));
        }
    }
    Ok(())
}

/// 判断是否规范 `h2:` 行键（`h2:` + 64 位小写 hex）。
pub(crate) fn is_valid_h2(value: &str) -> bool {
    is_prefixed_lower_hex(value, "h2:")
}

/// 判断是否规范 `c2:` 组合组键。
pub(crate) fn is_valid_c2(value: &str) -> bool {
    is_prefixed_lower_hex(value, "c2:")
}

/// 判断是否规范 `h1:` 导入键。
pub(crate) fn is_valid_h1(value: &str) -> bool {
    is_prefixed_lower_hex(value, "h1:")
}

fn is_prefixed_lower_hex(value: &str, prefix: &str) -> bool {
    let Some(rest) = value.strip_prefix(prefix) else {
        return false;
    };
    rest.len() == 64
        && rest
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

/// v2 导出固定行键算法。
pub(crate) fn make_row_key(book_id: i64, detail_id: i64) -> String {
    let material = format!("rstar-ledger-v2-row\0{book_id}:{detail_id}");
    format!("h2:{}", sha256_hex(material.as_bytes()))
}

/// v2 导出组合组键算法（按组合组锚点 id）。
pub(crate) fn make_combo_key(book_id: i64, combo_group_id: i64) -> String {
    let material = format!("rstar-ledger-v2-combo\0{book_id}:{combo_group_id}");
    format!("c2:{}", sha256_hex(material.as_bytes()))
}

/// v2 导出组合组键回退（组合组 id 缺失但组名非空时按行生成，避免与真实组混同）。
pub(crate) fn make_combo_key_fallback(book_id: i64, detail_id: i64) -> String {
    let material = format!("rstar-ledger-v2-combo-row\0{book_id}:{detail_id}");
    format!("c2:{}", sha256_hex(material.as_bytes()))
}

/// v2 `借贷方向` 中文 token → 库内 `loan_role`。
pub(crate) fn loan_role_from_token(token: &str) -> Option<&'static str> {
    match token {
        "借入" => Some("borrow_in"),
        "收款" => Some("collect"),
        "借出" => Some("lend_out"),
        "还款" => Some("repay"),
        _ => None,
    }
}

/// 库内 `loan_role` → v2 `借贷方向` 中文 token。
pub(crate) fn loan_role_to_token(role: &str) -> Option<&'static str> {
    match role {
        "borrow_in" => Some("借入"),
        "collect" => Some("收款"),
        "lend_out" => Some("借出"),
        "repay" => Some("还款"),
        _ => None,
    }
}

/// 严格解析 v2 非负/带符号定点金额，返回稳定金额错误码。
pub(crate) fn parse_v2_amount_cents(
    raw: &str,
    decimals: i64,
    signed: bool,
) -> Result<i64, &'static str> {
    let text = raw.trim();
    if text.is_empty() {
        return Err("amount_empty");
    }
    if decimals != 0 && decimals != 2 {
        return Err("currency_decimals_unsupported");
    }
    let (negative, body) = if signed {
        if let Some(rest) = text.strip_prefix('-') {
            (true, rest)
        } else {
            (false, text)
        }
    } else {
        (false, text)
    };
    if body.is_empty() || body.starts_with('+') || body.starts_with('-') {
        return Err("amount_invalid");
    }
    let mut parts = body.split('.');
    let int_part = parts.next().unwrap_or("");
    let frac_part = parts.next();
    if parts.next().is_some()
        || int_part.is_empty()
        || !int_part.bytes().all(|b| b.is_ascii_digit())
    {
        return Err("amount_invalid");
    }
    let frac: i64 = match frac_part {
        None => 0,
        Some(frac) => {
            if frac.is_empty() || !frac.bytes().all(|b| b.is_ascii_digit()) {
                return Err("amount_invalid");
            }
            if decimals == 0 || frac.len() > 2 {
                return Err("amount_invalid_decimals");
            }
            match frac.len() {
                1 => frac
                    .parse::<i64>()
                    .map_err(|_| "amount_invalid")?
                    .checked_mul(10)
                    .ok_or("amount_overflow")?,
                _ => frac.parse::<i64>().map_err(|_| "amount_invalid")?,
            }
        }
    };
    let whole: i128 = int_part.parse().map_err(|_| "amount_overflow")?;
    let cents = whole
        .checked_mul(100)
        .and_then(|v| v.checked_add(i128::from(frac)))
        .ok_or("amount_overflow")?;
    if !(0..=i128::from(MAX_CONVERT_AMOUNT_CENTS)).contains(&cents) {
        return Err("amount_overflow");
    }
    let cents = i64::try_from(cents).map_err(|_| "amount_overflow")?;
    if negative && cents != 0 {
        Ok(-cents)
    } else {
        Ok(cents)
    }
}

fn parse_v2_full_datetime(raw: &str, utc_offset_ms: i64) -> Option<i64> {
    let s = raw.trim();
    if s.len() != 19 {
        return None;
    }
    parse_strict_datetime_local(s, utc_offset_ms)
}

fn structural(err_prefix: &str, code: &str, detail: &str) -> StorageError {
    StorageError::Invalid(format!("{err_prefix}{code}: {detail}"))
}

/// 校验通过的 v2 行（提交前）。
#[derive(Debug)]
pub(crate) struct PreparedV2Row {
    pub(crate) role: V2Role,
    pub(crate) row_key: String,
    pub(crate) parent_key: Option<String>,
    pub(crate) combo_key: Option<String>,
    pub(crate) detail: Detail,
    pub(crate) currency_rate_e8: i64,
    pub(crate) currency_rate_source: &'static str,
    pub(crate) currency_rate_est: bool,
    pub(crate) counterparty_member_id: Option<i64>,
}

/// 预校验后的 v2 导入。
pub struct PreparedV2Import {
    total: i64,
    rows: Vec<PreparedV2Row>,
    issues: Vec<RowIssue>,
    error_count: usize,
    fingerprint_key: String,
}

impl PreparedV2Import {
    /// 数据区总行数。
    pub fn total(&self) -> i64 {
        self.total
    }

    /// 是否存在行级错误。
    pub fn has_errors(&self) -> bool {
        self.error_count > 0
    }

    /// 行级错误总数。
    pub fn error_count(&self) -> usize {
        self.error_count
    }

    /// 行级错误明细。
    pub fn issues(&self) -> &[RowIssue] {
        &self.issues
    }

    /// 全单拒绝报告。
    pub fn rejected_report(&self) -> ImportReport {
        ImportReport {
            total: self.total,
            imported: 0,
            skipped: self.error_count as i64,
            batch_id: 0,
            issues: self.issues.clone(),
        }
    }
}

struct RawV2Row {
    line: i64,
    cells: Vec<String>,
    role: V2Role,
    row_key: String,
    parent_key: String,
    combo_key: String,
    combo_name: String,
    import_key: String,
    detail_type: Option<i32>,
    type_token: String,
    parent_idx: Option<usize>,
}

fn normalize_cells(raw: &[String]) -> Vec<String> {
    raw.iter()
        .enumerate()
        .map(|(i, c)| {
            if i == 12 {
                c.clone()
            } else {
                c.trim().to_string()
            }
        })
        .collect()
}

/// v2 第一段：只读校验/建图（不写库）。
pub fn prepare_v2_commit(
    conn: &Connection,
    book_id: i64,
    source_bytes: &[u8],
    rows: Vec<(i64, Vec<String>)>,
    opts: &TabularImportOptions,
) -> Result<PreparedV2Import, StorageError> {
    prepare_v2_commit_inner(conn, book_id, source_bytes, rows, opts, false)
}

/// 补图预校验：与 [`prepare_v2_commit`] 同口径，但不因目标批次自身的既有
/// 规范 `h1:` 导入键而判冲突（补图不新增明细，只更新既有批次图片）。
pub(crate) fn prepare_v2_commit_for_photo_supplement(
    conn: &Connection,
    book_id: i64,
    source_bytes: &[u8],
    rows: Vec<(i64, Vec<String>)>,
    opts: &TabularImportOptions,
) -> Result<PreparedV2Import, StorageError> {
    prepare_v2_commit_inner(conn, book_id, source_bytes, rows, opts, true)
}

fn prepare_v2_commit_inner(
    conn: &Connection,
    book_id: i64,
    source_bytes: &[u8],
    rows: Vec<(i64, Vec<String>)>,
    opts: &TabularImportOptions,
    skip_import_key_conflict: bool,
) -> Result<PreparedV2Import, StorageError> {
    let prefix = opts.err_prefix;
    if rows.len() > MAX_DATA_ROWS {
        return Err(StorageError::Invalid(format!(
            "{prefix}too_many_rows: 数据行数超过上限 {MAX_DATA_ROWS}"
        )));
    }
    if rows.is_empty() {
        return Ok(PreparedV2Import {
            total: 0,
            rows: Vec::new(),
            issues: Vec::new(),
            error_count: 0,
            fingerprint_key: String::new(),
        });
    }

    let digest = sha256_hex(source_bytes);
    let fp_key = fingerprint_key(book_id, &digest);
    if !opts.allow_duplicate {
        if let Some(prev_batch_id) = find_active_import_batch(conn, book_id, &fp_key)? {
            return Err(StorageError::Invalid(format!(
                "{prefix}duplicate: 文件已于批次 #{prev_batch_id} 导入，如需重复导入请允许重复"
            )));
        }
    }

    let cache = load_lookup_cache(conn, book_id)?;
    let total = rows.len() as i64;

    let graph = analyze_v2_graph(
        conn,
        book_id,
        &rows,
        prefix,
        &cache,
        skip_import_key_conflict,
    )?;
    let raw_rows = graph.raw_rows;
    let combo_names = graph.combo_names;

    // 逐行字段校验。
    let base_decimals = cache.book_base.decimals;
    let mut prepared_rows: Vec<PreparedV2Row> = Vec::with_capacity(raw_rows.len());
    let mut issues = Vec::new();
    let mut error_count = 0usize;
    for idx in 0..raw_rows.len() {
        let row = &raw_rows[idx];
        match row.role {
            V2Role::Ordinary => {
                match validate_v2_ordinary_row(row, &cache, book_id, opts, base_decimals) {
                    Ok(Ok(mut prepared)) => {
                        if let Some(key) = prepared.combo_key.as_deref() {
                            if let Some(name) = combo_names.get(key) {
                                prepared.detail.combo_name = Some(name.clone());
                            }
                        }
                        prepared_rows.push(prepared);
                    }
                    Ok(Err(errors)) => {
                        for (code, reason) in errors {
                            push_issue(&mut issues, &mut error_count, row.line, code, reason);
                        }
                    }
                    Err(error) => return Err(error),
                }
            }
            V2Role::RefundChild | V2Role::RefundDiff => {
                let parent_idx = row.parent_idx;
                let parent = parent_idx.map(|i| &raw_rows[i]);
                match validate_v2_refund_row(
                    row,
                    parent,
                    &cache,
                    book_id,
                    opts,
                    base_decimals,
                    false,
                ) {
                    Ok(Ok(prepared)) => prepared_rows.push(prepared),
                    Ok(Err(errors)) => {
                        for (code, reason) in errors {
                            push_issue(&mut issues, &mut error_count, row.line, code, reason);
                        }
                    }
                    Err(error) => return Err(error),
                }
            }
        }
    }

    // 退款累计超父单金额（结构性）。
    let parent_by_key: HashMap<&str, &PreparedV2Row> = prepared_rows
        .iter()
        .filter(|r| r.role == V2Role::Ordinary)
        .map(|r| (r.row_key.as_str(), r))
        .collect();
    let mut child_abs_by_parent: HashMap<&str, i64> = HashMap::new();
    for row in &prepared_rows {
        if row.role != V2Role::RefundChild {
            continue;
        }
        let Some(parent_key) = row.parent_key.as_deref() else {
            continue;
        };
        let abs = row.detail.amount_cents.unsigned_abs();
        let Ok(abs) = i64::try_from(abs) else {
            return Err(structural(
                prefix,
                "v2_refund_over_amount",
                "退款子单累计超过父单金额",
            ));
        };
        let entry = child_abs_by_parent.entry(parent_key).or_insert(0);
        *entry = entry.saturating_add(abs);
    }
    for (parent_key, total_abs) in child_abs_by_parent {
        if let Some(parent) = parent_by_key.get(parent_key) {
            if total_abs > parent.detail.amount_cents {
                return Err(structural(
                    prefix,
                    "v2_refund_over_amount",
                    "退款子单累计超过父单金额",
                ));
            }
        }
    }

    Ok(PreparedV2Import {
        total,
        rows: prepared_rows,
        issues,
        error_count,
        fingerprint_key: fp_key,
    })
}

struct V2Graph {
    raw_rows: Vec<RawV2Row>,
    refund_parent_flags: Vec<bool>,
    combo_names: HashMap<String, String>,
}

fn analyze_v2_graph(
    conn: &Connection,
    book_id: i64,
    rows: &[(i64, Vec<String>)],
    prefix: &str,
    cache: &LookupCache,
    skip_import_key_conflict: bool,
) -> Result<V2Graph, StorageError> {
    let mut raw_rows: Vec<RawV2Row> = Vec::with_capacity(rows.len());
    let mut row_key_index: HashMap<String, usize> = HashMap::new();
    let mut seen_import_keys: HashMap<String, i64> = HashMap::new();
    for (line, raw) in rows.iter() {
        if raw.len() != STANDARD_V2_COLUMN_COUNT {
            return Err(structural(
                prefix,
                "column_count_mismatch",
                "v2 数据行必须恰好 29 列",
            ));
        }
        let cells = normalize_cells(raw);
        let role = V2Role::from_cell(cell(&cells, 18))
            .ok_or_else(|| structural(prefix, "v2_row_role_invalid", "行角色值非法"))?;
        let row_key = cell(&cells, 19).to_string();
        if !is_valid_h2(&row_key) {
            return Err(structural(
                prefix,
                "v2_row_key_invalid",
                "行键须为 h2: 加 64 位小写十六进制",
            ));
        }
        if row_key_index.contains_key(&row_key) {
            return Err(structural(
                prefix,
                "v2_row_key_duplicate",
                "同一文件内行键重复",
            ));
        }
        let idx = raw_rows.len();
        row_key_index.insert(row_key.clone(), idx);

        let import_key = cell(&cells, 27).to_string();
        if !import_key.is_empty() {
            if !is_valid_h1(&import_key) {
                return Err(structural(
                    prefix,
                    "v2_import_key_invalid",
                    "导入键须为空或 h1: 加 64 位小写十六进制",
                ));
            }
            if seen_import_keys.insert(import_key.clone(), *line).is_some() {
                return Err(structural(
                    prefix,
                    "v2_import_key_duplicate",
                    "同一文件内导入键重复",
                ));
            }
        }

        let type_token = cell(&cells, 0).to_string();
        let (detail_type, _is_pre) = match parse_type_token(&type_token) {
            Some((dt, pre)) => (Some(dt), pre),
            None => (None, false),
        };
        let parent_key = cell(&cells, 20).to_string();
        let combo_key = cell(&cells, 21).to_string();
        let combo_name = cell(&cells, 22).to_string();
        raw_rows.push(RawV2Row {
            line: *line,
            cells,
            role,
            row_key,
            parent_key,
            combo_key,
            combo_name,
            import_key,
            detail_type,
            type_token,
            parent_idx: None,
        });
    }

    // 父行键与退款类型校验（结构性）。先建完整行表，支持父单出现在退款行之后。
    let mut refund_parent_flags = vec![false; raw_rows.len()];
    for idx in 0..raw_rows.len() {
        let role = raw_rows[idx].role;
        if role == V2Role::Ordinary {
            if !raw_rows[idx].parent_key.is_empty() {
                return Err(structural(
                    prefix,
                    "v2_parent_key_invalid",
                    "普通行父行键必须留空",
                ));
            }
            continue;
        }
        let parent_key = raw_rows[idx].parent_key.clone();
        if !is_valid_h2(&parent_key) {
            return Err(structural(
                prefix,
                "v2_parent_key_invalid",
                "退款行父行键缺失或格式非法",
            ));
        }
        let Some(&parent_idx) = row_key_index.get(&parent_key) else {
            return Err(structural(
                prefix,
                "v2_parent_key_invalid",
                "退款行父行键悬空",
            ));
        };
        if raw_rows[parent_idx].role != V2Role::Ordinary
            || !is_refund_eligible_type_token(&raw_rows[parent_idx].type_token)
        {
            return Err(structural(
                prefix,
                "v2_parent_key_invalid",
                "父行键须引用同文件支出或收入普通行",
            ));
        }
        raw_rows[idx].parent_idx = Some(parent_idx);
        refund_parent_flags[parent_idx] = true;

        if raw_rows[idx].detail_type.is_none() {
            // 类型非法属于行级错误，后续统一报告。
            continue;
        }
        if !is_refund_eligible_type_token(&raw_rows[idx].type_token) {
            return Err(structural(
                prefix,
                "v2_refund_parent_mismatch",
                "退款行类型须为支出或收入",
            ));
        }
        if raw_rows[idx].type_token != raw_rows[parent_idx].type_token {
            return Err(structural(
                prefix,
                "v2_refund_parent_mismatch",
                "退款行类型须与父单一致",
            ));
        }
    }

    // 组合字段结构校验与退款父单互斥。
    let mut combo_names: HashMap<String, String> = HashMap::new();
    for idx in 0..raw_rows.len() {
        let row = &raw_rows[idx];
        match row.role {
            V2Role::Ordinary => {
                if !row.combo_key.is_empty() && !is_valid_c2(&row.combo_key) {
                    return Err(structural(
                        prefix,
                        "v2_combo_invalid",
                        "组合组键须为 c2: 加 64 位小写十六进制",
                    ));
                }
                if !row.combo_name.is_empty() && row.combo_key.is_empty() {
                    return Err(structural(
                        prefix,
                        "v2_combo_invalid",
                        "组合组名不能脱离组合组键",
                    ));
                }
                if refund_parent_flags[idx]
                    && (!row.combo_key.is_empty() || !row.combo_name.is_empty())
                {
                    return Err(structural(
                        prefix,
                        "v2_combo_invalid",
                        "退款父单不得同时属于组合组",
                    ));
                }
                if !row.combo_key.is_empty() && !row.combo_name.is_empty() {
                    if let Some(first) = combo_names.get(&row.combo_key) {
                        if first != &row.combo_name {
                            return Err(structural(
                                prefix,
                                "v2_combo_invalid",
                                "同一组合组键的组名必须一致",
                            ));
                        }
                    } else {
                        combo_names.insert(row.combo_key.clone(), row.combo_name.clone());
                    }
                }
            }
            V2Role::RefundChild | V2Role::RefundDiff => {
                if !row.combo_key.is_empty() || !row.combo_name.is_empty() {
                    return Err(structural(
                        prefix,
                        "v2_combo_invalid",
                        "退款行不得填写组合字段",
                    ));
                }
            }
        }
    }

    // 同父单重复差额行（结构性）。
    let mut diff_counts: HashMap<usize, usize> = HashMap::new();
    for row in &raw_rows {
        if row.role != V2Role::RefundDiff {
            continue;
        }
        let Some(parent_idx) = row.parent_idx else {
            continue;
        };
        let count = diff_counts.entry(parent_idx).or_insert(0);
        *count += 1;
        if *count > 1 {
            return Err(structural(
                prefix,
                "v2_refund_duplicate_diff",
                "每个父单最多允许一条退款差额行",
            ));
        }
    }

    // 退款子单累计超过父单金额（结构性；按原始行解析，不受其他行级错误影响）。
    {
        let base_decimals = cache.book_base.decimals;
        let mut parent_cents_by_key: HashMap<&str, i64> = HashMap::new();
        for row in &raw_rows {
            if row.role != V2Role::Ordinary || !is_refund_eligible_type_token(&row.type_token) {
                continue;
            }
            if let Ok(cents) = parse_v2_amount_cents(cell(&row.cells, 4), base_decimals, false) {
                parent_cents_by_key.insert(row.row_key.as_str(), cents);
            }
        }
        let mut raw_child_abs: HashMap<&str, i64> = HashMap::new();
        for row in &raw_rows {
            if row.role != V2Role::RefundChild {
                continue;
            }
            let Some(parent_idx) = row.parent_idx else {
                continue;
            };
            let parent = &raw_rows[parent_idx];
            if !is_refund_eligible_type_token(&row.type_token)
                || row.type_token != parent.type_token
            {
                continue;
            }
            if let Ok(cents) = parse_v2_amount_cents(cell(&row.cells, 4), base_decimals, true) {
                let sign_ok = (parent.detail_type == Some(detail_type::EXPENSE) && cents > 0)
                    || (parent.detail_type == Some(detail_type::INCOME) && cents < 0);
                if sign_ok {
                    let abs = cents.unsigned_abs();
                    let abs = i64::try_from(abs).map_err(|_| {
                        structural(prefix, "v2_refund_over_amount", "退款子单累计超过父单金额")
                    })?;
                    let entry = raw_child_abs.entry(parent.row_key.as_str()).or_insert(0);
                    *entry = entry.saturating_add(abs);
                }
            }
        }
        for (parent_key, total_abs) in raw_child_abs {
            if let Some(parent_cents) = parent_cents_by_key.get(parent_key) {
                if total_abs > *parent_cents {
                    return Err(structural(
                        prefix,
                        "v2_refund_over_amount",
                        "退款子单累计超过父单金额",
                    ));
                }
            }
        }
    }

    // 导入键与当前账本 live 行冲突（业务重复，整单拒）；补图只更新既有批次图片，跳过。
    if !skip_import_key_conflict {
        for key in seen_import_keys.keys() {
            let exists: Option<i64> = conn
                .query_row(
                    "SELECT id FROM details
                     WHERE book_id = ?1 AND import_row_key = ?2 AND deleted = 0 LIMIT 1",
                    rusqlite::params![book_id, key],
                    |r| r.get(0),
                )
                .optional()?;
            if exists.is_some() {
                return Err(structural(
                    prefix,
                    "import_key_conflict",
                    "导入键与当前账本现有明细冲突",
                ));
            }
        }
    }

    Ok(V2Graph {
        raw_rows,
        refund_parent_flags,
        combo_names,
    })
}

/// v2 预检扫描结果：逐行校验结果（含全部错误）与引用组关系（不含 has_invalid_line，由上层按 Q4 错误判定）。
pub(crate) struct V2ScannedRow {
    pub(crate) line: i64,
    pub(crate) prepared: Option<PreparedV2Row>,
    pub(crate) errors: Vec<(&'static str, &'static str)>,
}

pub(crate) struct V2GroupRelation {
    pub(crate) kind: &'static str,
    pub(crate) lines: Vec<i64>,
    pub(crate) parent_line: i64,
}

pub(crate) struct V2Scan {
    pub(crate) rows: Vec<V2ScannedRow>,
    pub(crate) groups: Vec<V2GroupRelation>,
}

struct V2OrdinaryExtras {
    loan_role: Option<String>,
    target_amount_cents: Option<i64>,
    due_date_ms: Option<i64>,
    fee_included: bool,
    is_reimburse: bool,
    errors: Vec<(&'static str, &'static str)>,
}

fn evaluate_v2_ordinary_extras(
    cells: &[String],
    dtype: i32,
    base_decimals: i64,
    opts: &TabularImportOptions,
    default_is_reimburse: bool,
) -> V2OrdinaryExtras {
    let mut errors: Vec<(&'static str, &'static str)> = Vec::new();
    let mut loan_role = None;
    let loan_token = cell(cells, 23);
    if !loan_token.is_empty() {
        if dtype != detail_type::BORROW {
            errors.push(("v2_loan_role_invalid", "借贷方向仅允许借贷普通行填写"));
        } else if let Some(role) = loan_role_from_token(loan_token) {
            loan_role = Some(role.to_string());
        } else {
            errors.push(("v2_loan_role_invalid", "借贷方向仅允许借入/收款/借出/还款"));
        }
    }

    let mut target_amount_cents = None;
    let target_raw = cell(cells, 24);
    if !target_raw.is_empty() {
        if dtype != detail_type::TRANSFER && dtype != detail_type::BORROW {
            errors.push((
                "v2_target_amount_not_allowed",
                "对方金额仅允许转账/借贷普通行填写",
            ));
        } else {
            match parse_v2_amount_cents(target_raw, base_decimals, false) {
                Ok(cents) => target_amount_cents = Some(cents),
                Err(code) => errors.push((code, "对方金额格式非法或超出范围")),
            }
        }
    }

    let mut due_date_ms = None;
    let due_raw = cell(cells, 25);
    if !due_raw.is_empty() {
        if dtype != detail_type::BORROW {
            errors.push(("v2_due_date_not_allowed", "到期还款日仅允许借贷普通行填写"));
        } else if let Some(ms) = parse_v2_full_datetime(due_raw, opts.utc_offset_ms) {
            due_date_ms = Some(ms);
        } else {
            errors.push(("invalid_date", "到期还款日格式或公历时间非法"));
        }
    }

    let mut fee_included = false;
    match cell(cells, 26) {
        "" => {}
        "是" => fee_included = true,
        _ => errors.push((
            "v2_fee_included_invalid",
            "手续费含金额仅允许留空或填「是」",
        )),
    }

    let mut is_reimburse = default_is_reimburse;
    match cell(cells, 28) {
        "" => {}
        "是" => is_reimburse = true,
        "否" => is_reimburse = false,
        _ => errors.push(("v2_is_reimburse_invalid", "是否报销仅允许留空、是或否")),
    }

    V2OrdinaryExtras {
        loan_role,
        target_amount_cents,
        due_date_ms,
        fee_included,
        is_reimburse,
        errors,
    }
}

fn validate_v2_ordinary_row_preflight(
    row: &RawV2Row,
    cache: &LookupCache,
    book_id: i64,
    opts: &TabularImportOptions,
    base_decimals: i64,
    compat_mode: bool,
) -> (Option<PreparedV2Row>, Vec<(&'static str, &'static str)>) {
    let cells = &row.cells;
    match validate_row_collect_mode(&cells[..18], cache, book_id, opts, compat_mode) {
        Ok(v1_prepared) => {
            let crate::tabular_import::PreparedRow {
                mut detail,
                currency_rate_e8,
                currency_rate_source,
                currency_rate_est,
                counterparty_member_id,
            } = v1_prepared;
            let dtype = detail.detail_type;
            let extras = evaluate_v2_ordinary_extras(
                cells,
                dtype,
                base_decimals,
                opts,
                detail.bx_state != 0,
            );
            if !extras.errors.is_empty() {
                return (None, extras.errors);
            }
            detail.loan_role = extras.loan_role;
            detail.target_amount_cents = extras.target_amount_cents;
            detail.due_date_ms = extras.due_date_ms;
            detail.fee_included = extras.fee_included;
            detail.is_reimburse = extras.is_reimburse;
            if !row.import_key.is_empty() {
                detail.import_row_key = Some(row.import_key.clone());
            }
            let combo_key = if row.combo_key.is_empty() {
                None
            } else {
                Some(row.combo_key.clone())
            };
            (
                Some(PreparedV2Row {
                    role: V2Role::Ordinary,
                    row_key: row.row_key.clone(),
                    parent_key: None,
                    combo_key,
                    detail,
                    currency_rate_e8,
                    currency_rate_source,
                    currency_rate_est,
                    counterparty_member_id,
                }),
                Vec::new(),
            )
        }
        Err(mut errors) => {
            if let Some(dtype) = row.detail_type {
                let extras = evaluate_v2_ordinary_extras(cells, dtype, base_decimals, opts, false);
                errors.extend(extras.errors);
            }
            (None, errors)
        }
    }
}

/// 预检扫描（带统一包 `compat_mode`）：严格调用方固定 `false`。
pub(crate) fn scan_v2_rows_mode(
    conn: &Connection,
    book_id: i64,
    rows: &[(i64, Vec<String>)],
    opts: &TabularImportOptions,
    cache: &LookupCache,
    compat_mode: bool,
) -> Result<V2Scan, StorageError> {
    let prefix = opts.err_prefix;
    let graph = analyze_v2_graph(conn, book_id, rows, prefix, cache, false)?;
    let base_decimals = cache.book_base.decimals;
    let mut scanned: Vec<V2ScannedRow> = Vec::with_capacity(graph.raw_rows.len());
    for idx in 0..graph.raw_rows.len() {
        let row = &graph.raw_rows[idx];
        match row.role {
            V2Role::Ordinary => {
                let (mut prepared, errors) = validate_v2_ordinary_row_preflight(
                    row,
                    cache,
                    book_id,
                    opts,
                    base_decimals,
                    compat_mode,
                );
                if let Some(p) = prepared.as_mut() {
                    if let Some(key) = p.combo_key.as_deref() {
                        if let Some(name) = graph.combo_names.get(key) {
                            p.detail.combo_name = Some(name.clone());
                        }
                    }
                }
                scanned.push(V2ScannedRow {
                    line: row.line,
                    prepared,
                    errors,
                });
            }
            V2Role::RefundChild | V2Role::RefundDiff => {
                let parent = row.parent_idx.map(|i| &graph.raw_rows[i]);
                match validate_v2_refund_row(
                    row,
                    parent,
                    cache,
                    book_id,
                    opts,
                    base_decimals,
                    compat_mode,
                ) {
                    Ok(Ok(prepared)) => scanned.push(V2ScannedRow {
                        line: row.line,
                        prepared: Some(prepared),
                        errors: Vec::new(),
                    }),
                    Ok(Err(errors)) => scanned.push(V2ScannedRow {
                        line: row.line,
                        prepared: None,
                        errors,
                    }),
                    Err(err) => return Err(err),
                }
            }
        }
    }

    // 退款累计超父单金额（结构性；基于有效行）。
    {
        let parent_by_key: HashMap<&str, &PreparedV2Row> = scanned
            .iter()
            .filter_map(|r| r.prepared.as_ref())
            .filter(|r| r.role == V2Role::Ordinary)
            .map(|r| (r.row_key.as_str(), r))
            .collect();
        let mut child_abs_by_parent: HashMap<&str, i64> = HashMap::new();
        for row in scanned.iter().filter_map(|r| r.prepared.as_ref()) {
            if row.role != V2Role::RefundChild {
                continue;
            }
            let Some(parent_key) = row.parent_key.as_deref() else {
                continue;
            };
            let abs = row.detail.amount_cents.unsigned_abs();
            let Ok(abs) = i64::try_from(abs) else {
                return Err(structural(
                    prefix,
                    "v2_refund_over_amount",
                    "退款子单累计超过父单金额",
                ));
            };
            let entry = child_abs_by_parent.entry(parent_key).or_insert(0);
            *entry = entry.saturating_add(abs);
        }
        for (parent_key, total_abs) in child_abs_by_parent {
            if let Some(parent) = parent_by_key.get(parent_key) {
                if total_abs > parent.detail.amount_cents {
                    return Err(structural(
                        prefix,
                        "v2_refund_over_amount",
                        "退款子单累计超过父单金额",
                    ));
                }
            }
        }
    }

    // 引用组关系：退款组（父单+全部退款子单/差额）与组合组（全体成员），合法文件内互不重叠。
    let mut groups: Vec<V2GroupRelation> = Vec::new();
    for parent_idx in 0..graph.raw_rows.len() {
        if !graph.refund_parent_flags[parent_idx] {
            continue;
        }
        let parent = &graph.raw_rows[parent_idx];
        let mut lines = vec![parent.line];
        for row in &graph.raw_rows {
            if row.parent_idx == Some(parent_idx) {
                lines.push(row.line);
            }
        }
        lines.sort_unstable();
        lines.dedup();
        groups.push(V2GroupRelation {
            kind: "refund",
            lines,
            parent_line: parent.line,
        });
    }
    {
        use std::collections::BTreeMap;
        let mut combo_lines: BTreeMap<String, Vec<i64>> = BTreeMap::new();
        for row in &graph.raw_rows {
            if row.role == V2Role::Ordinary && !row.combo_key.is_empty() {
                combo_lines
                    .entry(row.combo_key.clone())
                    .or_default()
                    .push(row.line);
            }
        }
        for (_key, mut lines) in combo_lines {
            lines.sort_unstable();
            lines.dedup();
            groups.push(V2GroupRelation {
                kind: "combo",
                lines,
                parent_line: 0,
            });
        }
    }
    groups.sort_by_key(|g| (g.lines.first().copied().unwrap_or(i64::MAX), g.kind));
    Ok(V2Scan {
        rows: scanned,
        groups,
    })
}

fn is_refund_eligible_type_token(token: &str) -> bool {
    token == "支出" || token == "收入"
}

type RowErrors = Vec<(&'static str, &'static str)>;

fn validate_v2_ordinary_row(
    row: &RawV2Row,
    cache: &LookupCache,
    book_id: i64,
    opts: &TabularImportOptions,
    base_decimals: i64,
) -> Result<Result<PreparedV2Row, RowErrors>, StorageError> {
    let cells = &row.cells;
    let v1_prepared = match validate_row_collect_mode(&cells[..18], cache, book_id, opts, false) {
        Ok(p) => p,
        Err(mut errors) => {
            let first = if errors.is_empty() {
                ("internal_state", "行校验失败但缺少错误码")
            } else {
                errors.remove(0)
            };
            return Ok(Err(vec![first]));
        }
    };
    let PreparedRow {
        mut detail,
        currency_rate_e8,
        currency_rate_source,
        currency_rate_est,
        counterparty_member_id,
    } = v1_prepared;
    let mut errors: Vec<(&'static str, &'static str)> = Vec::new();
    let dtype = detail.detail_type;

    let loan_token = cell(cells, 23);
    if !loan_token.is_empty() {
        if dtype != detail_type::BORROW {
            errors.push(("v2_loan_role_invalid", "借贷方向仅允许借贷普通行填写"));
        } else if let Some(role) = loan_role_from_token(loan_token) {
            detail.loan_role = Some(role.to_string());
        } else {
            errors.push(("v2_loan_role_invalid", "借贷方向仅允许借入/收款/借出/还款"));
        }
    }

    let target_raw = cell(cells, 24);
    if !target_raw.is_empty() {
        if dtype != detail_type::TRANSFER && dtype != detail_type::BORROW {
            errors.push((
                "v2_target_amount_not_allowed",
                "对方金额仅允许转账/借贷普通行填写",
            ));
        } else {
            match parse_v2_amount_cents(target_raw, base_decimals, false) {
                Ok(cents) => detail.target_amount_cents = Some(cents),
                Err(code) => errors.push((code, "对方金额格式非法或超出范围")),
            }
        }
    }

    let due_raw = cell(cells, 25);
    if !due_raw.is_empty() {
        if dtype != detail_type::BORROW {
            errors.push(("v2_due_date_not_allowed", "到期还款日仅允许借贷普通行填写"));
        } else if let Some(ms) = parse_v2_full_datetime(due_raw, opts.utc_offset_ms) {
            detail.due_date_ms = Some(ms);
        } else {
            errors.push(("invalid_date", "到期还款日格式或公历时间非法"));
        }
    }

    let fee_token = cell(cells, 26);
    match fee_token {
        "" => detail.fee_included = false,
        "是" => detail.fee_included = true,
        _ => errors.push((
            "v2_fee_included_invalid",
            "手续费含金额仅允许留空或填「是」",
        )),
    }

    let is_reimburse_token = cell(cells, 28);
    match is_reimburse_token {
        "" => detail.is_reimburse = detail.bx_state != 0,
        "是" => detail.is_reimburse = true,
        "否" => detail.is_reimburse = false,
        _ => errors.push(("v2_is_reimburse_invalid", "是否报销仅允许留空、是或否")),
    }

    if !row.import_key.is_empty() {
        detail.import_row_key = Some(row.import_key.clone());
    }

    if !errors.is_empty() {
        return Ok(Err(errors));
    }
    let combo_key = if row.combo_key.is_empty() {
        None
    } else {
        Some(row.combo_key.clone())
    };
    Ok(Ok(PreparedV2Row {
        role: V2Role::Ordinary,
        row_key: row.row_key.clone(),
        parent_key: None,
        combo_key,
        detail,
        currency_rate_e8,
        currency_rate_source,
        currency_rate_est,
        counterparty_member_id,
    }))
}

#[allow(clippy::too_many_arguments)]
fn validate_v2_refund_row(
    row: &RawV2Row,
    parent: Option<&RawV2Row>,
    cache: &LookupCache,
    book_id: i64,
    opts: &TabularImportOptions,
    base_decimals: i64,
    compat_mode: bool,
) -> Result<Result<PreparedV2Row, RowErrors>, StorageError> {
    let cells = &row.cells;
    let prefix = opts.err_prefix;
    let mut errors: Vec<(&'static str, &'static str)> = Vec::new();

    let Some(parent) = parent else {
        return Err(structural(
            prefix,
            "v2_parent_key_invalid",
            "退款行父行键悬空",
        ));
    };
    let Some(dtype) = row.detail_type else {
        errors.push(("invalid_type", "类型值非法"));
        return Ok(Err(errors));
    };
    if !is_refund_eligible_type_token(&row.type_token) || row.type_token != parent.type_token {
        return Err(structural(
            prefix,
            "v2_refund_parent_mismatch",
            "退款行类型须为支出或收入且与父单一致",
        ));
    }

    let time_ms = match parse_strict_datetime_local(cell(cells, 1), opts.utc_offset_ms) {
        Some(ms) => Some(ms),
        None => {
            let compat_ms = if compat_mode {
                parse_date_only_local(cell(cells, 1), opts.utc_offset_ms)
            } else {
                None
            };
            if let Some(ms) = compat_ms {
                Some(ms)
            } else {
                errors.push(("invalid_date", "日期格式或公历日非法"));
                None
            }
        }
    };

    let signed = row.role == V2Role::RefundChild;
    let amount = match parse_v2_amount_cents(cell(cells, 4), base_decimals, signed) {
        Ok(cents) => {
            if signed {
                let sign_ok = (dtype == detail_type::EXPENSE && cents > 0)
                    || (dtype == detail_type::INCOME && cents < 0);
                if !sign_ok {
                    return Err(structural(
                        prefix,
                        "v2_refund_sign_invalid",
                        "退款子单金额符号与父单类型不符",
                    ));
                }
            }
            Some(cents)
        }
        Err(code) => {
            errors.push((code, "金额格式非法或超出范围"));
            None
        }
    };

    let account_id = if compat_mode && cell(cells, 5).trim().is_empty() {
        match cache.accounts.get(String::new().as_str()) {
            Some(NameLookup::Unique(id)) => Some(*id),
            _ => {
                errors.push(("__blank_account_required", "账户为空待确认"));
                None
            }
        }
    } else {
        match resolve_v2_account(cell(cells, 5), cache) {
            Ok(id) => Some(id),
            Err((code, reason)) => {
                errors.push((code, reason));
                None
            }
        }
    };

    let bx_state = match cell(cells, 7) {
        "" => 0,
        "待报销" => 1,
        "已报销" => 2,
        _ => {
            errors.push(("bx_invalid", "报销状态仅允许留空/待报销/已报销"));
            0
        }
    };

    let not_include = match cell(cells, 8) {
        "" => false,
        "是" => true,
        _ => {
            errors.push(("not_include_invalid", "不计收支仅允许留空或填「是」"));
            false
        }
    };
    let budget_exclude = match cell(cells, 9) {
        "" => false,
        "是" => true,
        _ => {
            errors.push(("budget_exclude_invalid", "不计预算仅允许留空或填「是」"));
            false
        }
    };

    let paid_raw = cell(cells, 10);
    if !paid_raw.is_empty() {
        if paid_raw == "未付" || paid_raw == "已付" {
            errors.push(("paid_state_not_allowed", "退款行收付状态必须留空"));
        } else {
            errors.push(("invalid_paid_state", "收付状态仅允许留空/未付/已付"));
        }
    }

    let forbidden_cols = [2usize, 3, 6, 11, 13, 14, 15, 16, 17];
    if forbidden_cols
        .iter()
        .any(|idx| !cell(cells, *idx).is_empty())
    {
        errors.push((
            "v2_refund_field_not_allowed",
            "退款行禁止填写分类/对方账户/借贷对方/币种快照/优惠/手续费",
        ));
    }

    let loan_token = cell(cells, 23);
    if !loan_token.is_empty() {
        errors.push(("v2_loan_role_invalid", "退款行借贷方向必须留空"));
    }
    let target_raw = cell(cells, 24);
    if !target_raw.is_empty() {
        errors.push(("v2_target_amount_not_allowed", "退款行对方金额必须留空"));
    }
    let due_raw = cell(cells, 25);
    if !due_raw.is_empty() {
        errors.push(("v2_due_date_not_allowed", "退款行到期还款日必须留空"));
    }
    let fee_token = cell(cells, 26);
    if !fee_token.is_empty() {
        errors.push(("v2_fee_included_invalid", "退款行手续费含金额必须留空"));
    }
    let is_reimburse_token = cell(cells, 28);
    if !is_reimburse_token.is_empty() {
        errors.push(("v2_is_reimburse_invalid", "退款行是否报销必须留空"));
    }

    let remark_raw = cell(cells, 12);
    if remark_raw.contains('\0') {
        errors.push(("remark_invalid", "备注包含非法空字符"));
    }

    if !errors.is_empty() {
        return Ok(Err(errors));
    }
    let Some(time_ms) = time_ms else {
        return Ok(Err(errors));
    };
    let Some(amount_cents) = amount else {
        return Ok(Err(errors));
    };
    let Some(account_id) = account_id else {
        return Ok(Err(errors));
    };
    let row_detail_type = if row.role == V2Role::RefundChild {
        detail_type::SYSTEM
    } else {
        dtype
    };
    let remark = if remark_raw.is_empty() {
        if row.role == V2Role::RefundDiff {
            Some("退款差额".to_string())
        } else {
            None
        }
    } else {
        Some(remark_raw.to_string())
    };
    let import_key = if row.import_key.is_empty() {
        None
    } else {
        Some(row.import_key.clone())
    };
    let detail = Detail {
        book_id,
        detail_type: row_detail_type,
        from_src: source::REFUND,
        time_ms,
        amount_cents,
        currency_id: crate::seed::RMB_ID,
        currency_amount_cents: None,
        currency_rate_x1000: 1000,
        group_id: None,
        category_id: None,
        account_id: Some(account_id),
        target_account_id: None,
        remark,
        bx_state,
        is_reimburse: bx_state != 0,
        not_include,
        budget_exclude,
        paid: None,
        is_pre: false,
        last_update_ms: opts.now_ms,
        import_row_key: import_key.clone(),
        ..Default::default()
    };
    Ok(Ok(PreparedV2Row {
        role: row.role,
        row_key: row.row_key.clone(),
        parent_key: Some(row.parent_key.clone()),
        combo_key: None,
        detail,
        currency_rate_e8: 100_000_000,
        currency_rate_source: "identity",
        currency_rate_est: false,
        counterparty_member_id: None,
    }))
}

fn resolve_v2_account(raw: &str, cache: &LookupCache) -> Result<i64, (&'static str, &'static str)> {
    if raw.is_empty() {
        return Err(("account_required", "账户不能为空"));
    }
    match cache.accounts.get(raw) {
        Some(NameLookup::Unique(id)) => Ok(*id),
        Some(NameLookup::Duplicate) => Err(("account_ambiguous", "账户在当前账本存在重名")),
        None => Err(("account_not_found", "账户不存在，请先在账本中创建")),
    }
}

/// v2 第二段：零错后单事务入库 + 余额重算 + 指纹。
pub fn apply_v2_commit(
    conn: &Connection,
    book_id: i64,
    prepared: PreparedV2Import,
    opts: &TabularImportOptions,
) -> Result<ImportReport, StorageError> {
    let total = prepared.total;
    if total == 0 {
        return Ok(ImportReport {
            total: 0,
            imported: 0,
            skipped: 0,
            batch_id: 0,
            issues: Vec::new(),
        });
    }
    if prepared.error_count > 0 {
        return Ok(prepared.rejected_report());
    }
    let tx = conn.unchecked_transaction()?;
    let report = apply_v2_commit_in_tx(&tx, book_id, prepared, opts, None)?;
    tx.commit()?;
    Ok(report)
}

/// 在调用方已开启的事务内应用 v2 预校验结果（不提交、不开启新事务）。
///
/// `img_jsons` 可选：与普通行（按文件顺序）一一对应时写入新明细的 `img_json`
/// （v2 图文包挂图用，退款行不挂图）；标准 CSV/XLSX 传 `None`。
pub(crate) fn apply_v2_commit_in_tx(
    conn: &Connection,
    book_id: i64,
    prepared: PreparedV2Import,
    opts: &TabularImportOptions,
    img_jsons: Option<&[Option<String>]>,
) -> Result<ImportReport, StorageError> {
    let total = prepared.total;
    conn.execute(
        "INSERT INTO import_batches(book_id, source, file_name, created_ms, total, imported, skipped, status, deleted)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, 0, 1, 0)",
        rusqlite::params![
            book_id,
            opts.source,
            opts.file_name,
            opts.now_ms,
            total,
            total
        ],
    )?;
    let batch_id = conn.last_insert_rowid();
    let d_repo = DetailRepo::new(conn);
    let m_repo = MemberRepo::new(conn);
    let mut affected_accounts: BTreeSet<i64> = BTreeSet::new();
    let fp_key = prepared.fingerprint_key;

    let (ordinary, refunds): (Vec<_>, Vec<_>) = prepared
        .rows
        .into_iter()
        .partition(|row| row.role == V2Role::Ordinary);

    let mut key_to_new_id: HashMap<String, i64> = HashMap::new();
    let mut combo_anchors: HashMap<String, i64> = HashMap::new();

    for (ordinary_index, mut row) in ordinary.into_iter().enumerate() {
        row.detail.import_batch_id = Some(batch_id);
        if let Some(jsons) = img_jsons {
            if let Some(Some(json)) = jsons.get(ordinary_index) {
                row.detail.img_json = Some(json.clone());
            }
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
                conn.execute("UPDATE details SET combo_group_id = ?1 WHERE id = ?1", [id])?;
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
        conn.execute(
            "UPDATE details SET refund_amount_cents = ?1 WHERE id = ?2",
            rusqlite::params![total_refund, parent_id],
        )?;
    }

    let a_repo = AccountRepo::new(conn);
    for acc_id in affected_accounts {
        a_repo.recalc_balance(acc_id)?;
    }
    ConfigRepo::new(conn).set(&fp_key, &batch_id.to_string())?;

    Ok(ImportReport {
        total,
        imported: total,
        skipped: 0,
        batch_id,
        issues: Vec::new(),
    })
}

/// v2 共用入库入口：先全单校验，零错后单事务写入。
pub fn commit_v2_rows(
    conn: &Connection,
    book_id: i64,
    source_bytes: &[u8],
    rows: Vec<(i64, Vec<String>)>,
    opts: &TabularImportOptions,
) -> Result<ImportReport, StorageError> {
    let prepared = prepare_v2_commit(conn, book_id, source_bytes, rows, opts)?;
    apply_v2_commit(conn, book_id, prepared, opts)
}
