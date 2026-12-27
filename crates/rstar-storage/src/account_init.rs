//! 账户初始化包 `rstar-account-init-v1`（ADR-0097）。
//!
//! 严格 CSV 解析、只读预检、单事务幂等 upsert 与导出清单序列化；不写 schema，
//! 不创建/更新多币种账户，已有账户默认保持不动且期初永不随包改变。

use std::collections::{HashMap, HashSet};
use std::path::Path;

use rusqlite::Connection;

use crate::csvio::csv_escape;
use crate::repo::account::{Account, AccountRepo};
use crate::repo::book::{Book, BookRepo};
use crate::repo::currency::CurrencyRepo;
use crate::tabular_import::{
    format_amount_by_decimals, parse_strict_amount_cents, sha256_hex, RowIssue, ERR_PREFIX_CSV,
    MAX_ISSUES,
};
use crate::StorageError;

/// 账户初始化格式版本。
pub const FORMAT_VERSION: &str = "rstar-account-init-v1";
/// 文件第一行版本标记。
pub const FILE_MARKER: &str = "#rstar-account-init-v1";
/// 固定 9 列表头行。
pub const HEADER_LINE: &str = "名称,类型,图标,币种,期初余额,信用卡额度,账单日,还款日,计入净资产";
/// 导出前同账本存活同名阻断的稳定错误码（字面值，不加容器前缀）。
pub const EXPORT_DUPLICATE_NAME: &str = "account_export_duplicate_name";
/// 导出前存在非账本主币存活账户的稳定错误码（字面值，不加容器前缀）。
pub const EXPORT_FOREIGN_CURRENCY: &str = "account_export_foreign_currency";
/// 账户初始化包大小上限（64 MiB）。
pub const MAX_FILE_BYTES: u64 = 64 * 1024 * 1024;
/// 数据行上限；空行不计数。
pub const MAX_DATA_ROWS: usize = 2_000;

const HEADERS: [&str; 9] = [
    "名称",
    "类型",
    "图标",
    "币种",
    "期初余额",
    "信用卡额度",
    "账单日",
    "还款日",
    "计入净资产",
];

const CURRENCY_INVALID_CODE: &str = "FX_ERR:currency_invalid";
const CREDIT_CARD_KIND: i64 = 2;

/// 预检计划行的默认动作。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AccountInitAction {
    /// 当前账本无同名存活账户，将新建。
    Create,
    /// 已有账户且保持不动。
    KeepExisting,
    /// 已有账户，可作为显式更新的候选。
    UpdateCandidate,
}

/// 预检可解析有效行。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AccountInitPlanItem {
    /// 源文件行号（1-based）。
    pub line: i64,
    /// trim 后账户名。
    pub name: String,
    /// 账户类型 0..7。
    pub kind: i64,
    /// trim 后图标文本；空表示无。
    pub icon: String,
    /// 当前账本主币 ISO 代码。
    pub currency_code: String,
    /// 解析后的期初余额（分；已有账户仅展示，不写库）。
    pub opening_balance_cents: i64,
    /// 信用卡额度（分；0 表示无或非信用卡）。
    pub limit_cents: i64,
    /// 账单日（0 表示无或非信用卡）。
    pub billing_date: i64,
    /// 还款日（0 表示无或非信用卡）。
    pub repay_date: i64,
    /// 是否计入净资产。
    pub include_in_net: bool,
    /// 预检默认动作。
    pub action: AccountInitAction,
    /// 已有账户忽略期初列时为 true。
    pub opening_ignored: bool,
}

/// 只读预检结果。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AccountInitPreflight {
    /// 当前账本 id。
    pub book_id: i64,
    /// 当前账本名。
    pub book_name: String,
    /// 恒为 `rstar-account-init-v1`。
    pub format_version: String,
    /// 源文件字节 SHA-256。
    pub source_sha256: String,
    /// 非空数据行数。
    pub total: i64,
    /// 将新建行数。
    pub create_count: i64,
    /// 预检保持行数（预留；已有匹配行计入 `update_candidate_count`）。
    pub keep_count: i64,
    /// 有效行中匹配到已有账户的行数。
    pub update_candidate_count: i64,
    /// 无效行数。
    pub invalid_rows: i64,
    /// 脱敏行问题（最多 200 条）。
    pub issues: Vec<RowIssue>,
    /// 有效行计划项（按源文件行顺序）。
    pub items: Vec<AccountInitPlanItem>,
}

/// 统一包 `kind=import` 容错下缺类型账户行（强制用户逐条选择 0..7）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct MissingAccountKind {
    pub(crate) line: i64,
    pub(crate) name: String,
    pub(crate) opening_balance_cents: i64,
    pub(crate) include_in_net: bool,
}

/// 提交结果。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AccountInitReport {
    /// 当前账本 id。
    pub book_id: i64,
    /// 非空数据行数。
    pub total: i64,
    /// 本次新建数。
    pub created: i64,
    /// 本次显式更新数。
    pub updated: i64,
    /// 本次默认保持数。
    pub kept: i64,
    /// 拒绝时无效行数；成功为 0。
    pub invalid_rows: i64,
    /// 拒绝时脱敏行问题（最多 200 条）；成功为空。
    pub issues: Vec<RowIssue>,
}

struct MainCurrency {
    id: i64,
    code: String,
    name: String,
    decimals: i64,
}

#[derive(Debug, Clone)]
struct ParsedRow {
    line: i64,
    name: String,
    kind: i64,
    icon: String,
    opening_balance_cents: i64,
    limit_cents: i64,
    billing_date: i64,
    repay_date: i64,
    include_in_net: bool,
}

struct ValidRow {
    parsed: ParsedRow,
    existing: Option<Account>,
}

struct ScanResult {
    book: Book,
    main: MainCurrency,
    source_sha256: String,
    total: i64,
    invalid_rows: i64,
    issues: Vec<RowIssue>,
    valid_rows: Vec<ValidRow>,
    missing_kinds: Vec<MissingAccountKind>,
}

fn csv_err(code: &str, detail: &str) -> StorageError {
    StorageError::Invalid(format!("{ERR_PREFIX_CSV}{code}: {detail}"))
}

fn issue_reason(code: &str) -> &'static str {
    match code {
        "column_count" => "数据行列数不等于 9",
        "account_name_invalid" => "账户名称为空或包含非法字符",
        "account_dup_in_file" => "文件内账户名称重复",
        "account_type_invalid" => "账户类型不在允许范围",
        "account_icon_too_long" => "图标超过 64 个字符",
        CURRENCY_INVALID_CODE => "币种仅支持当前账本主币",
        "account_opening_invalid" => "期初余额格式非法或超出范围",
        "account_limit_invalid" => "信用卡额度格式非法或超出范围",
        "account_field_not_allowed" => "非信用卡账户不能填写额度或日期",
        "account_billing_date_invalid" => "账单日必须为 0 或 1 到 31",
        "account_repay_date_invalid" => "还款日必须为 0 或 1 到 31",
        "include_in_net_invalid" => "计入净资产仅允许留空、是或否",
        "account_ambiguous" => "当前账本存在多个同名存活账户",
        _ => "账户行校验失败",
    }
}

fn push_issue(issues: &mut Vec<RowIssue>, line: i64, code: &str) {
    if issues.len() < MAX_ISSUES {
        issues.push(RowIssue {
            line,
            code: code.to_string(),
            reason: issue_reason(code).to_string(),
        });
    }
}

fn load_main_currency(conn: &Connection, book: &Book) -> Result<MainCurrency, StorageError> {
    match CurrencyRepo::new(conn).get(book.currency_id) {
        Ok(cur) => Ok(MainCurrency {
            id: cur.id,
            code: cur.code.trim().to_string(),
            name: cur.name.trim().to_string(),
            decimals: cur.decimals,
        }),
        Err(StorageError::NotFound(..)) if book.currency_id == 0 => Ok(MainCurrency {
            id: 0,
            code: "CNY".to_string(),
            name: "人民币".to_string(),
            decimals: 2,
        }),
        Err(e) => Err(e),
    }
}

fn read_source_bytes(path: &Path) -> Result<Vec<u8>, StorageError> {
    let meta = std::fs::metadata(path).map_err(|_| csv_err("io", "读取账户初始化包失败"))?;
    if meta.len() > MAX_FILE_BYTES {
        return Err(csv_err("too_many_rows", "账户初始化包超过 64 MiB 上限"));
    }
    let bytes = std::fs::read(path).map_err(|_| csv_err("io", "读取账户初始化包失败"))?;
    if bytes.len() as u64 > MAX_FILE_BYTES {
        return Err(csv_err("too_many_rows", "账户初始化包超过 64 MiB 上限"));
    }
    Ok(bytes)
}

pub(crate) fn parse_source_rows(bytes: &[u8]) -> Result<Vec<(i64, Vec<String>)>, StorageError> {
    let text = std::str::from_utf8(bytes)
        .map_err(|_| csv_err("invalid_utf8", "账户初始化包须为 UTF-8 编码"))?;
    let records = crate::csvio::parse_csv_records_raw(text)?;
    let mut iter = records
        .into_iter()
        .filter(|(_, fields)| !fields.iter().all(|c| c.trim().is_empty()))
        .peekable();
    let Some((_, marker)) = iter.next() else {
        return Err(csv_err("invalid_header", "缺少 rstar-account-init-v1 标记"));
    };
    if marker.len() == 1 && marker[0] == FILE_MARKER {
        // 精确标记，继续检查表头。
    } else if marker.len() == 1 && marker[0].starts_with("#rstar-account-init-") {
        return Err(csv_err(
            "account_init_version_unsupported",
            "此账户初始化包版本需要新版 Rstar",
        ));
    } else {
        return Err(csv_err("invalid_header", "首行不是账户初始化包标记"));
    }
    let Some((_, header)) = iter.next() else {
        return Err(csv_err("invalid_header", "缺少账户初始化包表头"));
    };
    if header.len() != HEADERS.len()
        || header
            .iter()
            .zip(HEADERS.iter())
            .any(|(got, expected)| got != expected)
    {
        return Err(csv_err("invalid_header", "账户初始化包表头不匹配"));
    }
    let mut rows = Vec::new();
    for (line, fields) in iter {
        if fields.iter().all(|c| c.trim().is_empty()) {
            continue;
        }
        if rows.len() >= MAX_DATA_ROWS {
            return Err(csv_err(
                "too_many_rows",
                "账户初始化包数据行超过 2000 行上限",
            ));
        }
        rows.push((line, fields));
    }
    Ok(rows)
}

fn parse_opening_cents(raw: &str, decimals: i64) -> Option<i64> {
    let s = raw.trim();
    if s.is_empty() {
        return Some(0);
    }
    let (negative, body) = match s.strip_prefix('-') {
        Some(rest) => (true, rest),
        None => (false, s),
    };
    if body.is_empty() || body.starts_with('-') || body.starts_with('+') {
        return None;
    }
    let cents = parse_strict_amount_cents(body, decimals)?;
    Some(if negative { -cents } else { cents })
}

fn parse_limit_cents(raw: &str, decimals: i64) -> Option<i64> {
    let s = raw.trim();
    if s.is_empty() {
        return Some(0);
    }
    parse_strict_amount_cents(s, decimals)
}

fn parse_optional_day(raw: &str) -> Option<i64> {
    let s = raw.trim();
    if s.is_empty() {
        return Some(0);
    }
    if !s.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    let value: i64 = s.parse().ok()?;
    if value == 0 || (1..=31).contains(&value) {
        Some(value)
    } else {
        None
    }
}

fn parse_kind(raw: &str) -> Option<i64> {
    match raw.trim() {
        "现金" => Some(0),
        "储蓄卡" => Some(1),
        "信用卡" => Some(2),
        "净资产" => Some(3),
        "投资" => Some(4),
        "储值卡" => Some(5),
        "虚拟" => Some(6),
        "借款负债" => Some(7),
        _ => None,
    }
}

fn parse_row_fields_mode(
    line: i64,
    name: String,
    cells: &[String],
    main: &MainCurrency,
    allow_missing_kind: bool,
) -> Result<ParsedRow, &'static str> {
    let kind = match parse_kind(&cells[1]) {
        Some(k) => k,
        None if allow_missing_kind && cells[1].trim().is_empty() => -1,
        None => return Err("account_type_invalid"),
    };
    let icon = cells[2].trim().to_string();
    if icon.chars().count() > 64 {
        return Err("account_icon_too_long");
    }
    let currency_raw = cells[3].trim();
    if !currency_raw.is_empty()
        && !currency_raw.eq_ignore_ascii_case(main.code.trim())
        && currency_raw != main.name.trim()
    {
        return Err(CURRENCY_INVALID_CODE);
    }
    let opening_balance_cents =
        parse_opening_cents(&cells[4], main.decimals).ok_or("account_opening_invalid")?;
    let limit_cents = parse_limit_cents(&cells[5], main.decimals).ok_or("account_limit_invalid")?;
    let billing_date = parse_optional_day(&cells[6]).ok_or("account_billing_date_invalid")?;
    let repay_date = parse_optional_day(&cells[7]).ok_or("account_repay_date_invalid")?;
    if kind >= 0
        && kind != CREDIT_CARD_KIND
        && (limit_cents != 0 || billing_date != 0 || repay_date != 0)
    {
        return Err("account_field_not_allowed");
    }
    let include_in_net = match cells[8].trim() {
        "" | "是" => true,
        "否" => false,
        _ => return Err("include_in_net_invalid"),
    };
    Ok(ParsedRow {
        line,
        name,
        kind,
        icon,
        opening_balance_cents,
        limit_cents,
        billing_date,
        repay_date,
        include_in_net,
    })
}

#[allow(clippy::too_many_arguments)]
fn scan_rows_mode(
    conn: &Connection,
    book_id: i64,
    source_sha256: String,
    rows: &[(i64, Vec<String>)],
    compat_mode: bool,
    kind_overrides: &HashMap<String, i64>,
) -> Result<ScanResult, StorageError> {
    let book = BookRepo::new(conn).get(book_id)?;
    let main = load_main_currency(conn, &book)?;
    let accounts = AccountRepo::new(conn).list_by_book(book_id)?;
    let mut accounts_by_name: HashMap<String, Vec<Account>> = HashMap::new();
    for account in accounts {
        accounts_by_name
            .entry(account.name.trim().to_string())
            .or_default()
            .push(account);
    }

    let mut seen_names: HashSet<String> = HashSet::new();
    let mut issues = Vec::new();
    let mut invalid_rows: i64 = 0;
    let mut valid_rows = Vec::new();
    let mut missing_kinds = Vec::new();
    for (line, cells) in rows {
        let line = *line;
        if cells.len() != HEADERS.len() {
            push_issue(&mut issues, line, "column_count");
            invalid_rows += 1;
            continue;
        }
        let name = cells[0].trim().to_string();
        if name.is_empty() || name.contains('\0') {
            push_issue(&mut issues, line, "account_name_invalid");
            invalid_rows += 1;
            continue;
        }
        if !seen_names.insert(name.clone()) {
            push_issue(&mut issues, line, "account_dup_in_file");
            invalid_rows += 1;
            continue;
        }
        let mut parsed = match parse_row_fields_mode(line, name.clone(), cells, &main, compat_mode)
        {
            Ok(parsed) => parsed,
            Err(code) => {
                push_issue(&mut issues, line, code);
                invalid_rows += 1;
                continue;
            }
        };
        if parsed.kind < 0 {
            if let Some(&kind) = kind_overrides.get(&name) {
                if !(0..=7).contains(&kind) {
                    push_issue(&mut issues, line, "account_type_invalid");
                    invalid_rows += 1;
                    continue;
                }
                parsed.kind = kind;
                if kind != CREDIT_CARD_KIND
                    && (parsed.limit_cents != 0
                        || parsed.billing_date != 0
                        || parsed.repay_date != 0)
                {
                    push_issue(&mut issues, line, "account_field_not_allowed");
                    invalid_rows += 1;
                    continue;
                }
            } else {
                missing_kinds.push(MissingAccountKind {
                    line,
                    name: name.clone(),
                    opening_balance_cents: parsed.opening_balance_cents,
                    include_in_net: parsed.include_in_net,
                });
            }
        }
        let matches = accounts_by_name
            .get(&name)
            .map(Vec::as_slice)
            .unwrap_or(&[]);
        if matches.len() >= 2 {
            push_issue(&mut issues, line, "account_ambiguous");
            invalid_rows += 1;
            continue;
        }
        let existing = matches.first().cloned();
        if let Some(ref account) = existing {
            if account.currency_id != main.id {
                push_issue(&mut issues, line, CURRENCY_INVALID_CODE);
                invalid_rows += 1;
                continue;
            }
        }
        valid_rows.push(ValidRow { parsed, existing });
    }
    let total = i64::try_from(rows.len()).map_err(|_| StorageError::Invalid("行数溢出".into()))?;
    Ok(ScanResult {
        book,
        main,
        source_sha256,
        total,
        invalid_rows,
        issues,
        valid_rows,
        missing_kinds,
    })
}

fn scan_rows(
    conn: &Connection,
    book_id: i64,
    source_sha256: String,
    rows: &[(i64, Vec<String>)],
) -> Result<ScanResult, StorageError> {
    scan_rows_mode(conn, book_id, source_sha256, rows, false, &HashMap::new())
}

fn scan_path(conn: &Connection, book_id: i64, path: &Path) -> Result<ScanResult, StorageError> {
    let bytes = read_source_bytes(path)?;
    let rows = parse_source_rows(&bytes)?;
    scan_rows(conn, book_id, sha256_hex(&bytes), &rows)
}

fn preflight_from_scan(
    book_id: i64,
    scan: ScanResult,
) -> (AccountInitPreflight, Vec<MissingAccountKind>) {
    let mut create_count = 0i64;
    let mut update_candidate_count = 0i64;
    let mut items = Vec::with_capacity(scan.valid_rows.len());
    for row in &scan.valid_rows {
        let is_existing = row.existing.is_some();
        let action = if is_existing {
            update_candidate_count += 1;
            AccountInitAction::UpdateCandidate
        } else {
            create_count += 1;
            AccountInitAction::Create
        };
        items.push(AccountInitPlanItem {
            line: row.parsed.line,
            name: row.parsed.name.clone(),
            kind: row.parsed.kind,
            icon: row.parsed.icon.clone(),
            currency_code: scan.main.code.clone(),
            opening_balance_cents: row.parsed.opening_balance_cents,
            limit_cents: row.parsed.limit_cents,
            billing_date: row.parsed.billing_date,
            repay_date: row.parsed.repay_date,
            include_in_net: row.parsed.include_in_net,
            action,
            opening_ignored: is_existing,
        });
    }
    let preflight = AccountInitPreflight {
        book_id,
        book_name: scan.book.name,
        format_version: FORMAT_VERSION.to_string(),
        source_sha256: scan.source_sha256,
        total: scan.total,
        create_count,
        keep_count: 0,
        update_candidate_count,
        invalid_rows: scan.invalid_rows,
        issues: scan.issues,
        items,
    };
    (preflight, scan.missing_kinds)
}

/// 统一包账户成员预检：`compat_mode` 仅允许缺类型进入待选择列表。
pub(crate) fn account_init_preflight_bytes(
    conn: &Connection,
    book_id: i64,
    bytes: &[u8],
    compat_mode: bool,
) -> Result<(AccountInitPreflight, Vec<MissingAccountKind>), StorageError> {
    let rows = parse_source_rows(bytes)?;
    let scan = scan_rows_mode(
        conn,
        book_id,
        sha256_hex(bytes),
        &rows,
        compat_mode,
        &HashMap::new(),
    )?;
    Ok(preflight_from_scan(book_id, scan))
}

/// 只读预检账户初始化包（不写 DB/config）。
pub fn account_init_preflight(
    conn: &Connection,
    book_id: i64,
    path: &Path,
) -> Result<AccountInitPreflight, StorageError> {
    let scan = scan_path(conn, book_id, path)?;
    Ok(preflight_from_scan(book_id, scan).0)
}

fn validate_update_selection(
    valid_rows: &[ValidRow],
    update_existing_names: &[String],
) -> Result<HashSet<String>, StorageError> {
    let existing_names: HashSet<&str> = valid_rows
        .iter()
        .filter(|row| row.existing.is_some())
        .map(|row| row.parsed.name.as_str())
        .collect();
    let mut selected = HashSet::new();
    for raw in update_existing_names {
        let name = raw.trim();
        if name.is_empty() || !existing_names.contains(name) || !selected.insert(name.to_string()) {
            return Err(StorageError::Invalid(
                "update_selection_invalid: 更新名单只能包含不重复的有效已有账户名".into(),
            ));
        }
    }
    Ok(selected)
}

fn apply_update(account: &mut Account, row: &ParsedRow) {
    let is_credit = row.kind == CREDIT_CARD_KIND;
    account.kind = row.kind as i32;
    account.icon = (!row.icon.is_empty()).then(|| row.icon.clone());
    account.limit_cents = (is_credit && row.limit_cents > 0).then_some(row.limit_cents);
    account.billing_date =
        (is_credit && (1..=31).contains(&row.billing_date)).then_some(row.billing_date as i32);
    account.repay_date =
        (is_credit && (1..=31).contains(&row.repay_date)).then_some(row.repay_date as i32);
    account.include_in_net = row.include_in_net;
    account.billing_day_mode = 0;
    account.repay_day_type = Some(0);
}

fn new_account(book_id: i64, currency_id: i64, row: &ParsedRow, sort: i64) -> Account {
    let is_credit = row.kind == CREDIT_CARD_KIND;
    Account {
        book_id,
        kind: row.kind as i32,
        name: row.name.clone(),
        icon: (!row.icon.is_empty()).then(|| row.icon.clone()),
        currency_id,
        balance_cents: row.opening_balance_cents,
        opening_balance_cents: row.opening_balance_cents,
        limit_cents: (is_credit && row.limit_cents > 0).then_some(row.limit_cents),
        billing_date: (is_credit && (1..=31).contains(&row.billing_date))
            .then_some(row.billing_date as i32),
        repay_date: (is_credit && (1..=31).contains(&row.repay_date))
            .then_some(row.repay_date as i32),
        repay_day_type: Some(0),
        include_in_net: row.include_in_net,
        billing_day_mode: 0,
        sort,
        ..Default::default()
    }
}

fn apply_scan_in_tx(
    conn: &Connection,
    book_id: i64,
    scan: &ScanResult,
    update_existing_names: &[String],
) -> Result<AccountInitReport, StorageError> {
    for row in &scan.valid_rows {
        if row.parsed.kind < 0 {
            return Err(csv_err(
                "account_type_invalid",
                "账户类型缺失，须先选择有效类型",
            ));
        }
    }
    let selected = validate_update_selection(&scan.valid_rows, update_existing_names)?;
    let repo = AccountRepo::new(conn);
    let mut max_sort = repo
        .list_by_book(book_id)?
        .into_iter()
        .map(|account| account.sort)
        .max()
        .unwrap_or(0);
    let mut created = 0i64;
    let mut updated = 0i64;
    let mut kept = 0i64;
    for row in &scan.valid_rows {
        if let Some(existing) = &row.existing {
            if selected.contains(&row.parsed.name) {
                let mut account = existing.clone();
                apply_update(&mut account, &row.parsed);
                repo.update(&account)?;
                updated += 1;
            } else {
                kept += 1;
            }
        } else {
            max_sort = max_sort
                .checked_add(1)
                .ok_or_else(|| StorageError::Invalid("账户排序溢出".into()))?;
            let account = new_account(book_id, scan.main.id, &row.parsed, max_sort);
            repo.insert(&account)?;
            created += 1;
        }
    }
    Ok(AccountInitReport {
        book_id,
        total: scan.total,
        created,
        updated,
        kept,
        invalid_rows: 0,
        issues: Vec::new(),
    })
}

fn commit_bytes_inner(
    conn: &Connection,
    book_id: i64,
    bytes: &[u8],
    expected_source_sha256: &str,
    update_existing_names: &[String],
    compat_mode: bool,
    kind_overrides: &HashMap<String, i64>,
) -> Result<AccountInitReport, StorageError> {
    if sha256_hex(bytes) != expected_source_sha256 {
        return Err(StorageError::Invalid(
            "preflight_stale: 源文件已变化，请重新预检后再提交".into(),
        ));
    }
    let rows = parse_source_rows(bytes)?;
    let scan = scan_rows_mode(
        conn,
        book_id,
        sha256_hex(bytes),
        &rows,
        compat_mode,
        kind_overrides,
    )?;
    if scan.invalid_rows > 0 {
        return Ok(AccountInitReport {
            book_id,
            total: scan.total,
            created: 0,
            updated: 0,
            kept: 0,
            invalid_rows: scan.invalid_rows,
            issues: scan.issues,
        });
    }
    if scan.valid_rows.iter().any(|row| row.parsed.kind < 0) {
        return Err(csv_err(
            "account_type_invalid",
            "账户类型缺失，须先选择有效类型",
        ));
    }
    apply_scan_in_tx(conn, book_id, &scan, update_existing_names)
}

fn commit_inner(
    conn: &Connection,
    book_id: i64,
    path: &Path,
    expected_source_sha256: &str,
    update_existing_names: &[String],
) -> Result<AccountInitReport, StorageError> {
    let bytes = read_source_bytes(path)?;
    commit_bytes_inner(
        conn,
        book_id,
        &bytes,
        expected_source_sha256,
        update_existing_names,
        false,
        &HashMap::new(),
    )
}

/// 统一包账户成员提交（在调用方已开启的事务内应用，直接校验成员字节 SHA）。
pub(crate) fn account_init_commit_bytes(
    conn: &Connection,
    book_id: i64,
    bytes: &[u8],
    expected_source_sha256: &str,
    update_existing_names: &[String],
    compat_mode: bool,
    kind_overrides: &[(String, i64)],
) -> Result<AccountInitReport, StorageError> {
    let mut overrides = HashMap::new();
    for (name, kind) in kind_overrides {
        overrides.insert(name.trim().to_string(), *kind);
    }
    commit_bytes_inner(
        conn,
        book_id,
        bytes,
        expected_source_sha256,
        update_existing_names,
        compat_mode,
        &overrides,
    )
}

/// 单事务提交账户初始化包；行/属性问题返回 `Ok` 报告且零写入，文件/名单问题返回 `Err`。
pub fn account_init_commit(
    conn: &Connection,
    book_id: i64,
    path: &Path,
    expected_source_sha256: &str,
    update_existing_names: &[String],
) -> Result<AccountInitReport, StorageError> {
    if !conn.is_autocommit() {
        return commit_inner(
            conn,
            book_id,
            path,
            expected_source_sha256,
            update_existing_names,
        );
    }
    let tx = conn.unchecked_transaction()?;
    let report = commit_inner(
        &tx,
        book_id,
        path,
        expected_source_sha256,
        update_existing_names,
    )?;
    tx.commit()?;
    Ok(report)
}

fn kind_token(kind: i32) -> Option<&'static str> {
    match kind {
        0 => Some("现金"),
        1 => Some("储蓄卡"),
        2 => Some("信用卡"),
        3 => Some("净资产"),
        4 => Some("投资"),
        5 => Some("储值卡"),
        6 => Some("虚拟"),
        7 => Some("借款负债"),
        _ => None,
    }
}

fn account_csv_row(account: &Account, main: &MainCurrency) -> Result<String, StorageError> {
    let kind = i64::from(account.kind);
    let kind_text =
        kind_token(account.kind).ok_or_else(|| StorageError::Invalid("账户类型非法".into()))?;
    let is_credit = kind == CREDIT_CARD_KIND;
    let limit = if is_credit {
        account.limit_cents.filter(|v| *v > 0).unwrap_or(0)
    } else {
        0
    };
    let day = |value: Option<i32>| -> String {
        if is_credit {
            value
                .filter(|v| (1..=31).contains(v))
                .map(|v| v.to_string())
                .unwrap_or_default()
        } else {
            String::new()
        }
    };
    let fields = vec![
        account.name.clone(),
        kind_text.to_string(),
        account.icon.clone().unwrap_or_default(),
        main.code.clone(),
        format_amount_by_decimals(account.opening_balance_cents, main.decimals),
        if limit > 0 {
            format_amount_by_decimals(limit, main.decimals)
        } else {
            String::new()
        },
        day(account.billing_date),
        day(account.repay_date),
        if account.include_in_net {
            "是".to_string()
        } else {
            "否".to_string()
        },
    ];
    let mut out = fields
        .iter()
        .map(|f| csv_escape(f))
        .collect::<Vec<_>>()
        .join(",");
    out.push_str("\r\n");
    Ok(out)
}

/// 生成当前账本账户初始化包 CSV；存在非主币存活账户或 trim 后同名存活账户时零文件阻断。
///
/// 返回 `(CSV 文本, 数据行数)`。只读，不写 DB/config/批次；不含余额、id、卡号等字段。
/// 导出格式只写账本主币，故非主币存活账户必须先阻断；指向已软删账户/其他账本的
/// 币种差异不阻断。`books.currency_audit` 也可能由已删除的币种明细或汇率触发，
/// 不能代表当前存活账户的币种构成，这里只按存活账户行判断。
pub fn account_init_csv(conn: &Connection, book_id: i64) -> Result<(String, usize), StorageError> {
    let book = BookRepo::new(conn).get(book_id)?;
    let main = load_main_currency(conn, &book)?;
    let accounts = AccountRepo::new(conn).list_by_book(book_id)?;
    for account in &accounts {
        if account.currency_id != main.id {
            return Err(StorageError::Invalid(EXPORT_FOREIGN_CURRENCY.to_string()));
        }
    }
    let mut counts: HashMap<&str, usize> = HashMap::new();
    for account in &accounts {
        let key = account.name.trim();
        let count = counts.entry(key).or_insert(0);
        *count += 1;
        if *count >= 2 {
            return Err(StorageError::Invalid(EXPORT_DUPLICATE_NAME.to_string()));
        }
    }
    let mut out = String::new();
    out.push('\u{FEFF}');
    out.push_str(FILE_MARKER);
    out.push_str("\r\n");
    out.push_str(HEADER_LINE);
    out.push_str("\r\n");
    for account in &accounts {
        out.push_str(&account_csv_row(account, &main)?);
    }
    Ok((out, accounts.len()))
}
