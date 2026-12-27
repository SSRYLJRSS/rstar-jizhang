//! 标准 18 列单表 CSV/XLSX 统一导入引擎与导出行构造（ADR-0088 / standard-ledger-v1）。
//!
//! 本模块是 CSV 与 XLSX 唯一的校验与入库通道：
//! - 表头精确匹配 18 列（旧格式一律拒绝并指引使用 Conversion Skill）；
//! - 先完整校验全部数据行，任一行有错即整文件拒绝、零写入数据库；
//! - 缺失或重名的账户/大类/小类/借贷对方一律报行级错误，绝不自动创建；
//! - 全部通过后单事务写入（`from_src = 4`）、记 `import_batches`、写重复指纹并重算余额；
//! - 金额与汇率全程使用精确整数（`i64` / `i128` checked），严禁浮点。

use std::collections::{BTreeSet, HashMap};

use rusqlite::{Connection, OptionalExtension};
use sha2::{Digest, Sha256};

use rstar_core::currency::{
    round_div_half_up, MAX_CONVERT_AMOUNT_CENTS, MAX_RATE_E8, MAX_RATE_X1000,
};
use rstar_core::{detail_type, source};

use crate::repo::account::AccountRepo;
use crate::repo::config::ConfigRepo;
use crate::repo::currency::Currency;
use crate::repo::detail::{Detail, DetailRepo};
use crate::repo::member::MemberRepo;
use crate::seed;
use crate::timeutil::{civil_from_days, days_from_civil, days_in_month, DAY_MS};
use crate::StorageError;

/// 解析后的表格数据：`(表头, Vec<(行号, 单元格列表)>)`。
pub type ParsedTable = (Vec<String>, Vec<(i64, Vec<String>)>);

/// 标准单表列数。
pub const STANDARD_COLUMN_COUNT: usize = 18;

/// 标准 18 列表头（冻结自 `docs/import/standard-ledger-v1.md`）。
pub const STANDARD_HEADERS: [&str; STANDARD_COLUMN_COUNT] = [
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
];

/// 标准 CSV 表头行。
pub const STANDARD_HEADER_LINE: &str =
    "类型,日期,大类,小类,金额,账户,对方账户,报销,不计收支,不计预算,收付状态,借贷对方,备注,币种,优惠,手续费,原币金额,汇率x1000";

/// 单表最大数据行数（不含表头）。
pub const MAX_DATA_ROWS: usize = 50_000;

/// 报告中最多保留的行级错误详情数。
pub const MAX_ISSUES: usize = 200;

/// 标准导入历史外币快照 `currency_rate_source` 标记（ADR-0088）。
pub const RATE_SOURCE_TABULAR_V1: &str = "tabular_v1";

/// 错误码前缀：CSV 导入错误。
pub const ERR_PREFIX_CSV: &str = "CSV_ERR:";
/// 错误码前缀：XLSX 导入错误。
pub const ERR_PREFIX_XLSX: &str = "XLSX_ERR:";

/// 重复指纹键前缀（仅绑定 `book_id` + 源文件字节 SHA-256）。
const FP_PREFIX: &str = "import_fp:";

const HOUR_MS: i64 = 3_600_000;
const MIN_MS: i64 = 60_000;
const SEC_MS: i64 = 1_000;

/// 单行校验问题（复用现有 bridge `CsvRowIssueDto` 结构）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RowIssue {
    /// 源文件中的行号（1-based，含表头行）。
    pub line: i64,
    /// 稳定错误码。
    pub code: String,
    /// 简短原因说明（不含敏感备注/完整路径）。
    pub reason: String,
}

/// 统一导入报告（字段 100% 对齐现有 `ImportReportDto`）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ImportReport {
    /// 数据区总行数。
    pub total: i64,
    /// 成功入库笔数（全单拒绝时为 0）。
    pub imported: i64,
    /// 拒绝/失败行数（成功时为 0）。
    pub skipped: i64,
    /// `import_batches.id`（全单拒绝时为 0）。
    pub batch_id: i64,
    /// 行级错误明细（最多 200 条）。
    pub issues: Vec<RowIssue>,
}

/// 标准导入选项。
#[derive(Debug, Clone)]
pub struct TabularImportOptions {
    /// 批次来源（`"csv"` 或 `"xlsx"`）。
    pub source: &'static str,
    /// 错误码前缀（`"CSV_ERR:"` 或 `"XLSX_ERR:"`）。
    pub err_prefix: &'static str,
    /// 源文件名（仅 basename）。
    pub file_name: String,
    /// 调用方本地时区相对 UTC 的偏移毫秒数。
    pub utc_offset_ms: i64,
    /// 当前 UTC 毫秒时间戳。
    pub now_ms: i64,
    /// 是否显式允许重复导入同指纹文件。
    pub allow_duplicate: bool,
}

/// 校验表头是否为精确 18 列标准表头。
pub fn validate_header(header: &[String], err_prefix: &str) -> Result<(), StorageError> {
    if header.len() != STANDARD_COLUMN_COUNT {
        return Err(StorageError::Invalid(format!(
            "{err_prefix}invalid_header: 表头列数为 {}，须为 18 列标准单表；旧导出请先使用 Conversion Skill 转换",
            header.len()
        )));
    }
    for (idx, (got, expected)) in header.iter().zip(STANDARD_HEADERS.iter()).enumerate() {
        if got.trim() != *expected {
            return Err(StorageError::Invalid(format!(
                "{err_prefix}invalid_header: 第 {} 列名不匹配（预期标准表头）；旧导出请先使用 Conversion Skill 转换",
                idx + 1
            )));
        }
    }
    Ok(())
}

/// 判断一行单元格是否完全为空（所有列 trim 后为空）。
pub fn is_blank_row(row: &[String]) -> bool {
    row.iter().all(|c| c.trim().is_empty())
}

/// 解析标准类型 token → `(detail_type, is_pre)`。
pub fn parse_type_token(raw: &str) -> Option<(i32, bool)> {
    match raw.trim() {
        "支出" => Some((detail_type::EXPENSE, false)),
        "应付款" => Some((detail_type::EXPENSE, true)),
        "收入" => Some((detail_type::INCOME, false)),
        "应收款" => Some((detail_type::INCOME, true)),
        "转账" => Some((detail_type::TRANSFER, false)),
        "借贷" => Some((detail_type::BORROW, false)),
        _ => None,
    }
}

/// 严格解析仅日期 `YYYY-MM-DD` 为调用方本地当日 `00:00:00`（统一包 `kind=import` 容错专用）。
pub fn parse_date_only_local(raw: &str, utc_offset_ms: i64) -> Option<i64> {
    let s = raw.trim();
    let bytes = s.as_bytes();
    if bytes.len() != 10 || bytes[4] != b'-' || bytes[7] != b'-' {
        return None;
    }
    if !bytes[..4].iter().all(u8::is_ascii_digit)
        || !bytes[5..7].iter().all(u8::is_ascii_digit)
        || !bytes[8..10].iter().all(u8::is_ascii_digit)
    {
        return None;
    }
    let normalized = format!("{s} 00:00:00");
    parse_strict_datetime_local(&normalized, utc_offset_ms)
}

/// 判断日期字段是否为合法仅日期 `YYYY-MM-DD`（供统一包容错计数提示）。
pub fn is_valid_date_only_local(raw: &str, utc_offset_ms: i64) -> bool {
    parse_date_only_local(raw, utc_offset_ms).is_some()
}

/// 严格解析本地日期时间 `YYYY-MM-DD HH:MM(:SS)`（仅 ASCII 数字，拒绝 `/` 与时区后缀）。
pub fn parse_strict_datetime_local(raw: &str, utc_offset_ms: i64) -> Option<i64> {
    let s = raw.trim();
    let bytes = s.as_bytes();
    let (year_b, month_b, day_b, hour_b, min_b, sec_b) = match bytes.len() {
        16 => {
            if bytes[4] != b'-' || bytes[7] != b'-' || bytes[10] != b' ' || bytes[13] != b':' {
                return None;
            }
            (
                &bytes[0..4],
                &bytes[5..7],
                &bytes[8..10],
                &bytes[11..13],
                &bytes[14..16],
                None,
            )
        }
        19 => {
            if bytes[4] != b'-'
                || bytes[7] != b'-'
                || bytes[10] != b' '
                || bytes[13] != b':'
                || bytes[16] != b':'
            {
                return None;
            }
            (
                &bytes[0..4],
                &bytes[5..7],
                &bytes[8..10],
                &bytes[11..13],
                &bytes[14..16],
                Some(&bytes[17..19]),
            )
        }
        _ => return None,
    };
    let parse_u = |b: &[u8]| -> Option<u32> {
        if !b.iter().all(u8::is_ascii_digit) {
            return None;
        }
        std::str::from_utf8(b).ok()?.parse().ok()
    };
    let y = parse_u(year_b)? as i32;
    let m = parse_u(month_b)?;
    let d = parse_u(day_b)?;
    let h = parse_u(hour_b)? as i64;
    let mi = parse_u(min_b)? as i64;
    let sec = match sec_b {
        Some(sb) => parse_u(sb)? as i64,
        None => 0,
    };
    if !(1..=12).contains(&m) || d < 1 || d > days_in_month(y, m) {
        return None;
    }
    if !(0..=23).contains(&h) || !(0..=59).contains(&mi) || !(0..=59).contains(&sec) {
        return None;
    }
    let day_ms = days_from_civil(y, m, d).checked_mul(DAY_MS)?;
    let time_ms = h
        .checked_mul(HOUR_MS)?
        .checked_add(mi.checked_mul(MIN_MS)?)?
        .checked_add(sec.checked_mul(SEC_MS)?)?;
    day_ms.checked_add(time_ms)?.checked_sub(utc_offset_ms)
}

/// 严格解析非负定点金额为内部 `i64` 分（统一 ×100 主单位；0 位币种禁小数点）。
pub fn parse_strict_amount_cents(raw: &str, decimals: i64) -> Option<i64> {
    if decimals != 0 && decimals != 2 {
        return None;
    }
    let s = raw.trim();
    if s.is_empty() {
        return None;
    }
    let (int_part, frac_part) = match s.split_once('.') {
        Some((i, f)) => {
            if decimals == 0 {
                return None;
            }
            (i, Some(f))
        }
        None => (s, None),
    };
    if int_part.is_empty() || !int_part.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    let whole: i64 = int_part.parse().ok()?;
    let frac: i64 = match frac_part {
        None => 0,
        Some(f) => {
            if f.is_empty() || f.len() > 2 || !f.bytes().all(|b| b.is_ascii_digit()) {
                return None;
            }
            match f.len() {
                1 => f.parse::<i64>().ok()?.checked_mul(10)?,
                _ => f.parse::<i64>().ok()?,
            }
        }
    };
    let cents = whole.checked_mul(100)?.checked_add(frac)?;
    if !(0..=MAX_CONVERT_AMOUNT_CENTS).contains(&cents) {
        return None;
    }
    Some(cents)
}

/// 严格解析 `rate_x1000`（纯 ASCII 非负整数，`0..=MAX_RATE_X1000`）。
pub fn parse_strict_rate_x1000(raw: &str) -> Option<i64> {
    let s = raw.trim();
    if s.is_empty() || !s.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    let v: i64 = s.parse().ok()?;
    if !(0..=MAX_RATE_X1000).contains(&v) {
        return None;
    }
    Some(v)
}

/// UTC 毫秒 → 本地 `YYYY-MM-DD HH:MM:SS`。
pub fn format_datetime_local(ms: i64, offset_ms: i64) -> String {
    let local = ms.saturating_add(offset_ms);
    let days = local.div_euclid(DAY_MS);
    let rem = local.rem_euclid(DAY_MS);
    let (y, m, d) = civil_from_days(days);
    let hour = rem / HOUR_MS;
    let minute = (rem % HOUR_MS) / MIN_MS;
    let sec = (rem % MIN_MS) / SEC_MS;
    format!("{y:04}-{m:02}-{d:02} {hour:02}:{minute:02}:{sec:02}")
}

/// 按币种小数位把内部 `i64` 分（×100）格式化为导出文本。
pub fn format_amount_by_decimals(cents: i64, decimals: i64) -> String {
    let sign = if cents < 0 { "-" } else { "" };
    let abs = cents.unsigned_abs();
    if decimals == 0 {
        format!("{sign}{}", abs / 100)
    } else {
        format!("{sign}{}.{:02}", abs / 100, abs % 100)
    }
}

/// 计算字节流 SHA-256 hex 字符串。
pub fn sha256_hex(bytes: &[u8]) -> String {
    let digest = Sha256::digest(bytes);
    let mut out = String::with_capacity(64);
    for b in digest {
        use std::fmt::Write;
        let _ = write!(&mut out, "{b:02x}");
    }
    out
}

/// 重复指纹配置键。
pub fn fingerprint_key(book_id: i64, sha256: &str) -> String {
    format!("{FP_PREFIX}{book_id}:{sha256}")
}

#[derive(Debug, Clone)]
pub(crate) enum NameLookup<T> {
    Unique(T),
    Duplicate,
}

#[derive(Clone)]
pub(crate) struct LookupCache {
    pub(crate) book_base: Currency,
    pub(crate) accounts: HashMap<String, NameLookup<i64>>,
    pub(crate) groups: HashMap<(i32, String), NameLookup<i64>>,
    pub(crate) categories: HashMap<(i64, String), NameLookup<i64>>,
    pub(crate) members: HashMap<String, NameLookup<i64>>,
    pub(crate) currencies_by_code: HashMap<String, NameLookup<Currency>>,
    pub(crate) currencies_by_name: HashMap<String, NameLookup<Currency>>,
}

fn insert_unique<K: Eq + std::hash::Hash, V>(map: &mut HashMap<K, NameLookup<V>>, key: K, val: V) {
    map.entry(key)
        .and_modify(|entry| *entry = NameLookup::Duplicate)
        .or_insert(NameLookup::Unique(val));
}

pub(crate) fn load_lookup_cache(
    conn: &Connection,
    book_id: i64,
) -> Result<LookupCache, StorageError> {
    let book_currency_id: i64 = conn
        .query_row(
            "SELECT currency_id FROM books WHERE id = ?1",
            [book_id],
            |r| r.get(0),
        )
        .optional()?
        .unwrap_or(seed::RMB_ID);

    let mut currencies_by_code = HashMap::new();
    let mut currencies_by_name = HashMap::new();
    let mut book_base: Option<Currency> = None;
    {
        let mut stmt = conn.prepare(
            "SELECT id, code, name, symbol, decimals, decimals_unknown, rate_x1000, rate_e8,
                    rate_source, rate_date, rate_updated_ms, use, deleted
             FROM currencies WHERE deleted = 0 ORDER BY id",
        )?;
        let rows = stmt.query_map([], |r| {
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
        })?;
        for row in rows {
            let cur = row?;
            if cur.id == book_currency_id {
                book_base = Some(cur.clone());
            }
            let code_key = cur.code.trim().to_ascii_uppercase();
            if !code_key.is_empty() {
                insert_unique(&mut currencies_by_code, code_key, cur.clone());
            }
            let name_key = cur.name.trim().to_string();
            if !name_key.is_empty() {
                insert_unique(&mut currencies_by_name, name_key, cur);
            }
        }
    }
    let book_base = book_base.unwrap_or(Currency {
        id: seed::RMB_ID,
        code: "CNY".to_string(),
        name: "人民币".to_string(),
        symbol: "¥".to_string(),
        decimals: 2,
        decimals_unknown: false,
        rate_x1000: 1000,
        rate_e8: 100_000_000,
        rate_source: "base".to_string(),
        rate_date: String::new(),
        rate_updated_ms: 0,
        enabled: true,
        deleted: false,
        ..Default::default()
    });

    let mut accounts = HashMap::new();
    {
        let mut stmt =
            conn.prepare("SELECT id, name FROM accounts WHERE book_id = ?1 AND deleted = 0")?;
        let rows = stmt.query_map([book_id], |r| {
            Ok((r.get::<_, i64>(0)?, r.get::<_, String>(1)?))
        })?;
        for row in rows {
            let (id, name) = row?;
            insert_unique(&mut accounts, name.trim().to_string(), id);
        }
    }

    let mut groups = HashMap::new();
    {
        let mut stmt = conn.prepare(
            "SELECT id, detail_type, name FROM type_groups WHERE book_id = ?1 AND deleted = 0",
        )?;
        let rows = stmt.query_map([book_id], |r| {
            Ok((
                r.get::<_, i64>(0)?,
                r.get::<_, i32>(1)?,
                r.get::<_, String>(2)?,
            ))
        })?;
        for row in rows {
            let (id, dt, name) = row?;
            insert_unique(&mut groups, (dt, name.trim().to_string()), id);
        }
    }

    let mut categories = HashMap::new();
    {
        let mut stmt = conn.prepare(
            "SELECT id, group_id, name FROM categories WHERE book_id = ?1 AND deleted = 0",
        )?;
        let rows = stmt.query_map([book_id], |r| {
            Ok((
                r.get::<_, i64>(0)?,
                r.get::<_, i64>(1)?,
                r.get::<_, String>(2)?,
            ))
        })?;
        for row in rows {
            let (id, gid, name) = row?;
            insert_unique(&mut categories, (gid, name.trim().to_string()), id);
        }
    }

    let mut members = HashMap::new();
    {
        let mut stmt =
            conn.prepare("SELECT id, name FROM members WHERE book_id = ?1 AND deleted = 0")?;
        let rows = stmt.query_map([book_id], |r| {
            Ok((r.get::<_, i64>(0)?, r.get::<_, String>(1)?))
        })?;
        for row in rows {
            let (id, name) = row?;
            insert_unique(&mut members, name.trim().to_string(), id);
        }
    }

    Ok(LookupCache {
        book_base,
        accounts,
        groups,
        categories,
        members,
        currencies_by_code,
        currencies_by_name,
    })
}

impl LookupCache {
    pub(crate) fn resolve_currency(
        &self,
        raw: &str,
    ) -> Result<Currency, (&'static str, &'static str)> {
        let token = raw.trim();
        let upper = token.to_ascii_uppercase();
        let found = match self.currencies_by_code.get(&upper) {
            Some(NameLookup::Unique(c)) => Some(c),
            Some(NameLookup::Duplicate) => {
                return Err(("currency_ambiguous", "币种代码在当前库存在重名"));
            }
            None => match self.currencies_by_name.get(token) {
                Some(NameLookup::Unique(c)) => Some(c),
                Some(NameLookup::Duplicate) => {
                    return Err(("currency_ambiguous", "币种名称在当前库存在重名"));
                }
                None => None,
            },
        };
        let Some(cur) = found else {
            return Err(("csv_currency_unknown", "未找到匹配的币种"));
        };
        if !cur.enabled {
            return Err(("csv_currency_disabled", "该币种已停用"));
        }
        if cur.decimals_unknown || (cur.decimals != 0 && cur.decimals != 2) {
            return Err(("csv_currency_decimals_unsupported", "不支持该币种小数位"));
        }
        Ok(cur.clone())
    }
}

#[derive(Debug)]
pub(crate) struct PreparedRow {
    pub(crate) detail: Detail,
    pub(crate) currency_rate_e8: i64,
    pub(crate) currency_rate_source: &'static str,
    pub(crate) currency_rate_est: bool,
    pub(crate) counterparty_member_id: Option<i64>,
}

pub(crate) fn push_issue(
    issues: &mut Vec<RowIssue>,
    error_count: &mut usize,
    line: i64,
    code: &str,
    reason: &str,
) {
    *error_count += 1;
    if issues.len() < MAX_ISSUES {
        issues.push(RowIssue {
            line,
            code: code.to_string(),
            reason: reason.to_string(),
        });
    }
}

pub(crate) fn cell(row: &[String], idx: usize) -> &str {
    row.get(idx).map(String::as_str).unwrap_or("")
}

pub(crate) type RowErrorList = Vec<(&'static str, &'static str)>;

pub(crate) fn validate_row(
    row: &[String],
    cache: &LookupCache,
    book_id: i64,
    opts: &TabularImportOptions,
) -> Result<PreparedRow, (&'static str, &'static str)> {
    match validate_row_collect(row, cache, book_id, opts) {
        Ok(prepared) => Ok(prepared),
        Err(mut errors) => {
            if errors.is_empty() {
                Err(("internal_state", "行校验失败但缺少错误码"))
            } else {
                Err(errors.remove(0))
            }
        }
    }
}

/// 逐字段收集单行全部错误（保留既有校验顺序与文案）；无错时返回可写入行。
///
/// 旧入口用 [`validate_row`] 只取第一条错误保持兼容；预检/跳过流程需要判断
/// 混合行是否含任一可跳过行级错误，因此使用本函数。
pub(crate) fn validate_row_collect(
    row: &[String],
    cache: &LookupCache,
    book_id: i64,
    opts: &TabularImportOptions,
) -> Result<PreparedRow, RowErrorList> {
    validate_row_collect_mode(row, cache, book_id, opts, false)
}

/// 统一包 `compat_mode` 单行校验：严格模式与旧入口完全一致；容错模式仅放宽
/// 仅日期、非转账缺大类与缺账户，其他错误保持原码。
pub(crate) fn validate_row_collect_mode(
    row: &[String],
    cache: &LookupCache,
    book_id: i64,
    opts: &TabularImportOptions,
    compat_mode: bool,
) -> Result<PreparedRow, RowErrorList> {
    let mut errors: RowErrorList = Vec::new();
    if row.len() != STANDARD_COLUMN_COUNT {
        return Err(vec![("column_count", "数据行列数不等于 18")]);
    }

    let (dtype_opt, is_pre) = match parse_type_token(cell(row, 0)) {
        Some((dt, pre)) => (Some(dt), pre),
        None => {
            errors.push(("type_invalid", "类型值非法"));
            (None, false)
        }
    };

    let time_ms = match parse_strict_datetime_local(cell(row, 1), opts.utc_offset_ms) {
        Some(ms) => Some(ms),
        None => {
            let compat_ms = if compat_mode {
                parse_date_only_local(cell(row, 1), opts.utc_offset_ms)
            } else {
                None
            };
            if let Some(ms) = compat_ms {
                Some(ms)
            } else {
                errors.push(("date_invalid", "日期格式或公历日非法"));
                None
            }
        }
    };

    let mut group_id: Option<i64> = None;
    let mut category_id: Option<i64> = None;
    if let Some(dtype) = dtype_opt {
        let group_raw = cell(row, 2).trim();
        let cat_raw = cell(row, 3).trim();
        if dtype == detail_type::TRANSFER {
            if !group_raw.is_empty() || !cat_raw.is_empty() {
                errors.push(("category_not_allowed", "转账行大类与小类必须留空"));
            }
        } else if group_raw.is_empty() {
            if compat_mode {
                // 统一包确认后以空单元格键注入已选大类，使重校验无需改源单元格。
                if let Some(NameLookup::Unique(id)) = cache.groups.get(&(dtype, String::new())) {
                    let gid = *id;
                    group_id = Some(gid);
                    if !cat_raw.is_empty() {
                        match cache.categories.get(&(gid, cat_raw.to_string())) {
                            Some(NameLookup::Unique(cid)) => category_id = Some(*cid),
                            Some(NameLookup::Duplicate) => {
                                errors.push(("category_ambiguous", "小类在当前大类下存在重名"));
                            }
                            None => {
                                errors.push(("category_not_found", "小类不存在，请先在账本中创建"));
                            }
                        }
                    }
                }
            } else {
                errors.push(("group_required", "非转账行大类不能为空"));
            }
        } else {
            match cache.groups.get(&(dtype, group_raw.to_string())) {
                Some(NameLookup::Unique(id)) => {
                    let gid = *id;
                    group_id = Some(gid);
                    if !cat_raw.is_empty() {
                        match cache.categories.get(&(gid, cat_raw.to_string())) {
                            Some(NameLookup::Unique(cid)) => category_id = Some(*cid),
                            Some(NameLookup::Duplicate) => {
                                errors.push(("category_ambiguous", "小类在当前大类下存在重名"));
                            }
                            None => {
                                errors.push(("category_not_found", "小类不存在，请先在账本中创建"));
                            }
                        }
                    }
                }
                Some(NameLookup::Duplicate) => {
                    errors.push(("group_ambiguous", "大类在当前账本存在重名"));
                }
                None => {
                    errors.push(("group_not_found", "大类不存在，请先在账本中创建"));
                }
            }
        }
    }

    let base_decimals = cache.book_base.decimals;
    let amount_cents = match parse_strict_amount_cents(cell(row, 4), base_decimals) {
        Some(v) => Some(v),
        None => {
            errors.push(("csv_amount_overflow", "金额格式非法或超出范围"));
            None
        }
    };

    let acc_raw = cell(row, 5).trim();
    let account_id = if acc_raw.is_empty() {
        if compat_mode {
            match cache.accounts.get(String::new().as_str()) {
                Some(NameLookup::Unique(id)) => Some(*id),
                _ => None,
            }
        } else {
            errors.push(("account_required", "账户不能为空"));
            None
        }
    } else {
        match cache.accounts.get(acc_raw) {
            Some(NameLookup::Unique(id)) => Some(*id),
            Some(NameLookup::Duplicate) => {
                errors.push(("account_ambiguous", "账户在当前账本存在重名"));
                None
            }
            None => {
                errors.push(("account_not_found", "账户不存在，请先在账本中创建"));
                None
            }
        }
    };

    let target_raw = cell(row, 6).trim();
    let mut target_account_id: Option<i64> = None;
    if let Some(dtype) = dtype_opt {
        match dtype {
            detail_type::TRANSFER => {
                if target_raw.is_empty() {
                    errors.push(("target_account_required", "转账行对方账户不能为空"));
                } else {
                    match cache.accounts.get(target_raw) {
                        Some(NameLookup::Unique(id)) => {
                            let tid = *id;
                            if account_id == Some(tid) {
                                errors.push((
                                    "target_account_same",
                                    "转账对方账户不能与出账账户相同",
                                ));
                            } else {
                                target_account_id = Some(tid);
                            }
                        }
                        Some(NameLookup::Duplicate) => {
                            errors.push(("target_account_ambiguous", "对方账户在当前账本存在重名"));
                        }
                        None => {
                            errors.push((
                                "target_account_not_found",
                                "对方账户不存在，请先在账本中创建",
                            ));
                        }
                    }
                }
            }
            detail_type::BORROW => {
                if !target_raw.is_empty() {
                    match cache.accounts.get(target_raw) {
                        Some(NameLookup::Unique(id)) => target_account_id = Some(*id),
                        Some(NameLookup::Duplicate) => {
                            errors.push(("target_account_ambiguous", "对方账户在当前账本存在重名"));
                        }
                        None => {
                            errors.push((
                                "target_account_not_found",
                                "对方账户不存在，请先在账本中创建",
                            ));
                        }
                    }
                }
            }
            _ => {
                if !target_raw.is_empty() {
                    errors.push(("target_account_not_allowed", "收支/预记行对方账户必须留空"));
                }
            }
        }
    }

    let bx_raw = cell(row, 7).trim();
    let bx_state = match bx_raw {
        "" => Some(0),
        "待报销" => Some(1),
        "已报销" => Some(2),
        _ => {
            errors.push(("bx_invalid", "报销状态仅允许留空/待报销/已报销"));
            None
        }
    };
    if let (Some(bx), Some(dtype)) = (bx_state, dtype_opt) {
        if bx != 0 && (dtype == detail_type::TRANSFER || dtype == detail_type::BORROW) {
            errors.push(("bx_not_allowed", "转账/借贷行报销状态必须留空"));
        }
    }

    let not_include = match cell(row, 8).trim() {
        "" => Some(false),
        "是" => Some(true),
        _ => {
            errors.push(("not_include_invalid", "不计收支仅允许留空或填「是」"));
            None
        }
    };

    let budget_exclude = match cell(row, 9).trim() {
        "" => Some(false),
        "是" => Some(true),
        _ => {
            errors.push(("budget_exclude_invalid", "不计预算仅允许留空或填「是」"));
            None
        }
    };

    let paid_raw = cell(row, 10).trim();
    let paid: Option<Option<bool>> = match dtype_opt {
        Some(_) if is_pre => match paid_raw {
            "" => Some(None),
            "未付" => Some(Some(false)),
            "已付" => Some(Some(true)),
            _ => {
                errors.push(("paid_invalid", "收付状态仅允许留空/未付/已付"));
                None
            }
        },
        Some(_) => {
            if !paid_raw.is_empty() {
                errors.push(("paid_not_allowed", "非预记行收付状态必须留空"));
            }
            Some(None)
        }
        None => None,
    };

    let member_raw = cell(row, 11).trim();
    let counterparty_member_id: Option<Option<i64>> = match dtype_opt {
        Some(dt) if dt == detail_type::BORROW => {
            if member_raw.is_empty() {
                Some(None)
            } else {
                match cache.members.get(member_raw) {
                    Some(NameLookup::Unique(id)) => Some(Some(*id)),
                    Some(NameLookup::Duplicate) => {
                        errors.push(("member_ambiguous", "借贷对方成员存在重名"));
                        None
                    }
                    None => {
                        errors.push(("member_not_found", "借贷对方成员不存在，请先创建"));
                        None
                    }
                }
            }
        }
        Some(_) => {
            if !member_raw.is_empty() {
                errors.push(("member_not_allowed", "非借贷行借贷对方必须留空"));
            }
            Some(None)
        }
        None => None,
    };

    let remark_raw = cell(row, 12);
    let remark: Option<Option<String>> = if remark_raw.contains('\0') {
        errors.push(("remark_invalid", "备注包含非法空字符"));
        None
    } else if remark_raw.is_empty() {
        Some(None)
    } else {
        Some(Some(remark_raw.to_string()))
    };

    let pref_raw = cell(row, 14).trim();
    let preferential_cents = if pref_raw.is_empty() {
        Some(0)
    } else if let Some(dtype) = dtype_opt {
        if !is_pre && (dtype == detail_type::EXPENSE || dtype == detail_type::INCOME) {
            match parse_strict_amount_cents(pref_raw, base_decimals) {
                Some(v) => Some(v),
                None => {
                    errors.push(("preferential_invalid", "优惠金额格式非法或超出范围"));
                    None
                }
            }
        } else {
            errors.push(("preferential_not_allowed", "仅支出/收入行允许填写优惠"));
            None
        }
    } else {
        None
    };

    let fee_raw = cell(row, 15).trim();
    let fee_cents = if fee_raw.is_empty() {
        Some(0)
    } else if let Some(dtype) = dtype_opt {
        if !is_pre && (dtype == detail_type::EXPENSE || dtype == detail_type::TRANSFER) {
            match parse_strict_amount_cents(fee_raw, base_decimals) {
                Some(v) => Some(v),
                None => {
                    errors.push(("fee_invalid", "手续费格式非法或超出范围"));
                    None
                }
            }
        } else {
            errors.push(("fee_not_allowed", "仅支出/转账行允许填写手续费"));
            None
        }
    } else {
        None
    };

    let cur_raw = cell(row, 13).trim();
    let orig_raw = cell(row, 16).trim();
    let rate_raw = cell(row, 17).trim();
    let mut currency_id = 0i64;
    let mut currency_amount_cents: Option<i64> = None;
    let mut currency_rate_x1000 = 1000i64;
    let mut currency_rate_e8 = 100_000_000i64;
    let mut currency_rate_source: &'static str = "identity";
    let mut currency_rate_est = false;
    let mut parsed_cur: Option<Currency> = None;
    let mut currency_lookup_failed = false;
    if !cur_raw.is_empty() {
        match cache.resolve_currency(cur_raw) {
            Ok(cur) => parsed_cur = Some(cur),
            Err((code, reason)) => {
                errors.push((code, reason));
                currency_lookup_failed = true;
            }
        }
    }
    if !currency_lookup_failed {
        let is_foreign_snapshot = parsed_cur
            .as_ref()
            .is_some_and(|c| c.id != cache.book_base.id)
            || !orig_raw.is_empty()
            || !rate_raw.is_empty();
        if is_foreign_snapshot {
            match parsed_cur {
                None => errors.push(("csv_currency_unknown", "历史外币快照行必须填写币种")),
                Some(cur) if cur.id == cache.book_base.id => {
                    errors.push(("foreign_row_invalid", "普通行原币金额与汇率x1000必须留空"));
                }
                Some(cur) => {
                    if orig_raw.is_empty() || rate_raw.is_empty() {
                        errors.push((
                            "foreign_row_invalid",
                            "历史外币快照行原币金额与汇率x1000均不能为空",
                        ));
                    } else {
                        let orig_res = parse_strict_amount_cents(orig_raw, cur.decimals);
                        let rate_res = parse_strict_rate_x1000(rate_raw);
                        match (orig_res, rate_res) {
                            (None, _) => {
                                errors.push(("csv_amount_overflow", "原币金额格式非法或超出范围"));
                            }
                            (Some(_), None) => {
                                errors.push(("csv_v2_rate_invalid", "汇率x1000格式非法或超出范围"));
                            }
                            (Some(orig), Some(rate)) => {
                                if let Some(base_cents) = amount_cents {
                                    match validate_fx_snapshot(
                                        base_cents,
                                        orig,
                                        rate,
                                        base_decimals,
                                    ) {
                                        Ok(rate_e8) => {
                                            currency_id = cur.id;
                                            currency_amount_cents = Some(orig);
                                            currency_rate_x1000 = rate;
                                            currency_rate_e8 = rate_e8;
                                            currency_rate_source = RATE_SOURCE_TABULAR_V1;
                                            currency_rate_est = true;
                                        }
                                        Err((code, reason)) => errors.push((code, reason)),
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    if compat_mode {
        if let Some(dtype) = dtype_opt {
            if dtype != detail_type::TRANSFER
                && cell(row, 2).trim().is_empty()
                && group_id.is_none()
            {
                errors.push(("__blank_group_required", "非转账行大类为空待确认"));
            }
        }
        if acc_raw.is_empty() && account_id.is_none() {
            errors.push(("__blank_account_required", "账户为空待确认"));
        }
    }
    if !errors.is_empty() {
        return Err(errors);
    }
    let internal = || vec![("internal_state", "行校验内部状态不一致")];
    let Some(dtype) = dtype_opt else {
        return Err(internal());
    };
    let Some(time_ms) = time_ms else {
        return Err(internal());
    };
    let Some(amount_cents) = amount_cents else {
        return Err(internal());
    };
    let Some(account_id) = account_id else {
        return Err(internal());
    };
    let Some(bx_state) = bx_state else {
        return Err(internal());
    };
    let Some(not_include) = not_include else {
        return Err(internal());
    };
    let Some(budget_exclude) = budget_exclude else {
        return Err(internal());
    };
    let Some(paid) = paid else {
        return Err(internal());
    };
    let Some(counterparty_member_id) = counterparty_member_id else {
        return Err(internal());
    };
    let Some(remark) = remark else {
        return Err(internal());
    };
    let Some(preferential_cents) = preferential_cents else {
        return Err(internal());
    };
    let Some(fee_cents) = fee_cents else {
        return Err(internal());
    };

    Ok(PreparedRow {
        detail: Detail {
            book_id,
            detail_type: dtype,
            from_src: source::IMPORT,
            time_ms,
            amount_cents,
            currency_id,
            currency_amount_cents,
            currency_rate_x1000,
            group_id,
            category_id,
            account_id: Some(account_id),
            target_account_id,
            remark,
            bx_state,
            is_reimburse: bx_state != 0,
            not_include,
            budget_exclude,
            paid,
            is_pre,
            preferential_cents,
            fee_cents,
            last_update_ms: opts.now_ms,
            ..Default::default()
        },
        currency_rate_e8,
        currency_rate_source,
        currency_rate_est,
        counterparty_member_id,
    })
}

/// 按 ADR-0077 §12 / standard-ledger-v1 §4 用纯整数 `i128` 校验历史外币快照。
pub(crate) fn validate_fx_snapshot(
    base_cents: i64,
    orig_cents: i64,
    rate_x1000: i64,
    base_decimals: i64,
) -> Result<i64, (&'static str, &'static str)> {
    let base = i128::from(base_cents);
    let orig = i128::from(orig_cents);
    let rate = i128::from(rate_x1000);
    if orig == 0 {
        if base != 0 {
            return Err(("csv_v2_rate_mismatch", "原币金额为 0 时主币金额必须为 0"));
        }
        let e8 = if rate > 0 {
            rate.checked_mul(100_000)
                .ok_or(("csv_v2_rate_invalid", "汇率换算溢出"))?
        } else {
            100_000_000
        };
        if !(1..=i128::from(MAX_RATE_E8)).contains(&e8) {
            return Err(("csv_v2_rate_invalid", "汇率超出允许范围"));
        }
        return i64::try_from(e8).map_err(|_| ("csv_v2_rate_invalid", "汇率超出范围"));
    }
    if base == 0 {
        return Err(("csv_v2_rate_underflow", "有原币金额但主币金额为 0"));
    }
    let tol_cents: i128 = if base_decimals == 0 { 100 } else { 1 };
    let lhs_milli = base
        .checked_mul(1000)
        .ok_or(("csv_v2_rate_mismatch", "金额乘积溢出"))?;
    let rhs_milli = orig
        .checked_mul(rate)
        .ok_or(("csv_v2_rate_mismatch", "汇率乘积溢出"))?;
    let diff_milli = lhs_milli
        .checked_sub(rhs_milli)
        .ok_or(("csv_v2_rate_mismatch", "差额溢出"))?
        .abs();
    let scaled_diff = diff_milli
        .checked_mul(1_000_000)
        .ok_or(("csv_v2_rate_mismatch", "容差校验溢出"))?;
    let rhs_bound = orig
        .checked_mul(500_005)
        .and_then(|v| {
            tol_cents
                .checked_mul(1_000_000_000)
                .and_then(|t| v.checked_add(t))
        })
        .ok_or(("csv_v2_rate_mismatch", "容差边界溢出"))?;
    if scaled_diff > rhs_bound {
        return Err(("csv_v2_rate_mismatch", "汇率与金额不一致"));
    }
    let num = base
        .checked_mul(100_000_000)
        .ok_or(("csv_v2_rate_invalid", "反推汇率溢出"))?;
    let e8 = round_div_half_up(num, orig).map_err(|_| ("csv_v2_rate_invalid", "反推汇率非法"))?;
    if !(1..=MAX_RATE_E8).contains(&e8) {
        return Err(("csv_v2_rate_invalid", "反推汇率超出允许范围"));
    }
    Ok(e8)
}

/// 仅当指纹指向本账本仍存活（`deleted = 0 AND status = 1`）的批次时才视为重复（ADR-0049）。
/// 若历史指纹指向已撤销/已删除/不存在的批次，则忽略 stale 记录并允许重导。
pub(crate) fn find_active_import_batch(
    conn: &Connection,
    book_id: i64,
    fp_key: &str,
) -> Result<Option<i64>, StorageError> {
    let Some(prev) = ConfigRepo::new(conn).get(fp_key)? else {
        return Ok(None);
    };
    let Ok(batch_id) = prev.trim().parse::<i64>() else {
        return Ok(None);
    };
    let active: Option<i64> = conn
        .query_row(
            "SELECT id FROM import_batches
             WHERE id = ?1 AND book_id = ?2 AND deleted = 0 AND status = 1",
            rusqlite::params![batch_id, book_id],
            |r| r.get(0),
        )
        .optional()?;
    Ok(active)
}

/// 预校验后的导入：行级校验、账户/分类映射与重复指纹结果在连接锁/写门内生成一次，
/// 随后可在同一短事务内直接应用，避免校验与应用之间映射/指纹变化（TOCTOU）。
pub struct PreparedImport {
    total: i64,
    prepared_rows: Vec<PreparedRow>,
    issues: Vec<RowIssue>,
    error_count: usize,
    fingerprint_key: String,
}

impl PreparedImport {
    /// 数据区总行数。
    pub fn total(&self) -> i64 {
        self.total
    }

    /// 是否存在行级错误（有错时整单拒绝、零写入）。
    pub fn has_errors(&self) -> bool {
        self.error_count > 0
    }

    /// 行级错误总数。
    pub fn error_count(&self) -> usize {
        self.error_count
    }

    /// 行级错误明细（最多 200 条）。
    pub fn issues(&self) -> &[RowIssue] {
        &self.issues
    }

    /// 仅表头/空数据行。
    pub fn is_empty(&self) -> bool {
        self.total == 0
    }

    /// 全单拒绝时的统一报告（零写入，batch_id=0）。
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

/// 标准 CSV / XLSX 共用入库的第一段：纯校验与映射解析（不写库）。
///
/// 重复指纹在 `allow_duplicate=false` 时优先拦截；随后加载名称映射并逐行
/// [`validate_row`]，生成同一份 [`PreparedImport`]。
pub fn prepare_commit(
    conn: &Connection,
    book_id: i64,
    source_bytes: &[u8],
    rows: Vec<(i64, Vec<String>)>,
    opts: &TabularImportOptions,
) -> Result<PreparedImport, StorageError> {
    if rows.len() > MAX_DATA_ROWS {
        return Err(StorageError::Invalid(format!(
            "{}too_many_rows: 数据行数超过上限 {MAX_DATA_ROWS}",
            opts.err_prefix
        )));
    }

    // 空数据行（仅表头）：不写入空批次与指纹，避免产生无法撤销的空批次。
    if rows.is_empty() {
        return Ok(PreparedImport {
            total: 0,
            prepared_rows: Vec::new(),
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
                "{}duplicate: 文件已于批次 #{prev_batch_id} 导入，如需重复导入请允许重复",
                opts.err_prefix
            )));
        }
    }

    let cache = load_lookup_cache(conn, book_id)?;
    let total = rows.len() as i64;
    let mut prepared = Vec::with_capacity(rows.len());
    let mut issues = Vec::new();
    let mut error_count = 0usize;

    for (line, row) in &rows {
        match validate_row(row, &cache, book_id, opts) {
            Ok(p) => prepared.push(p),
            Err((code, reason)) => {
                push_issue(&mut issues, &mut error_count, *line, code, reason);
            }
        }
    }

    Ok(PreparedImport {
        total,
        prepared_rows: prepared,
        issues,
        error_count,
        fingerprint_key: fp_key,
    })
}

/// 在调用方已开启的事务内应用预校验结果（不提交、不开启新事务）。
///
/// `img_jsons` 可选：与数据行一一对应时写入新明细的 `img_json`（图文包挂图用）；
/// 标准 CSV/XLSX 传 `None`。任一行级错误或空数据行时不写任何数据，返回拒绝报告。
pub(crate) fn apply_prepared_commit_in_tx(
    conn: &Connection,
    book_id: i64,
    prepared: PreparedImport,
    opts: &TabularImportOptions,
    img_jsons: Option<&[Option<String>]>,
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
    // All-or-Nothing：任一行校验错误即整文件拒绝、零写入数据库。
    if prepared.error_count > 0 {
        return Ok(prepared.rejected_report());
    }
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
    let mut affected_accounts = BTreeSet::new();
    let fp_key = prepared.fingerprint_key;

    for (index, mut item) in prepared.prepared_rows.into_iter().enumerate() {
        item.detail.import_batch_id = Some(batch_id);
        if let Some(jsons) = img_jsons {
            if let Some(Some(json)) = jsons.get(index) {
                item.detail.img_json = Some(json.clone());
            }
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

/// 标准 CSV / XLSX 共用入库的第二段：零错后单事务入库 + 余额重算 + 指纹。
pub fn apply_prepared_commit(
    conn: &Connection,
    book_id: i64,
    prepared: PreparedImport,
    opts: &TabularImportOptions,
) -> Result<ImportReport, StorageError> {
    if prepared.total() == 0 || prepared.has_errors() {
        if prepared.total() == 0 {
            return Ok(ImportReport {
                total: 0,
                imported: 0,
                skipped: 0,
                batch_id: 0,
                issues: Vec::new(),
            });
        }
        return Ok(prepared.rejected_report());
    }
    let tx = conn.unchecked_transaction()?;
    let report = apply_prepared_commit_in_tx(&tx, book_id, prepared, opts, None)?;
    tx.commit()?;
    Ok(report)
}

/// 标准 CSV / XLSX 共用入库引擎：全单先校验 → 零错后单事务入库 + 余额重算 + 指纹。
pub fn commit_rows(
    conn: &Connection,
    book_id: i64,
    source_bytes: &[u8],
    rows: Vec<(i64, Vec<String>)>,
    opts: &TabularImportOptions,
) -> Result<ImportReport, StorageError> {
    let prepared = prepare_commit(conn, book_id, source_bytes, rows, opts)?;
    apply_prepared_commit(conn, book_id, prepared, opts)
}

/// 单条标准导出业务行：18 列格式化值与图文包导出所需的明细元数据。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct StandardExportRow {
    /// 18 列标准值（与标准 CSV/XLSX 导出同序列化）。
    pub cells: [String; STANDARD_COLUMN_COUNT],
    /// 明细主键（图文包导出清单审计用）。
    pub detail_id: i64,
    /// 导入批次 id；无批次为 0。
    pub import_batch_id: i64,
    /// 原始 `img_json`；无图为 `None`。
    pub img_json: Option<String>,
}

/// 查询标准 18 列导出行（CSV 与 XLSX 100% 同构）。
///
/// 严格遵循 `docs/import/standard-ledger-v1.md` §6：
/// 仅导出 `deleted = 0 AND detail_type IN (0, 1, 2, 3) AND from_src <> 5`，
/// 排除系统对账行（`detail_type = 4`）与退款子单/差额行（`from_src = 5`）。
pub(crate) fn query_standard_export_rows(
    conn: &Connection,
    book_id: i64,
    start_ms: Option<i64>,
    end_ms: Option<i64>,
    utc_offset_ms: i64,
) -> Result<(Vec<[String; STANDARD_COLUMN_COUNT]>, i64), StorageError> {
    let (rows, sum) =
        query_standard_export_rows_inner(conn, book_id, start_ms, end_ms, utc_offset_ms)?;
    Ok((rows.into_iter().map(|row| row.cells).collect(), sum))
}

/// 查询标准导出业务行并保留 `detail_id`/`import_batch_id`/`img_json`。
///
/// 范围与排序与 [`query_standard_export_rows`] 完全一致，供图文包导出复用同一口径。
pub(crate) fn query_standard_export_rows_with_meta(
    conn: &Connection,
    book_id: i64,
    start_ms: Option<i64>,
    end_ms: Option<i64>,
    utc_offset_ms: i64,
) -> Result<Vec<StandardExportRow>, StorageError> {
    let (rows, _sum) =
        query_standard_export_rows_inner(conn, book_id, start_ms, end_ms, utc_offset_ms)?;
    Ok(rows)
}

fn query_standard_export_rows_inner(
    conn: &Connection,
    book_id: i64,
    start_ms: Option<i64>,
    end_ms: Option<i64>,
    utc_offset_ms: i64,
) -> Result<(Vec<StandardExportRow>, i64), StorageError> {
    let book_currency_id: i64 = conn
        .query_row(
            "SELECT currency_id FROM books WHERE id = ?1",
            [book_id],
            |r| r.get(0),
        )
        .optional()?
        .unwrap_or(seed::RMB_ID);
    let (base_code, base_decimals): (String, i64) = conn
        .query_row(
            "SELECT code, decimals FROM currencies WHERE id = ?1",
            [book_currency_id],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()?
        .unwrap_or_else(|| ("CNY".to_string(), 2));
    let base_code = if base_code.trim().is_empty() {
        "CNY".to_string()
    } else {
        base_code.trim().to_ascii_uppercase()
    };

    let mut stmt = conn.prepare(
        "SELECT d.detail_type, d.is_pre, d.time_ms,
                COALESCE(g.name, ''), COALESCE(c.name, ''),
                d.amount_cents,
                COALESCE(a.name, ''), COALESCE(t.name, ''),
                d.bx_state, d.not_include, d.budget_exclude, d.paid,
                COALESCE(m.name, ''),
                COALESCE(d.remark, ''),
                d.currency_id, COALESCE(cur.code, ''), COALESCE(cur.decimals, 2),
                d.currency_amount_cents, d.currency_rate_x1000,
                d.preferential_cents, d.fee_cents,
                d.id, COALESCE(d.import_batch_id, 0), d.img_json
         FROM details d
         LEFT JOIN type_groups g ON g.id = d.group_id
         LEFT JOIN categories c  ON c.id = d.category_id
         LEFT JOIN accounts a    ON a.id = d.account_id
         LEFT JOIN accounts t    ON t.id = d.target_account_id
         LEFT JOIN detail_members dm ON dm.detail_id = d.id
         LEFT JOIN members m     ON m.id = dm.member_id
         LEFT JOIN currencies cur ON cur.id = d.currency_id
         WHERE d.book_id = ?1
           AND d.deleted = 0
           AND d.detail_type IN (0, 1, 2, 3)
           AND d.from_src <> 5
           AND (?2 IS NULL OR d.time_ms >= ?2)
           AND (?3 IS NULL OR d.time_ms < ?3)
         ORDER BY d.time_ms ASC, d.id ASC",
    )?;

    let mut out = Vec::new();
    let mut sum = 0i64;
    let rows = stmt.query_map(rusqlite::params![book_id, start_ms, end_ms], |r| {
        Ok((
            r.get::<_, i32>(0)?,
            r.get::<_, bool>(1)?,
            r.get::<_, i64>(2)?,
            r.get::<_, String>(3)?,
            r.get::<_, String>(4)?,
            r.get::<_, i64>(5)?,
            r.get::<_, String>(6)?,
            r.get::<_, String>(7)?,
            r.get::<_, i32>(8)?,
            r.get::<_, bool>(9)?,
            r.get::<_, bool>(10)?,
            r.get::<_, Option<bool>>(11)?,
            r.get::<_, String>(12)?,
            r.get::<_, String>(13)?,
            r.get::<_, i64>(14)?,
            r.get::<_, String>(15)?,
            r.get::<_, i64>(16)?,
            r.get::<_, Option<i64>>(17)?,
            r.get::<_, i64>(18)?,
            r.get::<_, i64>(19)?,
            r.get::<_, i64>(20)?,
            r.get::<_, i64>(21)?,
            r.get::<_, i64>(22)?,
            r.get::<_, Option<String>>(23)?,
        ))
    })?;

    for row in rows {
        let (
            dtype,
            is_pre,
            time_ms,
            group_name,
            cat_name,
            amount_cents,
            acc_name,
            target_name,
            bx_state,
            not_include,
            budget_exclude,
            paid,
            member_name,
            remark,
            cur_id,
            cur_code,
            cur_decimals,
            cur_amount,
            cur_rate_x1000,
            preferential_cents,
            fee_cents,
            detail_id,
            import_batch_id,
            img_json,
        ) = row?;

        sum = sum.saturating_add(amount_cents);

        let type_str = match (dtype, is_pre) {
            (detail_type::EXPENSE, false) => "支出",
            (detail_type::EXPENSE, true) => "应付款",
            (detail_type::INCOME, false) => "收入",
            (detail_type::INCOME, true) => "应收款",
            (detail_type::TRANSFER, _) => "转账",
            _ => "借贷",
        };
        let bx_str = if dtype == detail_type::TRANSFER || dtype == detail_type::BORROW {
            ""
        } else {
            match bx_state {
                1 => "待报销",
                2 => "已报销",
                _ => "",
            }
        };
        let paid_str = if is_pre {
            if paid == Some(false) {
                "未付"
            } else {
                "已付"
            }
        } else {
            ""
        };
        let member_str = if dtype == detail_type::BORROW {
            member_name
        } else {
            String::new()
        };
        let is_foreign = cur_id != 0 && cur_id != book_currency_id && cur_amount.is_some();
        let (out_cur, out_orig, out_rate) = if is_foreign {
            let iso = cur_code.trim().to_ascii_uppercase();
            let orig = cur_amount.unwrap_or(0);
            (
                iso,
                format_amount_by_decimals(orig, cur_decimals),
                cur_rate_x1000.to_string(),
            )
        } else {
            (base_code.clone(), String::new(), String::new())
        };
        let pref_str = if !is_pre
            && (dtype == detail_type::EXPENSE || dtype == detail_type::INCOME)
            && preferential_cents > 0
        {
            format_amount_by_decimals(preferential_cents, base_decimals)
        } else {
            String::new()
        };
        let fee_str = if !is_pre
            && (dtype == detail_type::EXPENSE || dtype == detail_type::TRANSFER)
            && fee_cents > 0
        {
            format_amount_by_decimals(fee_cents, base_decimals)
        } else {
            String::new()
        };
        let out_group = if dtype == detail_type::TRANSFER {
            String::new()
        } else {
            group_name
        };
        let out_cat = if dtype == detail_type::TRANSFER {
            String::new()
        } else {
            cat_name
        };
        let out_target = if dtype == detail_type::TRANSFER || dtype == detail_type::BORROW {
            target_name
        } else {
            String::new()
        };

        out.push(StandardExportRow {
            cells: [
                type_str.to_string(),
                format_datetime_local(time_ms, utc_offset_ms),
                out_group,
                out_cat,
                format_amount_by_decimals(amount_cents, base_decimals),
                acc_name,
                out_target,
                bx_str.to_string(),
                if not_include { "是" } else { "" }.to_string(),
                if budget_exclude { "是" } else { "" }.to_string(),
                paid_str.to_string(),
                member_str,
                remark,
                out_cur,
                pref_str,
                fee_str,
                out_orig,
                out_rate,
            ],
            detail_id,
            import_batch_id,
            img_json,
        });
    }
    Ok((out, sum))
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]
    use super::*;
    use crate::testutil::seeded_conn;

    fn valid_csv(rows: usize) -> String {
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

    fn parse_rows(csv: &str) -> Vec<(i64, Vec<String>)> {
        let (header, rows) = crate::csvio::parse_standard_csv_text(csv).unwrap();
        validate_header(&header, ERR_PREFIX_CSV).unwrap();
        rows
    }

    fn opts() -> TabularImportOptions {
        TabularImportOptions {
            source: "csv",
            err_prefix: ERR_PREFIX_CSV,
            file_name: "a.csv".to_string(),
            utc_offset_ms: 0,
            now_ms: 1_000,
            allow_duplicate: false,
        }
    }

    #[test]
    fn prepare_validate_twice_apply_stays_commit_rows_equivalent() {
        let conn = seeded_conn();
        let csv = valid_csv(2);
        let rows = parse_rows(&csv);
        let prepared = prepare_commit(&conn, 1, csv.as_bytes(), rows.clone(), &opts()).unwrap();
        assert!(!prepared.has_errors());
        assert_eq!(prepared.total(), 2);
        let report = apply_prepared_commit(&conn, 1, prepared, &opts()).unwrap();
        assert_eq!((report.total, report.imported, report.skipped), (2, 2, 0));
        assert!(report.batch_id > 0);
        assert_eq!(
            conn.query_row("SELECT COUNT(*) FROM details", [], |r| r.get::<_, i64>(0))
                .unwrap(),
            2
        );
        // 重复指纹在 prepare 阶段拦截（apply 未开启事务）。
        let dup = prepare_commit(&conn, 1, csv.as_bytes(), rows.clone(), &opts())
            .err()
            .unwrap();
        assert!(dup.to_string().contains("CSV_ERR:duplicate:"), "err={dup}");
        assert_eq!(
            conn.query_row("SELECT COUNT(*) FROM details", [], |r| r.get::<_, i64>(0))
                .unwrap(),
            2
        );
    }

    #[test]
    fn prepare_reports_issues_and_apply_rejects_with_zero_writes() {
        let conn = seeded_conn();
        let csv = format!(
            "{STANDARD_HEADER_LINE}\r\n\
             支出,2026-11-01 08:00:00,餐饮,早餐,10.00,不存在账户,,,,,,,,CNY,,,,\r\n"
        );
        let rows = parse_rows(&csv);
        let prepared = prepare_commit(&conn, 1, csv.as_bytes(), rows, &opts()).unwrap();
        assert!(prepared.has_errors());
        assert_eq!(prepared.error_count(), 1);
        assert_eq!(prepared.issues().len(), 1);
        assert_eq!(prepared.issues()[0].code, "account_not_found");
        let report = apply_prepared_commit(&conn, 1, prepared, &opts()).unwrap();
        assert_eq!(report.imported, 0);
        assert_eq!(report.skipped, 1);
        assert_eq!(report.batch_id, 0);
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
    }

    #[test]
    fn apply_in_tx_attaches_img_json_without_second_validation() {
        let conn = seeded_conn();
        let csv = valid_csv(2);
        let rows = parse_rows(&csv);
        let prepared = prepare_commit(&conn, 1, csv.as_bytes(), rows, &opts()).unwrap();
        let img_jsons = vec![Some("{\"s\":[\"book_1/import_x.jpg\"]}".to_string()), None];
        let tx = conn.unchecked_transaction().unwrap();
        let report =
            apply_prepared_commit_in_tx(&tx, 1, prepared, &opts(), Some(&img_jsons)).unwrap();
        tx.commit().unwrap();
        assert_eq!(report.imported, 2);
        let mut stmt = conn
            .prepare("SELECT img_json FROM details ORDER BY id ASC")
            .unwrap();
        let jsons: Vec<Option<String>> = stmt
            .query_map([], |row| row.get(0))
            .unwrap()
            .map(Result::unwrap)
            .collect();
        assert_eq!(
            jsons[0].as_deref(),
            Some("{\"s\":[\"book_1/import_x.jpg\"]}")
        );
        assert_eq!(jsons[1], None);
    }
}
