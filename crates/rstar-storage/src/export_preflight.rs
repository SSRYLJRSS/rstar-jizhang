//! 导出前只读预检（ADR-0095 §7）：五类阻塞矩阵、v2 触发与警告聚合。
//!
//! 本模块不写 DB/config/文件；`csv`/`xlsx`/`photo_package` 导出在写任何文件前
//! 共用同一预检。阻塞通过 `EXPORT_ERR:<code>` 稳定前缀返回。

use std::collections::{HashMap, HashSet};

use rusqlite::Connection;

use rstar_core::currency::{MAX_CONVERT_AMOUNT_CENTS, MAX_RATE_X1000};
use rstar_core::{detail_type, source};

use crate::repo::detail::{Detail, DetailRepo};
use crate::seed;
use crate::tabular_import::{
    format_amount_by_decimals, format_datetime_local, validate_fx_snapshot,
};
use crate::tabular_v2::{
    is_valid_h1, loan_role_to_token, make_combo_key, make_combo_key_fallback, make_row_key,
    STANDARD_V2_COLUMN_COUNT,
};
use crate::StorageError;

/// 导出路径类型（仅决定格式/能力预检，不改变导出范围语义）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ExportScope {
    /// 标准 CSV 导出。
    Csv,
    /// 标准 XLSX 导出。
    Xlsx,
    /// 带图片图文包导出（当前仅支持 photo-package-v1）。
    PhotoPackage,
}

/// 预检问题项（按稳定码聚合；成功响应只含 warning）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ExportIssue {
    /// 稳定码。
    pub code: String,
    /// `"warning"` / `"blocking"`（成功响应只含 warning）。
    pub severity: String,
    /// 受影响行数/组数。
    pub count: i64,
    /// 脱敏短句/码映射，不含名称、备注、订单号、路径或原始行文本。
    pub reason: String,
}

/// 导出预检结果（成功路径）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ExportPreflight {
    /// `"v1"` 或 `"v2"`，与实际写出格式一致。
    pub format_version: String,
    /// 是否触发整文件 v2。
    pub needs_v2: bool,
    /// 触发原因稳定码（稳定顺序）。
    pub v2_reasons: Vec<String>,
    /// 无阻塞且可重导时为 true（有 warning 仍为 true）。
    pub reimportable: bool,
    /// 成功响应只含 warning 聚合项。
    pub issues: Vec<ExportIssue>,
    /// issues 是否因超过上限截断。
    pub issues_truncated: bool,
}

impl Default for ExportPreflight {
    fn default() -> Self {
        Self {
            format_version: "v1".to_string(),
            needs_v2: false,
            v2_reasons: Vec::new(),
            reimportable: true,
            issues: Vec::new(),
            issues_truncated: false,
        }
    }
}

/// 导出候选业务行（含预检/序列化所需名称与引用）。
#[derive(Debug, Clone)]
pub(crate) struct ExportRow {
    pub(crate) detail: Detail,
    pub(crate) group_name: String,
    pub(crate) category_name: String,
    pub(crate) account_name: String,
    pub(crate) target_name: String,
    pub(crate) member_id: Option<i64>,
    pub(crate) member_name: String,
    pub(crate) currency_code: String,
    pub(crate) currency_decimals: i64,
}

impl ExportRow {
    fn is_refund(&self) -> bool {
        self.detail.from_src == source::REFUND
    }
}

#[derive(Debug, Clone)]
struct RefInfo {
    book_id: i64,
    name: String,
    deleted: bool,
}

#[derive(Debug, Clone)]
struct GroupInfo {
    book_id: i64,
    detail_type: i32,
    name: String,
    deleted: bool,
}

#[derive(Debug, Clone)]
struct CategoryInfo {
    book_id: i64,
    group_id: i64,
    detail_type: i32,
    name: String,
    deleted: bool,
}

#[derive(Debug, Clone)]
struct CurrencyInfo {
    code: String,
    name: String,
    deleted: bool,
    enabled: bool,
    decimals: i64,
    decimals_unknown: bool,
}

struct RefMaps {
    accounts: HashMap<i64, RefInfo>,
    groups: HashMap<i64, GroupInfo>,
    categories: HashMap<i64, CategoryInfo>,
    members: HashMap<i64, RefInfo>,
    currencies: HashMap<i64, CurrencyInfo>,
}

fn load_ref_maps(conn: &Connection) -> Result<RefMaps, StorageError> {
    let mut accounts = HashMap::new();
    {
        let mut stmt = conn.prepare("SELECT id, book_id, name, deleted FROM accounts")?;
        let rows = stmt.query_map([], |r| {
            Ok((
                r.get::<_, i64>(0)?,
                RefInfo {
                    book_id: r.get(1)?,
                    name: r.get(2)?,
                    deleted: r.get::<_, i64>(3)? != 0,
                },
            ))
        })?;
        for row in rows {
            let (id, info) = row?;
            accounts.insert(id, info);
        }
    }
    let mut groups = HashMap::new();
    {
        let mut stmt =
            conn.prepare("SELECT id, book_id, detail_type, name, deleted FROM type_groups")?;
        let rows = stmt.query_map([], |r| {
            Ok((
                r.get::<_, i64>(0)?,
                GroupInfo {
                    book_id: r.get(1)?,
                    detail_type: r.get(2)?,
                    name: r.get(3)?,
                    deleted: r.get::<_, i64>(4)? != 0,
                },
            ))
        })?;
        for row in rows {
            let (id, info) = row?;
            groups.insert(id, info);
        }
    }
    let mut categories = HashMap::new();
    {
        let mut stmt = conn
            .prepare("SELECT id, book_id, group_id, detail_type, name, deleted FROM categories")?;
        let rows = stmt.query_map([], |r| {
            Ok((
                r.get::<_, i64>(0)?,
                CategoryInfo {
                    book_id: r.get(1)?,
                    group_id: r.get(2)?,
                    detail_type: r.get(3)?,
                    name: r.get(4)?,
                    deleted: r.get::<_, i64>(5)? != 0,
                },
            ))
        })?;
        for row in rows {
            let (id, info) = row?;
            categories.insert(id, info);
        }
    }
    let mut members = HashMap::new();
    {
        let mut stmt = conn.prepare("SELECT id, book_id, name, deleted FROM members")?;
        let rows = stmt.query_map([], |r| {
            Ok((
                r.get::<_, i64>(0)?,
                RefInfo {
                    book_id: r.get(1)?,
                    name: r.get(2)?,
                    deleted: r.get::<_, i64>(3)? != 0,
                },
            ))
        })?;
        for row in rows {
            let (id, info) = row?;
            members.insert(id, info);
        }
    }
    let mut currencies = HashMap::new();
    {
        let mut stmt = conn.prepare(
            "SELECT id, code, name, use, decimals, decimals_unknown, deleted FROM currencies",
        )?;
        let rows = stmt.query_map([], |r| {
            Ok((
                r.get::<_, i64>(0)?,
                CurrencyInfo {
                    code: r.get(1)?,
                    name: r.get(2)?,
                    enabled: r.get::<_, i64>(3)? != 0,
                    decimals: r.get(4)?,
                    decimals_unknown: r.get::<_, i64>(5)? != 0,
                    deleted: r.get::<_, i64>(6)? != 0,
                },
            ))
        })?;
        for row in rows {
            let (id, info) = row?;
            currencies.insert(id, info);
        }
    }
    Ok(RefMaps {
        accounts,
        groups,
        categories,
        members,
        currencies,
    })
}

pub(crate) fn book_currency_id(conn: &Connection, book_id: i64) -> Result<i64, StorageError> {
    use rusqlite::OptionalExtension;
    Ok(conn
        .query_row(
            "SELECT currency_id FROM books WHERE id = ?1",
            [book_id],
            |r| r.get(0),
        )
        .optional()?
        .unwrap_or(seed::RMB_ID))
}

pub(crate) fn book_base_info(
    conn: &Connection,
    book_id: i64,
) -> Result<(String, i64), StorageError> {
    let base_id = book_currency_id(conn, book_id)?;
    use rusqlite::OptionalExtension;
    let info: Option<(String, i64)> = conn
        .query_row(
            "SELECT code, decimals FROM currencies WHERE id = ?1",
            [base_id],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()?;
    let (code, decimals) = match info {
        Some((code, decimals)) if !code.trim().is_empty() => (code, decimals),
        _ => ("CNY".to_string(), 2),
    };
    Ok((code.trim().to_ascii_uppercase(), decimals))
}

pub(crate) fn query_all_live_export_rows(
    conn: &Connection,
    book_id: i64,
) -> Result<Vec<ExportRow>, StorageError> {
    let mut stmt = conn.prepare(
        "SELECT d.*,
                COALESCE(g.name, '') AS x_group_name,
                COALESCE(c.name, '') AS x_category_name,
                COALESCE(a.name, '') AS x_account_name,
                COALESCE(t.name, '') AS x_target_name,
                COALESCE(cur.code, '') AS x_currency_code,
                COALESCE(cur.decimals, 2) AS x_currency_decimals,
                COALESCE((SELECT m.name FROM detail_members dm
                          JOIN members m ON m.id = dm.member_id
                          WHERE dm.detail_id = d.id
                          ORDER BY dm.member_id LIMIT 1), '') AS x_member_name,
                (SELECT dm.member_id FROM detail_members dm
                 WHERE dm.detail_id = d.id
                 ORDER BY dm.member_id LIMIT 1) AS x_member_id
         FROM details d
         LEFT JOIN type_groups g ON g.id = d.group_id
         LEFT JOIN categories c ON c.id = d.category_id
         LEFT JOIN accounts a ON a.id = d.account_id
         LEFT JOIN accounts t ON t.id = d.target_account_id
         LEFT JOIN currencies cur ON cur.id = d.currency_id
         WHERE d.book_id = ?1 AND d.deleted = 0
         ORDER BY d.time_ms ASC, d.id ASC",
    )?;
    let rows = stmt.query_map([book_id], |row| {
        let detail = DetailRepo::map(row)?;
        Ok(ExportRow {
            detail,
            group_name: row.get("x_group_name")?,
            category_name: row.get("x_category_name")?,
            account_name: row.get("x_account_name")?,
            target_name: row.get("x_target_name")?,
            member_id: row.get("x_member_id")?,
            member_name: row.get("x_member_name")?,
            currency_code: row.get("x_currency_code")?,
            currency_decimals: row.get("x_currency_decimals")?,
        })
    })?;
    Ok(rows.collect::<Result<Vec<_>, _>>()?)
}

fn in_range(time_ms: i64, start_ms: i64, end_ms: i64) -> bool {
    let lower_ok = start_ms <= 0 || time_ms >= start_ms;
    let upper_ok = end_ms <= 0 || time_ms < end_ms;
    lower_ok && upper_ok
}

fn is_normal_export_row(row: &ExportRow) -> bool {
    !row.is_refund()
        && matches!(
            row.detail.detail_type,
            detail_type::EXPENSE
                | detail_type::INCOME
                | detail_type::TRANSFER
                | detail_type::BORROW
        )
}

fn infer_loan_role(category_name: &str) -> Option<&'static str> {
    match category_name.trim() {
        s if s == seed::BORROW_IN => Some("borrow_in"),
        s if s == seed::COLLECT => Some("collect"),
        s if s == seed::LEND_OUT => Some("lend_out"),
        s if s == seed::REPAY => Some("repay"),
        _ => None,
    }
}

fn account_ref_valid(info: Option<&RefInfo>, book_id: i64) -> bool {
    info.is_some_and(|i| !i.deleted && i.book_id == book_id && !i.name.trim().is_empty())
}

fn group_ref_valid(info: Option<&GroupInfo>, book_id: i64, dtype: i32) -> bool {
    info.is_some_and(|i| {
        !i.deleted && i.book_id == book_id && i.detail_type == dtype && !i.name.trim().is_empty()
    })
}

fn category_ref_valid(
    info: Option<&CategoryInfo>,
    book_id: i64,
    dtype: i32,
    group_id: Option<i64>,
) -> bool {
    info.is_some_and(|i| {
        !i.deleted
            && i.book_id == book_id
            && i.detail_type == dtype
            && Some(i.group_id) == group_id
            && !i.name.trim().is_empty()
    })
}

fn member_ref_valid(info: Option<&RefInfo>, book_id: i64) -> bool {
    account_ref_valid(info, book_id)
}

fn currency_ref_valid(info: Option<&CurrencyInfo>) -> bool {
    info.is_some_and(|c| {
        !c.deleted
            && c.enabled
            && !c.decimals_unknown
            && (c.decimals == 0 || c.decimals == 2)
            && !c.code.trim().is_empty()
            && !c.name.trim().is_empty()
    })
}

fn foreign_snapshot_valid(row: &ExportRow, currency: &CurrencyInfo, base_decimals: i64) -> bool {
    let Some(orig) = row.detail.currency_amount_cents else {
        return false;
    };
    if !(0..=MAX_CONVERT_AMOUNT_CENTS).contains(&orig) {
        return false;
    }
    let rate = row.detail.currency_rate_x1000;
    if rate <= 0 || rate > MAX_RATE_X1000 {
        return false;
    }
    // 导出文本必须能被导入严格还原为同一内部金额与汇率（无损写出）。
    let formatted_orig = format_amount_by_decimals(orig, currency.decimals);
    if crate::tabular_import::parse_strict_amount_cents(&formatted_orig, currency.decimals)
        != Some(orig)
    {
        return false;
    }
    if crate::tabular_import::parse_strict_rate_x1000(&rate.to_string()) != Some(rate) {
        return false;
    }
    validate_fx_snapshot(row.detail.amount_cents, orig, rate, base_decimals).is_ok()
}

fn refund_row_amount_sign_ok(dtype: i32, amount: i64) -> bool {
    match dtype {
        detail_type::EXPENSE => amount > 0,
        detail_type::INCOME => amount < 0,
        _ => false,
    }
}

struct Analysis {
    preflight: ExportPreflight,
    selected_rows: Vec<ExportRow>,
    amount_sum_cents: i64,
    blocking_codes: Vec<&'static str>,
}

/// 预检并返回选中导出行的内部实现。
pub(crate) fn prepare_export_selection(
    conn: &Connection,
    book_id: i64,
    start_ms: i64,
    end_ms: i64,
    scope: ExportScope,
) -> Result<(ExportPreflight, Vec<ExportRow>, i64), StorageError> {
    let analysis = analyze_export(conn, book_id, start_ms, end_ms, scope)?;
    if !analysis.blocking_codes.is_empty() {
        let message = analysis
            .blocking_codes
            .iter()
            .map(|code| format!("EXPORT_ERR:{code}"))
            .collect::<Vec<_>>()
            .join("; ");
        return Err(StorageError::Invalid(message));
    }
    Ok((
        analysis.preflight,
        analysis.selected_rows,
        analysis.amount_sum_cents,
    ))
}

/// 只读导出前预检入口（不写 DB/config/文件）。
pub fn export_preflight(
    conn: &Connection,
    book_id: i64,
    start_ms: i64,
    end_ms: i64,
    scope: ExportScope,
) -> Result<ExportPreflight, StorageError> {
    let (preflight, _, _) = prepare_export_selection(conn, book_id, start_ms, end_ms, scope)?;
    Ok(preflight)
}

fn analyze_export(
    conn: &Connection,
    book_id: i64,
    start_ms: i64,
    end_ms: i64,
    scope: ExportScope,
) -> Result<Analysis, StorageError> {
    let all_rows = query_all_live_export_rows(conn, book_id)?;
    let maps = load_ref_maps(conn)?;
    let base_id = book_currency_id(conn, book_id)?;
    let (_base_code, base_decimals) = book_base_info(conn, book_id)?;

    let by_id: HashMap<i64, &ExportRow> = all_rows.iter().map(|r| (r.detail.id, r)).collect();
    let normal_in_range_ids: HashSet<i64> = all_rows
        .iter()
        .filter(|r| is_normal_export_row(r) && in_range(r.detail.time_ms, start_ms, end_ms))
        .map(|r| r.detail.id)
        .collect();

    let refund_rows: Vec<&ExportRow> = all_rows.iter().filter(|r| r.is_refund()).collect();
    let mut refund_inconsistent = false;
    let mut out_of_scope_parents: HashSet<i64> = HashSet::new();
    let mut selected_refund_ids: HashSet<i64> = HashSet::new();
    let mut diff_count_by_parent: HashMap<i64, usize> = HashMap::new();
    let mut child_abs_by_parent: HashMap<i64, i64> = HashMap::new();
    let mut parent_ids_with_live_refund: HashSet<i64> = HashSet::new();

    // 先按父单聚合 live 退款行。
    for row in &refund_rows {
        if let Some(parent_id) = row.detail.refund_parent_id {
            parent_ids_with_live_refund.insert(parent_id);
            match row.detail.detail_type {
                detail_type::SYSTEM => {
                    let abs = row.detail.amount_cents.unsigned_abs();
                    if let Ok(abs) = i64::try_from(abs) {
                        let entry = child_abs_by_parent.entry(parent_id).or_insert(0);
                        *entry = entry.saturating_add(abs);
                    }
                }
                detail_type::EXPENSE | detail_type::INCOME => {
                    let entry = diff_count_by_parent.entry(parent_id).or_insert(0);
                    *entry += 1;
                }
                _ => {}
            }
        }
    }

    // 退款一致性校验与组范围判定。
    for row in &refund_rows {
        let in_scope_time = in_range(row.detail.time_ms, start_ms, end_ms);
        let parent_id = row.detail.refund_parent_id;
        let parent_selected = parent_id.is_some_and(|pid| normal_in_range_ids.contains(&pid));
        if !in_scope_time && !parent_selected {
            continue;
        }
        let Some(parent_id) = parent_id else {
            refund_inconsistent = true;
            continue;
        };
        let Some(parent) = by_id.get(&parent_id).copied() else {
            refund_inconsistent = true;
            continue;
        };
        if parent.is_refund()
            || parent.detail.from_src == source::REFUND
            || parent.detail.deleted
            || parent.detail.is_pre
            || !matches!(
                parent.detail.detail_type,
                detail_type::EXPENSE | detail_type::INCOME
            )
        {
            refund_inconsistent = true;
            continue;
        }
        let parent_dtype = parent.detail.detail_type;
        match row.detail.detail_type {
            detail_type::SYSTEM => {
                if !refund_row_amount_sign_ok(parent_dtype, row.detail.amount_cents) {
                    refund_inconsistent = true;
                }
            }
            dt if dt == parent_dtype => {
                if row.detail.amount_cents < 0 {
                    refund_inconsistent = true;
                }
            }
            _ => {
                refund_inconsistent = true;
            }
        }
        if parent_selected {
            selected_refund_ids.insert(row.detail.id);
        } else if in_scope_time {
            out_of_scope_parents.insert(parent_id);
        }
    }

    // 选中的退款父单核对累计与差额唯一性。
    for parent_id in &normal_in_range_ids {
        let Some(parent) = by_id.get(parent_id).copied() else {
            continue;
        };
        if parent.detail.from_src == source::REFUND {
            continue;
        }
        let has_refund_children = child_abs_by_parent.contains_key(parent_id)
            || diff_count_by_parent.contains_key(parent_id)
            || parent.detail.refund_amount_cents.unwrap_or(0) > 0
            || parent_ids_with_live_refund.contains(parent_id);
        if !has_refund_children {
            continue;
        }
        if !matches!(
            parent.detail.detail_type,
            detail_type::EXPENSE | detail_type::INCOME
        ) || parent.detail.is_pre
        {
            refund_inconsistent = true;
            continue;
        }
        let sum = child_abs_by_parent.get(parent_id).copied().unwrap_or(0);
        if parent.detail.refund_amount_cents.unwrap_or(0) != sum {
            refund_inconsistent = true;
        }
        if sum > parent.detail.amount_cents {
            refund_inconsistent = true;
        }
        if diff_count_by_parent.get(parent_id).copied().unwrap_or(0) > 1 {
            refund_inconsistent = true;
        }
    }

    // 选中行：范围内普通行 + 范围内父单的全部 live 退款子单/差额行。
    let mut selected_rows: Vec<ExportRow> = Vec::new();
    let mut amount_sum_cents = 0i64;
    for row in &all_rows {
        if is_normal_export_row(row) {
            if in_range(row.detail.time_ms, start_ms, end_ms) {
                amount_sum_cents = amount_sum_cents.saturating_add(row.detail.amount_cents);
                selected_rows.push(row.clone());
            }
        } else if row.is_refund() && selected_refund_ids.contains(&row.detail.id) {
            selected_rows.push(row.clone());
        }
    }
    selected_rows.sort_by_key(|r| (r.detail.time_ms, r.detail.id));

    let combo_anchor_ids: HashSet<i64> = all_rows
        .iter()
        .filter_map(|r| r.detail.combo_group_id)
        .collect();

    let mut ref_deleted_count = 0i64;
    let mut currency_unusable_count = 0i64;
    let mut currency_snapshot_missing_count = 0i64;
    let mut group_missing_count = 0i64;
    let mut loan_role_unresolved_count = 0i64;
    let mut refund_combo_overlap_count = 0i64;
    let mut transfer_category_ignored_count = 0i64;
    let mut category_missing_count = 0i64;
    let mut import_key_plaintext_omitted_count = 0i64;
    let mut loan_role_trigger_count = 0i64;

    let mut trigger_refund = false;
    let mut trigger_refund_diff = false;
    let mut trigger_loan_role = false;
    let mut trigger_target_amount = false;
    let mut trigger_combo = false;
    let mut trigger_due_date = false;
    let mut trigger_fee_included = false;
    let mut trigger_import_key = false;
    let mut trigger_is_reimburse = false;

    for row in &selected_rows {
        let d = &row.detail;
        let is_refund = row.is_refund();
        let dtype = d.detail_type;

        // 1) 引用（账户必填；退款行只校验账户，其余字段导出留空）。
        let account_ok =
            account_ref_valid(d.account_id.and_then(|id| maps.accounts.get(&id)), book_id)
                && d.account_id.is_some()
                && !row.account_name.trim().is_empty();
        if !account_ok {
            ref_deleted_count += 1;
        }

        if is_refund {
            // 退款行由父单关系/符号等一致性校验负责；账户以外引用不写出。
            if dtype == detail_type::SYSTEM {
                trigger_refund = true;
            } else if matches!(dtype, detail_type::EXPENSE | detail_type::INCOME) {
                trigger_refund_diff = true;
            }
        } else {
            // 2) 币种与快照。
            if d.currency_id != 0 && d.currency_id != base_id {
                let cur_info = maps.currencies.get(&d.currency_id);
                if !currency_ref_valid(cur_info) {
                    currency_unusable_count += 1;
                } else if let Some(cur_info) = cur_info {
                    if !foreign_snapshot_valid(row, cur_info, base_decimals) {
                        currency_snapshot_missing_count += 1;
                    }
                }
            }

            // 3) 引用与分类/组合。
            if dtype == detail_type::TRANSFER {
                if d.group_id.is_some() || d.category_id.is_some() {
                    transfer_category_ignored_count += 1;
                }
                let target_ok = d.target_account_id.is_some()
                    && account_ref_valid(
                        d.target_account_id.and_then(|id| maps.accounts.get(&id)),
                        book_id,
                    )
                    && !row.target_name.trim().is_empty();
                if !target_ok {
                    ref_deleted_count += 1;
                }
            } else {
                let group_valid = d.group_id.is_some_and(|gid| {
                    group_ref_valid(maps.groups.get(&gid), book_id, dtype)
                        && !row.group_name.trim().is_empty()
                });
                if d.group_id.is_none() {
                    group_missing_count += 1;
                } else if !group_valid {
                    ref_deleted_count += 1;
                }
                if let Some(cid) = d.category_id {
                    let cat_valid =
                        category_ref_valid(maps.categories.get(&cid), book_id, dtype, d.group_id)
                            && !row.category_name.trim().is_empty();
                    if !cat_valid {
                        ref_deleted_count += 1;
                    }
                } else if group_valid {
                    category_missing_count += 1;
                }
                if dtype == detail_type::BORROW {
                    if let Some(mid) = row.member_id {
                        let member_ok = member_ref_valid(maps.members.get(&mid), book_id)
                            && !row.member_name.trim().is_empty();
                        if !member_ok {
                            ref_deleted_count += 1;
                        }
                    }
                    if let Some(target_id) = d.target_account_id {
                        let target_ok = account_ref_valid(maps.accounts.get(&target_id), book_id)
                            && !row.target_name.trim().is_empty();
                        if !target_ok {
                            ref_deleted_count += 1;
                        }
                    }
                }
            }

            // 4) 借贷方向。
            if dtype == detail_type::BORROW {
                let inferred = infer_loan_role(&row.category_name);
                match d.loan_role.as_deref() {
                    Some(role) => {
                        if loan_role_to_token(role).is_none() {
                            loan_role_unresolved_count += 1;
                        } else if inferred != Some(role) {
                            loan_role_trigger_count += 1;
                            trigger_loan_role = true;
                        }
                    }
                    None => {
                        if inferred.is_none() {
                            loan_role_unresolved_count += 1;
                        }
                    }
                }
            }

            // 5) 新字段触发。
            if d.target_amount_cents.is_some()
                && (dtype == detail_type::TRANSFER || dtype == detail_type::BORROW)
            {
                trigger_target_amount = true;
            }
            if d.combo_group_id.is_some()
                || d.combo_name
                    .as_deref()
                    .is_some_and(|s| !s.trim().is_empty())
            {
                trigger_combo = true;
            }
            if d.due_date_ms.is_some() {
                trigger_due_date = true;
            }
            if d.fee_included {
                trigger_fee_included = true;
            }
            let exported_bx_state =
                if dtype == detail_type::TRANSFER || dtype == detail_type::BORROW {
                    0
                } else {
                    d.bx_state
                };
            if d.is_reimburse != (exported_bx_state != 0)
                || ((dtype == detail_type::TRANSFER || dtype == detail_type::BORROW)
                    && d.bx_state != 0)
            {
                trigger_is_reimburse = true;
            }
        }

        // 旧明文导入键不导出且告警；规范 h1 触发 v2（普通/退款行统一处理）。
        if let Some(key) = d.import_row_key.as_deref() {
            if !key.is_empty() {
                if is_valid_h1(key) {
                    trigger_import_key = true;
                } else {
                    import_key_plaintext_omitted_count += 1;
                }
            }
        }

        // 退款父单 refund_amount > 0 也触发 v2。
        if !is_refund
            && matches!(dtype, detail_type::EXPENSE | detail_type::INCOME)
            && d.refund_amount_cents.unwrap_or(0) > 0
        {
            trigger_refund = true;
        }

        // 组合与退款重叠（即使退款金额一致也拦截）。
        let combo_member = d.combo_group_id.is_some()
            || d.combo_name
                .as_deref()
                .is_some_and(|s| !s.trim().is_empty())
            || combo_anchor_ids.contains(&d.id);
        let refund_linked = if is_refund {
            true
        } else {
            d.refund_amount_cents.unwrap_or(0) > 0 || parent_ids_with_live_refund.contains(&d.id)
        };
        if combo_member && refund_linked {
            refund_combo_overlap_count += 1;
        }
    }

    let mut v2_reasons: Vec<String> = Vec::new();
    if trigger_refund {
        v2_reasons.push("v2_trigger_refund".to_string());
    }
    if trigger_refund_diff {
        v2_reasons.push("v2_trigger_refund_diff".to_string());
    }
    if trigger_loan_role {
        v2_reasons.push("v2_trigger_loan_role".to_string());
    }
    if trigger_target_amount {
        v2_reasons.push("v2_trigger_target_amount".to_string());
    }
    if trigger_combo {
        v2_reasons.push("v2_trigger_combo".to_string());
    }
    if trigger_due_date {
        v2_reasons.push("v2_trigger_due_date".to_string());
    }
    if trigger_fee_included {
        v2_reasons.push("v2_trigger_fee_included".to_string());
    }
    if trigger_import_key {
        v2_reasons.push("v2_trigger_import_key".to_string());
    }
    if trigger_is_reimburse {
        v2_reasons.push("v2_trigger_is_reimburse".to_string());
    }
    let needs_v2 = !v2_reasons.is_empty();

    let mut blocking_codes: Vec<&'static str> = Vec::new();
    if ref_deleted_count > 0 {
        blocking_codes.push("export_ref_deleted");
    }
    if currency_unusable_count > 0 {
        blocking_codes.push("export_currency_unusable");
    }
    if currency_snapshot_missing_count > 0 {
        blocking_codes.push("export_currency_snapshot_missing");
    }
    if group_missing_count > 0 {
        blocking_codes.push("export_group_missing");
    }
    if loan_role_unresolved_count > 0 {
        blocking_codes.push("export_loan_role_unresolved");
    }
    if refund_inconsistent {
        blocking_codes.push("export_refund_inconsistent");
    }
    if refund_combo_overlap_count > 0 {
        blocking_codes.push("export_refund_combo_overlap");
    }
    if scope == ExportScope::PhotoPackage && needs_v2 {
        blocking_codes.push("export_photo_package_v2_required");
    }

    let mut issues: Vec<ExportIssue> = Vec::new();
    let mut push_warning = |code: &str, count: i64| {
        if count > 0 {
            issues.push(ExportIssue {
                code: code.to_string(),
                severity: "warning".to_string(),
                count,
                reason: code.to_string(),
            });
        }
    };
    push_warning(
        "export_transfer_category_ignored",
        transfer_category_ignored_count,
    );
    push_warning("export_category_missing", category_missing_count);
    push_warning(
        "export_import_key_plaintext_omitted",
        import_key_plaintext_omitted_count,
    );
    push_warning(
        "export_refund_group_out_of_scope",
        i64::try_from(out_of_scope_parents.len()).unwrap_or(i64::MAX),
    );
    push_warning("v2_trigger_loan_role", loan_role_trigger_count);

    let preflight = ExportPreflight {
        format_version: if needs_v2 { "v2" } else { "v1" }.to_string(),
        needs_v2,
        v2_reasons,
        reimportable: true,
        issues,
        issues_truncated: false,
    };
    Ok(Analysis {
        preflight,
        selected_rows,
        amount_sum_cents,
        blocking_codes,
    })
}

/// 把选中行序列化为 v2 29 列（CSV/XLSX 共用）。
pub(crate) fn build_v2_cells(
    conn: &Connection,
    book_id: i64,
    utc_offset_ms: i64,
    rows: &[ExportRow],
) -> Result<Vec<[String; STANDARD_V2_COLUMN_COUNT]>, StorageError> {
    let base_id = book_currency_id(conn, book_id)?;
    let (base_code, base_decimals) = book_base_info(conn, book_id)?;
    let by_id: HashMap<i64, &ExportRow> = rows.iter().map(|r| (r.detail.id, r)).collect();
    let mut out = Vec::with_capacity(rows.len());
    for row in rows {
        let d = &row.detail;
        let is_refund = row.is_refund();
        let role = if !is_refund {
            "普通"
        } else if d.detail_type == detail_type::SYSTEM {
            "退款子单"
        } else {
            "退款差额"
        };
        let parent = if is_refund {
            let parent_id = d
                .refund_parent_id
                .ok_or_else(|| StorageError::Invalid("退款行缺少父单，无法导出 v2".into()))?;
            Some(by_id.get(&parent_id).copied().ok_or_else(|| {
                StorageError::Invalid("退款行父单不在导出范围，无法导出 v2".into())
            })?)
        } else {
            None
        };
        let dtype_for_token = if let Some(parent) = parent {
            parent.detail.detail_type
        } else {
            d.detail_type
        };
        let type_token = if is_refund {
            match dtype_for_token {
                detail_type::EXPENSE => "支出",
                detail_type::INCOME => "收入",
                _ => "支出",
            }
        } else {
            match (d.detail_type, d.is_pre) {
                (detail_type::EXPENSE, false) => "支出",
                (detail_type::EXPENSE, true) => "应付款",
                (detail_type::INCOME, false) => "收入",
                (detail_type::INCOME, true) => "应收款",
                (detail_type::TRANSFER, _) => "转账",
                _ => "借贷",
            }
        };

        let mut cells: [String; STANDARD_V2_COLUMN_COUNT] = std::array::from_fn(|_| String::new());
        cells[0] = type_token.to_string();
        cells[1] = format_datetime_local(d.time_ms, utc_offset_ms);
        if !is_refund && d.detail_type != detail_type::TRANSFER {
            cells[2] = row.group_name.clone();
            cells[3] = row.category_name.clone();
        }
        cells[4] = format_amount_by_decimals(d.amount_cents, base_decimals);
        cells[5] = row.account_name.clone();
        if !is_refund && matches!(d.detail_type, detail_type::TRANSFER | detail_type::BORROW) {
            cells[6] = row.target_name.clone();
        }
        if is_refund || !matches!(d.detail_type, detail_type::TRANSFER | detail_type::BORROW) {
            cells[7] = match d.bx_state {
                1 => "待报销",
                2 => "已报销",
                _ => "",
            }
            .to_string();
        }
        if d.not_include {
            cells[8] = "是".to_string();
        }
        if d.budget_exclude {
            cells[9] = "是".to_string();
        }
        if !is_refund && d.is_pre {
            cells[10] = if d.paid == Some(false) {
                "未付"
            } else {
                "已付"
            }
            .to_string();
        }
        if !is_refund && d.detail_type == detail_type::BORROW {
            cells[11] = row.member_name.clone();
        }
        cells[12] = d.remark.clone().unwrap_or_default();

        if !is_refund {
            let is_foreign =
                d.currency_id != 0 && d.currency_id != base_id && d.currency_amount_cents.is_some();
            if is_foreign {
                cells[13] = row.currency_code.trim().to_ascii_uppercase();
                let orig = d.currency_amount_cents.unwrap_or(0);
                cells[16] = format_amount_by_decimals(orig, row.currency_decimals);
                cells[17] = d.currency_rate_x1000.to_string();
            } else {
                cells[13] = base_code.clone();
            }
            if !d.is_pre
                && matches!(d.detail_type, detail_type::EXPENSE | detail_type::INCOME)
                && d.preferential_cents > 0
            {
                cells[14] = format_amount_by_decimals(d.preferential_cents, base_decimals);
            }
            if !d.is_pre
                && matches!(d.detail_type, detail_type::EXPENSE | detail_type::TRANSFER)
                && d.fee_cents > 0
            {
                cells[15] = format_amount_by_decimals(d.fee_cents, base_decimals);
            }
        }

        cells[18] = role.to_string();
        cells[19] = make_row_key(book_id, d.id);
        if let Some(parent) = parent {
            cells[20] = make_row_key(book_id, parent.detail.id);
        } else if !is_refund {
            cells[20].clear();
        }
        if !is_refund {
            if let Some(gid) = d.combo_group_id {
                cells[21] = make_combo_key(book_id, gid);
            } else if d
                .combo_name
                .as_deref()
                .is_some_and(|s| !s.trim().is_empty())
            {
                cells[21] = make_combo_key_fallback(book_id, d.id);
            }
            if let Some(name) = d.combo_name.as_deref() {
                if !name.trim().is_empty() {
                    cells[22] = name.to_string();
                }
            }
            if d.detail_type == detail_type::BORROW {
                if let Some(role) = d.loan_role.as_deref() {
                    cells[23] = loan_role_to_token(role).unwrap_or("").to_string();
                }
                if let Some(cents) = d.target_amount_cents {
                    cells[24] = format_amount_by_decimals(cents, base_decimals);
                }
                if let Some(due) = d.due_date_ms {
                    cells[25] = format_datetime_local(due, utc_offset_ms);
                }
            } else if d.detail_type == detail_type::TRANSFER {
                if let Some(cents) = d.target_amount_cents {
                    cells[24] = format_amount_by_decimals(cents, base_decimals);
                }
            }
            if d.fee_included {
                cells[26] = "是".to_string();
            }
        }
        if let Some(key) = d.import_row_key.as_deref() {
            if is_valid_h1(key) {
                cells[27] = key.to_string();
            }
        }
        if !is_refund {
            cells[28] = if d.is_reimburse { "是" } else { "否" }.to_string();
        }
        out.push(cells);
    }
    Ok(out)
}
