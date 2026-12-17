//! CSV 导出/导入（WP-10a）：列格式对齐原 App 导入模板
//! （`reference/decoded/import.csv` 表头，见 docs/research/app-data-model.md 数据模型调研）。
//!
//! 列格式（v4，当前导出，14 列）：
//! `类型,日期,大类,小类,金额,账户,账户2,报销,备注,图片,币种,基准金额,原币金额,汇率x1000`；
//! 旧 v1（14 列）/v2（17 列）仅在角色/标签/商家三列全空时按原列位兼容导入；
//! v3（19 列）不支持，整文件拒 `CSV_ERR:v3_unsupported:`。
//! - 导出：账本全部未删明细 → UTF-8 BOM + 表头 + 数据行（Excel 友好，`\r\n` 行尾）；
//! - 导入：找到表头行后逐行解析 → `from=IMPORT(4)` 入库 → 涉及账户余额重算；
//!   异常行（类型/日期/金额/账户不合法）整行跳过并计数，不中断导入；
//! - 金额严格 i64 分 ↔ 十进制文本（至多 2 位小数），时间 i64 毫秒 UTC ↔
//!   本地 `YYYY-MM-DD HH:MM:SS`（ADR-8，`utc_offset_ms` 由调用方传入）。
//!
//! 注（沿 seed.rs 先例）：本模块的中文字符串常量是**数据交换格式**（必须与原 App
//! 模板逐字一致才能互导），不是 UI 文案；UI 文案归 `rstar-core::i18n`。
//!
//! 与原 App 的已知偏差（简单优先）：导入遇到不存在的小类不自动创建（留空分类）；
//! 图片/角色/标签三列不参与导出与导入（模板列保留为空）。
//!
//! 重复导入识别（ADR-0049）：以「账本 + 源文件摘要 + 列映射」为身份，首次成功
//! 导入后把身份与批次号写进 `configs`（无 schema 变更、随备份跨重启保留）；再次
//! 导入同一身份默认拒绝并报出既有批次，调用方可用 `allow_duplicate` 显式再导一次。

use std::collections::HashMap;
use std::path::Path;

use rusqlite::{Connection, OptionalExtension};
use sha2::{Digest, Sha256};

use rstar_core::currency::{
    convert_with_rate, round_div_half_up, MAX_CONVERT_AMOUNT_CENTS, MAX_RATE_E8, MAX_RATE_X1000,
};
use rstar_core::detail_type;
use rstar_core::source;

use crate::repo::account::AccountRepo;
use crate::repo::book::BookRepo;
use crate::repo::category::{CategoryMatch, CategoryRepo};
use crate::repo::config::ConfigRepo;
use crate::repo::currency::{Currency, CurrencyRepo};
use crate::repo::detail::{Detail, DetailRepo};
use crate::seed;
use crate::timeutil::{civil_from_days, days_from_civil, days_in_month, DAY_MS};
use crate::StorageError;

/// CSV 表头（v1，对齐原 App `import.csv` 模板数据区首行；仅 14 列）。
pub const HEADER: &str = "类型,日期,大类,小类,金额,账户,账户2,报销,备注,图片,角色,标签,币种,商家";

/// CSV 表头（v2，RP-03）：前 14 列与 v1 完全一致，追加基准金额/原币金额/记录汇率，
/// 保证外币往返不再二次换算。导入端按表头自动识别版本。
pub const HEADER_V2: &str =
    "类型,日期,大类,小类,金额,账户,账户2,报销,备注,图片,角色,标签,币种,商家,基准金额,原币金额,汇率x1000";

/// CSV 表头（v3）：第 13 列为 ISO 币种代码，汇率以 e8 与日期/来源记录。
/// v12 起不支持 v3 导入，仅用于识别并拒绝（`CSV_ERR:v3_unsupported:`）。
pub const HEADER_V3: &str = "类型,日期,大类,小类,金额,账户,账户2,报销,备注,图片,角色,标签,币种代码,商家,基准金额,原币金额,汇率e8,汇率日期,汇率来源";

/// CSV 表头（v4，当前导出，14 列）：删除角色/标签/商家三列。
pub const HEADER_V4: &str =
    "类型,日期,大类,小类,金额,账户,账户2,报销,备注,图片,币种,基准金额,原币金额,汇率x1000";

/// 错误码前缀：旧 CSV 已删除列（角色/标签/商家）含数据。
pub const ERR_LEGACY_REMOVED_COLUMNS: &str = "CSV_ERR:legacy_removed_columns:";
/// 错误码前缀：v3 CSV 不再支持。
pub const ERR_V3_UNSUPPORTED: &str = "CSV_ERR:v3_unsupported:";

/// CSV 行错误稳定键：币种无法匹配非删币种。
pub const REASON_CURRENCY_UNKNOWN: &str = "csv_currency_unknown";
/// CSV 行错误稳定键：币种已停用。
pub const REASON_CURRENCY_DISABLED: &str = "csv_currency_disabled";
/// CSV 行错误稳定键：币种小数位不支持（3 位或未知）。
pub const REASON_CURRENCY_DECIMALS_UNSUPPORTED: &str = "csv_currency_decimals_unsupported";
/// CSV 行错误稳定键：v1 文件出现外币行。
pub const REASON_V1_FOREIGN_CURRENCY: &str = "csv_v1_foreign_currency";
/// CSV 行错误稳定键：金额无法解析或超出允许范围。
pub const REASON_AMOUNT_OVERFLOW: &str = "csv_amount_overflow";
/// CSV 行错误稳定键：v2 无法由基准行判定来源主币。
pub const REASON_V2_SOURCE_BASE_UNKNOWN: &str = "csv_v2_source_base_unknown";
/// CSV 行错误稳定键：v2 来源主币与目标账本不一致。
pub const REASON_V2_SOURCE_BASE_MISMATCH: &str = "csv_v2_source_base_mismatch";
/// CSV 行错误稳定键：v2 基准行字段不一致。
pub const REASON_V2_BASE_ROW_INVALID: &str = "csv_v2_base_row_invalid";
/// CSV 行错误稳定键：v2 外币行字段不一致。
pub const REASON_V2_FOREIGN_ROW_INVALID: &str = "csv_v2_foreign_row_invalid";
/// CSV 行错误稳定键：v2 汇率列非法。
pub const REASON_V2_RATE_INVALID: &str = "csv_v2_rate_invalid";
/// CSV 行错误稳定键：v2 汇率与基准/原币金额不一致。
pub const REASON_V2_RATE_MISMATCH: &str = "csv_v2_rate_mismatch";
/// CSV 行错误稳定键：v2 有原币金额但基准金额为 0，无法恢复有效汇率。
pub const REASON_V2_RATE_UNDERFLOW: &str = "csv_v2_rate_underflow";
/// v3 纯函数行错误键：行结构不完整。
pub const REASON_V3_ROW_INVALID: &str = "csv_v3_row_invalid";
/// v3 纯函数行错误键：直记行字段不一致。
pub const REASON_V3_BASE_ROW_INVALID: &str = "csv_v3_base_row_invalid";
/// v3 纯函数行错误键：外币行字段不一致。
pub const REASON_V3_FOREIGN_ROW_INVALID: &str = "csv_v3_foreign_row_invalid";
/// v3 纯函数行错误键：汇率 e8 非法或越界。
pub const REASON_V3_RATE_INVALID: &str = "csv_v3_rate_invalid";
/// v3 纯函数行错误键：基准金额与 half-up 换算结果不等。
pub const REASON_V3_RATE_MISMATCH: &str = "csv_v3_rate_mismatch";
/// v3 纯函数行错误键：汇率日期格式非法。
pub const REASON_V3_RATE_DATE_INVALID: &str = "csv_v3_rate_date_invalid";
/// v3 纯函数行错误键：汇率来源不在值域内。
pub const REASON_V3_RATE_SOURCE_INVALID: &str = "csv_v3_rate_source_invalid";

/// UTF-8 BOM（Excel 中文兼容，WP-10a 要求）。
const BOM: char = '\u{FEFF}';

/// 数据行行尾（Excel 友好）。
const LINE_END: &str = "\r\n";

/// 一小时毫秒数。
const HOUR_MS: i64 = 3_600_000;
/// 一分钟毫秒数。
const MIN_MS: i64 = 60_000;
/// 一秒毫秒数。
const SEC_MS: i64 = 1_000;

// ---------- 导出 ----------

/// 导出某账本全部未删明细为 CSV 文本（含 BOM 与表头，返回明细行数）。
pub fn export_book_to_string(
    conn: &Connection,
    book_id: i64,
    utc_offset_ms: i64,
) -> Result<(String, usize), StorageError> {
    let rows = query_export_rows(conn, book_id)?;
    let mut out = String::from(BOM);
    out.push_str(HEADER_V4);
    out.push_str(LINE_END);
    for r in &rows {
        out.push_str(&build_row(r, utc_offset_ms));
        out.push_str(LINE_END);
    }
    Ok((out, rows.len()))
}

/// 导出到文件（UTF-8 带 BOM；返回明细行数）。
pub fn export_book_to_path(
    conn: &Connection,
    book_id: i64,
    utc_offset_ms: i64,
    path: &Path,
) -> Result<usize, StorageError> {
    let (content, n) = export_book_to_string(conn, book_id, utc_offset_ms)?;
    std::fs::write(path, content)?;
    Ok(n)
}

/// 按时间区间导出到文件（`start_ms`/`end_ms` 传 0 = 不限；返回明细行数）。
pub fn export_book_range_to_path(
    conn: &Connection,
    book_id: i64,
    start_ms: i64,
    end_ms: i64,
    utc_offset_ms: i64,
    path: &Path,
) -> Result<(usize, i64), StorageError> {
    let start = (start_ms > 0).then_some(start_ms);
    let end = (end_ms > 0).then_some(end_ms);
    let rows = query_export_rows_range(conn, book_id, start, end)?;
    let mut out = String::from(BOM);
    out.push_str(HEADER_V4);
    out.push_str(LINE_END);
    let mut sum = 0i64;
    for r in &rows {
        sum += r.amount_cents;
        out.push_str(&build_row(r, utc_offset_ms));
        out.push_str(LINE_END);
    }
    std::fs::write(path, out)?;
    Ok((rows.len(), sum))
}

/// 导出行数据（明细 + JOIN 出的名称快照）。
struct ExportRow {
    /// 账单类型
    detail_type: i32,
    /// 发生时间（毫秒 UTC）
    time_ms: i64,
    /// 基准币金额（分）
    amount_cents: i64,
    /// 报销状态（0无/1等待/2完成）
    bx_state: i32,
    /// 是否报销单
    is_reimburse: bool,
    /// 备注
    remark: Option<String>,
    /// 一级分类名
    group_name: Option<String>,
    /// 二级分类名
    category_name: Option<String>,
    /// 账户名
    account_name: Option<String>,
    /// 转账/借贷对方名
    target_name: Option<String>,
    /// 币种名
    currency_name: Option<String>,
    /// 原币金额（分；人民币为空）
    currency_amount_cents: Option<i64>,
    /// 记录汇率 ×1000
    currency_rate_x1000: i64,
}

/// 查询账本全部未删明细并 JOIN 出账户/分类/币种名称（专用查询，不改既有接口）。
fn query_export_rows(conn: &Connection, book_id: i64) -> Result<Vec<ExportRow>, StorageError> {
    query_export_rows_range(conn, book_id, None, None)
}

/// 导出时直记行（`currency_id=0`）应写入的币种名。
///
/// 按账本有效显示币种取名称：旧非 RMB 只读账本（`currency_id != 0 && audit == 1`）
/// 按 CNY 名称导出（与显示口径一致），其余按书主币名称；币种行缺失时 CNY 退化为
/// 固定名称，保证导出行仍可识别。
fn export_display_currency_name(conn: &Connection, book_id: i64) -> Result<String, StorageError> {
    let (currency_id, audit): (i64, i64) = conn.query_row(
        "SELECT currency_id, currency_audit FROM books WHERE id = ?1",
        [book_id],
        |r| Ok((r.get(0)?, r.get(1)?)),
    )?;
    let display_id = if currency_id != seed::RMB_ID && audit == 1 {
        seed::RMB_ID
    } else {
        currency_id
    };
    let name: Option<String> = conn
        .query_row(
            "SELECT name FROM currencies WHERE id = ?1",
            [display_id],
            |r| r.get(0),
        )
        .optional()?;
    let name = name.map(|n| n.trim().to_string()).unwrap_or_default();
    if name.is_empty() && display_id == seed::RMB_ID {
        Ok("人民币".to_string())
    } else {
        Ok(name)
    }
}

/// 按可选时间区间导出行（`None` = 不限；WP-23b 设备端按本月/今年导出）。
fn query_export_rows_range(
    conn: &Connection,
    book_id: i64,
    start_ms: Option<i64>,
    end_ms: Option<i64>,
) -> Result<Vec<ExportRow>, StorageError> {
    // 直记行（currency_id=0）不按 currencies.id=0 取名：非 RMB 账本应写书主币名，
    // 旧非 RMB 只读账本才按 CNY 名导出（与有效显示币种唯一口径一致）。
    let display_currency_name = export_display_currency_name(conn, book_id)?;
    let mut stmt = conn.prepare(
        "SELECT d.detail_type, d.time_ms, d.amount_cents, d.bx_state, d.is_reimburse,
                d.remark,
                g.name, c.name, a.name, t.name,
                CASE WHEN d.currency_id = 0 THEN ?4 ELSE cur.name END,
                d.currency_amount_cents,
                CASE WHEN d.currency_id = 0 THEN 1000 ELSE d.currency_rate_x1000 END
         FROM details d
         LEFT JOIN type_groups g ON g.id = d.group_id
         LEFT JOIN categories c  ON c.id = d.category_id
         LEFT JOIN accounts a    ON a.id = d.account_id
         LEFT JOIN accounts t    ON t.id = d.target_account_id
         LEFT JOIN currencies cur ON cur.id = d.currency_id
         WHERE d.book_id = ?1 AND d.deleted = 0
           AND (?2 IS NULL OR d.time_ms >= ?2)
           AND (?3 IS NULL OR d.time_ms < ?3)
         ORDER BY d.time_ms DESC, d.id DESC",
    )?;
    let rows = stmt.query_map(
        rusqlite::params![book_id, start_ms, end_ms, display_currency_name],
        |row| {
            Ok(ExportRow {
                detail_type: row.get(0)?,
                time_ms: row.get(1)?,
                amount_cents: row.get(2)?,
                bx_state: row.get(3)?,
                is_reimburse: row.get(4)?,
                remark: row.get(5)?,
                group_name: row.get(6)?,
                category_name: row.get(7)?,
                account_name: row.get(8)?,
                target_name: row.get(9)?,
                currency_name: row.get(10)?,
                currency_amount_cents: row.get(11)?,
                currency_rate_x1000: row.get(12)?,
            })
        },
    )?;
    Ok(rows.collect::<Result<Vec<_>, _>>()?)
}

/// 账单类型 → 模板「类型」列文本（系统类导出为「系统」，导入端会跳过该类行）。
fn type_to_str(detail_type: i32) -> &'static str {
    match detail_type {
        detail_type::EXPENSE => "支出",
        detail_type::INCOME => "收入",
        detail_type::TRANSFER => "转账",
        detail_type::BORROW => "借贷",
        _ => "系统",
    }
}

/// 报销状态 → 模板「报销」列文本（空 = 未标记）。
fn reimburse_to_str(bx_state: i32, is_reimburse: bool) -> &'static str {
    let _ = is_reimburse; // bx_state 为权威列；is_reimburse 仅作语义说明
    match bx_state {
        1 => "待报销",
        2 => "已报销",
        _ => "",
    }
}

/// 一行明细 → CSV 数据行（v4 共 14 列；时间列按本地时区偏移换算）。
///
/// 金额列（第 5 列）保持原币金额语义；另带基准金额/原币金额/记录汇率供往返。
/// 角色/标签/商家列已退场，不再导出。
fn build_row(r: &ExportRow, utc_offset_ms: i64) -> String {
    let display_amount = r.currency_amount_cents.unwrap_or(r.amount_cents);
    let fields = [
        type_to_str(r.detail_type).to_string(),
        format_datetime(r.time_ms, utc_offset_ms),
        r.group_name.clone().unwrap_or_default(),
        r.category_name.clone().unwrap_or_default(),
        cents_to_str(display_amount),
        r.account_name.clone().unwrap_or_default(),
        r.target_name.clone().unwrap_or_default(),
        reimburse_to_str(r.bx_state, r.is_reimburse).to_string(),
        r.remark.clone().unwrap_or_default(),
        String::new(), // 图片（不导出）
        r.currency_name.clone().unwrap_or_default(),
        cents_to_str(r.amount_cents), // 基准金额
        r.currency_amount_cents
            .map(cents_to_str)
            .unwrap_or_default(), // 原币金额
        r.currency_rate_x1000.to_string(), // 记录汇率 ×1000
    ];
    fields
        .iter()
        .map(|f| csv_escape(f))
        .collect::<Vec<_>>()
        .join(",")
}

// ---------- 纯文本工具（单测覆盖） ----------

/// i64 分 → 十进制文本（"1234" / "36.68" / "-5.5"）。
pub(crate) fn cents_to_str(cents: i64) -> String {
    let sign = if cents < 0 { "-" } else { "" };
    let abs = cents.unsigned_abs();
    let whole = abs / 100;
    let frac = abs % 100;
    if frac == 0 {
        format!("{sign}{whole}")
    } else if frac % 10 == 0 {
        format!("{sign}{whole}.{}", frac / 10)
    } else {
        format!("{sign}{whole}.{frac:02}")
    }
}

/// 十进制金额文本 → i64 分（至多 2 位小数；空/非法/负数/超 2 位小数 → None）。
pub(crate) fn parse_amount_cents(s: &str) -> Option<i64> {
    let s = s.trim();
    if s.is_empty() {
        return None;
    }
    let (int_part, frac_part) = match s.split_once('.') {
        Some((i, f)) => (i, f),
        None => (s, ""),
    };
    if int_part.is_empty() && frac_part.is_empty() {
        return None;
    }
    // 整数部分全数字（允许空如 ".5"）；不允许负号（金额方向由类型列决定）
    if !int_part.is_empty() && !int_part.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    if frac_part.len() > 2 || !frac_part.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    let whole: i64 = if int_part.is_empty() {
        0
    } else {
        int_part.parse().ok()?
    };
    let frac: i64 = match frac_part.len() {
        0 => 0,
        1 => frac_part.parse::<i64>().ok()? * 10,
        _ => frac_part.parse().ok()?,
    };
    whole.checked_mul(100)?.checked_add(frac)
}

/// UTC 毫秒 → 本地 `YYYY-MM-DD HH:MM:SS`（`offset_ms` = 本地相对 UTC 偏移）。
pub(crate) fn format_datetime(ms: i64, offset_ms: i64) -> String {
    let local = ms + offset_ms;
    let days = local.div_euclid(DAY_MS);
    let rem = local.rem_euclid(DAY_MS);
    let (y, m, d) = civil_from_days(days);
    let hour = rem / HOUR_MS;
    let minute = (rem % HOUR_MS) / MIN_MS;
    let sec = (rem % MIN_MS) / SEC_MS;
    format!("{y:04}-{m:02}-{d:02} {hour:02}:{minute:02}:{sec:02}")
}

/// 本地日期时间文本 → UTC 毫秒（兼容 `-`/`/` 分隔与省略时间部分；非法 → None）。
pub(crate) fn parse_datetime(s: &str, offset_ms: i64) -> Option<i64> {
    let s = s.trim().replace('/', "-");
    let mut parts = s.split_whitespace();
    let date = parts.next()?;
    let time = parts.next();
    let mut dp = date.split('-');
    let y: i32 = dp.next()?.parse().ok()?;
    let m: u32 = dp.next()?.parse().ok()?;
    let d: u32 = dp.next()?.parse().ok()?;
    if !(1..=12).contains(&m) || d < 1 || d > days_in_month(y, m) {
        return None;
    }
    let day_ms = days_from_civil(y, m, d) * DAY_MS;
    let (h, mi, sec) = match time {
        None => (0, 0, 0),
        Some(t) => {
            let mut tp = t.split(':');
            let h: i64 = tp.next()?.parse().ok()?;
            let mi: i64 = tp.next()?.parse().ok()?;
            let sec: i64 = match tp.next() {
                Some(v) => v.parse().ok()?,
                None => 0,
            };
            (h, mi, sec)
        }
    };
    if h > 23 || mi > 59 || sec > 59 {
        return None;
    }
    Some(day_ms + h * HOUR_MS + mi * MIN_MS + sec * SEC_MS - offset_ms)
}

/// 字段转义：含逗号/引号/换行时加双引号包裹并翻倍内部引号。
pub(crate) fn csv_escape(field: &str) -> String {
    if field.contains(',') || field.contains('"') || field.contains('\n') || field.contains('\r') {
        format!("\"{}\"", field.replace('"', "\"\""))
    } else {
        field.to_string()
    }
}

/// 单行 CSV → 字段列表（支持双引号包裹与 `""` 转义；容忍行尾 `\r\n`/`\n`）。
pub(crate) fn split_csv_line(line: &str) -> Vec<String> {
    let line = line.trim_end_matches(['\r', '\n']);
    let mut fields = Vec::new();
    let mut cur = String::new();
    let mut in_quotes = false;
    let mut chars = line.chars().peekable();
    while let Some(c) = chars.next() {
        if in_quotes {
            if c == '"' {
                // "" 转义或结束引号
                if chars.peek() == Some(&'"') {
                    cur.push('"');
                    chars.next();
                } else {
                    in_quotes = false;
                }
            } else {
                cur.push(c);
            }
        } else {
            match c {
                '"' => in_quotes = true,
                ',' => {
                    fields.push(std::mem::take(&mut cur));
                }
                _ => cur.push(c),
            }
        }
    }
    fields.push(cur);
    fields
}

/// 模板选填占位「/」视为空。
fn normalize_field(s: &str) -> &str {
    let t = s.trim();
    if t == "/" {
        ""
    } else {
        t
    }
}

// ---------- 导入 ----------

/// 单行导入失败（1-based 原始文件行号 + 原因）。
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct RowIssue {
    /// 原始文件行号（1-based，含模板前置说明行）
    pub line: usize,
    /// 稳定错误码（空 = 通用/无稳定码）
    pub code: String,
    /// 未入库原因（不包含原始金额/备注等敏感内容）
    pub reason: String,
}

/// 导入结果报告。
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct ImportReport {
    /// 数据区总行数（不含表头与空行）
    pub total: usize,
    /// 成功入库行数
    pub imported: usize,
    /// 异常跳过行数
    pub skipped: usize,
    /// 本次导入批次 id（0/None = 未记录；用于批次撤销）
    pub batch_id: Option<i64>,
    /// 逐行失败明细（最多保留 200 条，避免异常文件撑爆内存）
    pub issues: Vec<RowIssue>,
    /// 跳过的旧成员分摊记录数
    pub skipped_member_split_count: i64,
    /// 丢弃的标签/标签关联计数
    pub dropped_tags_count: i64,
    /// 丢弃的商家/商家关联计数
    pub dropped_shops_count: i64,
}

/// 把物理行拼成逻辑 CSV 记录：引号内的换行属于同一字段，不断行。
///
/// 返回 `(记录起始物理行号 0-based, 记录原文)`。只做分块，字段级解析仍由
/// [`split_csv_line`] 完成（它已处理 `""` 转义与引号内换行）。
fn collect_csv_records<'a>(
    segments: impl Iterator<Item = (usize, &'a str)>,
) -> Vec<(usize, String)> {
    let mut records = Vec::new();
    let mut buf = String::new();
    let mut start = 0usize;
    let mut started = false;
    let mut in_quotes = false;
    for (idx, segment) in segments {
        if started {
            buf.push('\n');
        } else {
            start = idx;
            started = true;
        }
        buf.push_str(segment);
        for ch in segment.chars() {
            if ch == '"' {
                in_quotes = !in_quotes;
            }
        }
        if !in_quotes {
            // 记录在此结束：末尾的 `\r` 是 CRLF 分隔符，不属于字段值。
            if buf.ends_with('\r') {
                buf.pop();
            }
            started = false;
            let record = std::mem::take(&mut buf);
            if !record.trim().is_empty() {
                records.push((start, record));
            }
        }
    }
    if !buf.trim().is_empty() {
        records.push((start, buf));
    }
    records
}

/// 导入身份摘要：源文件内容 + 列映射（无映射导入时只有内容）。
///
/// 同一账本下摘要相同 = 同一份文件按同一映射导入。列映射参与摘要，所以用户
/// 调整映射后重导不会被误判成重复；文件内容任何改动（含备注/金额）都会换摘要。
fn import_fingerprint(content: &str, mapping: Option<&CsvColumnMapping>) -> String {
    let mut hasher = Sha256::new();
    hasher.update(b"rstar-import-v1\n");
    if let Some(m) = mapping {
        // 字段顺序即结构体定义顺序；用 0x1f 分隔，避免不同组合拼出同一串。
        for field in [
            &m.detail_type,
            &m.date,
            &m.group,
            &m.category,
            &m.amount,
            &m.account,
            &m.target_account,
            &m.reimburse,
            &m.remark,
            &m.currency,
            &m.base_amount,
            &m.original_amount,
            &m.rate,
        ] {
            hasher.update(field.trim().as_bytes());
            hasher.update([0x1f]);
        }
    }
    hasher.update(b"\n");
    hasher.update(content.as_bytes());
    hasher
        .finalize()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}

/// 既有的同身份导入批次（默认拒绝重复导入时用于报错文案）。
struct PreviousImport {
    batch_id: i64,
    file_name: String,
    created_ms: i64,
    imported: i64,
}

/// 查同一账本下同摘要的既有批次（只认已完成且未撤销的批次）。
fn find_previous_import(
    conn: &Connection,
    book_id: i64,
    identity_key: &str,
) -> Result<Option<PreviousImport>, StorageError> {
    let Some(raw) = ConfigRepo::new(conn).get(identity_key)? else {
        return Ok(None);
    };
    let Ok(batch_id) = raw.trim().parse::<i64>() else {
        // 配置被手改/迁移残留：当作没有记录，不影响正常导入。
        return Ok(None);
    };
    let found = conn.query_row(
        "SELECT file_name, created_ms, imported FROM import_batches
         WHERE id = ?1 AND book_id = ?2 AND deleted = 0 AND status = 1",
        rusqlite::params![batch_id, book_id],
        |r| {
            Ok(PreviousImport {
                batch_id,
                file_name: r.get(0)?,
                created_ms: r.get(1)?,
                imported: r.get(2)?,
            })
        },
    );
    match found {
        Ok(p) => Ok(Some(p)),
        Err(rusqlite::Error::QueryReturnedNoRows) => Ok(None),
        Err(e) => Err(e.into()),
    }
}

/// 从 CSV 文本导入到账本（from=IMPORT；返回报告）。
///
/// 文本导入不记录文件身份（调用方没有「源文件」概念，允许同内容多次导入）；
/// 文件与列映射导入见 [`import_book_from_path`] / [`import_book_from_mapped_str`]。
/// 找不到表头行 → [`StorageError::Invalid`]；异常行整行跳过不中断。
pub fn import_book_from_str(
    conn: &Connection,
    book_id: i64,
    utc_offset_ms: i64,
    content: &str,
    now_ms: i64,
) -> Result<ImportReport, StorageError> {
    import_book_from_str_meta(
        conn,
        book_id,
        utc_offset_ms,
        content,
        now_ms,
        "csv",
        "",
        None,
        None,
        None,
        None,
        true,
    )
}

/// 带批次元数据的文本导入（文件导入用；`source` 如 `csv`，`file_name` 原样记录）。
///
/// `fingerprint = Some(..)` 时登记导入身份；同一身份已有未撤销的已完成批次且
/// `allow_duplicate = false` 时在写入前拒绝，避免双击或重启重试多建一批。
#[allow(clippy::too_many_arguments)]
fn import_book_from_str_meta(
    conn: &Connection,
    book_id: i64,
    utc_offset_ms: i64,
    content: &str,
    now_ms: i64,
    source: &str,
    file_name: &str,
    // 记录序号 → 源文件起始物理行（0-based）；映射导入时用于把报错换算回源文件。
    line_map: Option<&[usize]>,
    // 记录序号 → 跳过原因；适配器已判定该行「业务上不该入库」时，报告里给具体原因。
    row_reasons: Option<&[String]>,
    // 记录序号 → 行级唯一键（订单号）；非空时与库内未删除行去重。
    row_keys: Option<&[String]>,
    fingerprint: Option<&str>,
    allow_duplicate: bool,
) -> Result<ImportReport, StorageError> {
    ensure_book(conn, book_id)?;
    let identity_key = fingerprint.map(|fp| format!("import_fp:{book_id}:{fp}"));
    if let Some(key) = identity_key.as_deref() {
        if !allow_duplicate {
            if let Some(prev) = find_previous_import(conn, book_id, key)? {
                let when = format_datetime(prev.created_ms, utc_offset_ms);
                let name = if prev.file_name.trim().is_empty() {
                    "未命名文件"
                } else {
                    prev.file_name.as_str()
                };
                return Err(StorageError::Invalid(format!(
                    "重复导入：{name} 已于 {when} 导入（批次 #{id}，{n} 行）；如确需再导入一次，请选择「仍要导入」",
                    id = prev.batch_id,
                    n = prev.imported
                )));
            }
        }
    }
    // 表头定位：其前为模板说明段（原 App 模板带大段指引文字），其后为数据区。
    let (header_idx, header_kind) = content
        .lines()
        .enumerate()
        .find_map(|(i, l)| {
            let t = l.trim().trim_start_matches(BOM);
            if t == HEADER_V4 {
                Some((i, 4u8))
            } else if t == HEADER_V2 {
                Some((i, 2u8))
            } else if t == HEADER_V3 {
                Some((i, 3u8))
            } else if t == HEADER {
                Some((i, 1u8))
            } else {
                None
            }
        })
        .ok_or_else(|| StorageError::Invalid("CSV 缺少表头行".into()))?;
    if header_kind == 3 {
        return Err(StorageError::Invalid(format!(
            "{ERR_V3_UNSUPPORTED} 当前版本不支持 CSV v3，请用当前版本重新导出后再导入"
        )));
    }
    let v4 = header_kind == 4;
    let v2 = header_kind == 2 || v4;
    // 记录级切分：备注里的换行在导出时被引号包裹，不能按物理行拆成两条。
    let data_records = collect_csv_records(content.split('\n').enumerate().skip(header_idx + 1));
    // 旧格式预扫描：角色/标签/商家三列任一非空 → 整文件拒绝
    let legacy_cols: &[usize] = if v4 { &[] } else { &[10, 11, 13] };
    if !legacy_cols.is_empty() {
        for (_, record) in &data_records {
            let fields = split_csv_line(record);
            for &col in legacy_cols {
                if let Some(value) = fields.get(col) {
                    if !normalize_field(value).is_empty() {
                        return Err(StorageError::Invalid(format!(
                            "{ERR_LEGACY_REMOVED_COLUMNS} 旧版 CSV 的角色/标签/商家列包含数据，当前版本不再支持"
                        )));
                    }
                }
            }
        }
    }
    // 统一成内部 v2 17 列布局供 parse_row 使用
    let normalized_records: Vec<(usize, Vec<String>)> = if v4 || v2 {
        data_records
            .iter()
            .map(|(line_idx, record)| {
                let fields = split_csv_line(record);
                let at = |i: usize| fields.get(i).cloned().unwrap_or_default();
                let mapped = if v4 {
                    vec![
                        at(0),
                        at(1),
                        at(2),
                        at(3),
                        at(4),
                        at(5),
                        at(6),
                        at(7),
                        at(8),
                        String::new(),
                        String::new(),
                        String::new(),
                        at(10),
                        String::new(),
                        at(11),
                        at(12),
                        at(13),
                    ]
                } else {
                    fields
                };
                (*line_idx, mapped)
            })
            .collect()
    } else {
        data_records
            .iter()
            .map(|(line_idx, record)| (*line_idx, split_csv_line(record)))
            .collect()
    };
    let mut report = ImportReport {
        total: normalized_records.len(),
        ..Default::default()
    };
    // 名称 → id 映射一次性构建（账户）；分类按行内类型列查询
    let accounts: HashMap<String, i64> = AccountRepo::new(conn)
        .list_by_book(book_id)?
        .into_iter()
        .map(|a| (a.name, a.id))
        .collect();
    let book = BookRepo::new(conn).get(book_id)?;
    let ctx = ImportCurrencyCtx::load(conn, book.currency_id)?;
    let record_fields = &normalized_records;
    let source_base_id = if v2 {
        ctx.detect_v2_source_base(record_fields)
    } else {
        None
    };
    let c_repo = CategoryRepo::new(conn);
    let mut touched_accounts: Vec<i64> = Vec::new();
    let tx = conn.unchecked_transaction()?;
    tx.execute(
        "INSERT INTO import_batches(book_id, source, file_name, created_ms, total, imported, skipped, status)
         VALUES (?1, ?2, ?3, ?4, ?5, 0, 0, 0)",
        rusqlite::params![
            book_id,
            source,
            file_name,
            now_ms,
            i64::try_from(report.total).unwrap_or(0)
        ],
    )?;
    let batch_id = tx.last_insert_rowid();
    report.batch_id = Some(batch_id);
    // 身份键随批次同事务写入：导入失败回滚时不会留下「已导入」记录。
    if let Some(key) = identity_key.as_deref() {
        ConfigRepo::new(&tx).set_i64(key, batch_id)?;
    }
    for (record_idx, (line_idx, fields)) in record_fields.iter().enumerate() {
        // 行级去重：同一订单号已在本账本（未删除）时跳过；撤销导入后允许再导。
        let row_key = row_keys
            .and_then(|k| k.get(record_idx))
            .map(|s| s.trim())
            .filter(|s| !s.is_empty())
            .map(str::to_string);
        if let Some(key) = row_key.as_deref() {
            let dup: bool = tx.query_row(
                "SELECT EXISTS(SELECT 1 FROM details
                   WHERE book_id = ?1 AND import_row_key = ?2 AND deleted = 0)",
                rusqlite::params![book_id, key],
                |r| r.get(0),
            )?;
            if dup {
                report.skipped += 1;
                if report.issues.len() < 200 {
                    let source_line = line_map
                        .and_then(|m| m.get(record_idx).copied())
                        .unwrap_or(*line_idx);
                    report.issues.push(RowIssue {
                        line: source_line + 1,
                        code: "duplicate_row".into(),
                        reason: format!("订单号已导入：{key}"),
                    });
                }
                continue;
            }
        }
        let parsed = match parse_row(
            fields,
            utc_offset_ms,
            &accounts,
            &ctx,
            book_id,
            &c_repo,
            v2,
            source_base_id,
        )? {
            RowOutcome::Import(p) => p,
            RowOutcome::Skip(key) => {
                report.skipped += 1;
                if report.issues.len() < 200 {
                    let source_line = line_map
                        .and_then(|m| m.get(record_idx).copied())
                        .unwrap_or(*line_idx);
                    let (code, reason) = match key {
                        Some(key) => (key.to_string(), key.to_string()),
                        None => {
                            let reason = row_reasons
                                .and_then(|r| r.get(record_idx))
                                .map(|s| s.trim())
                                .filter(|s| !s.is_empty())
                                .map(str::to_string)
                                .unwrap_or_else(|| {
                                    "无法解析类型/日期/金额，或账户/分类/币种不一致".into()
                                });
                            (String::new(), reason)
                        }
                    };
                    report.issues.push(RowIssue {
                        line: source_line + 1,
                        code,
                        reason,
                    });
                }
                continue;
            }
        };
        let detail = Detail {
            book_id,
            detail_type: parsed.detail_type,
            from_src: source::IMPORT,
            time_ms: parsed.time_ms,
            amount_cents: parsed.amount_cents,
            currency_id: parsed.currency_id,
            currency_amount_cents: parsed.currency_amount_cents,
            currency_rate_x1000: parsed.currency_rate_x1000,
            group_id: parsed.group_id,
            category_id: parsed.category_id,
            account_id: Some(parsed.account_id),
            target_account_id: parsed.target_account_id,
            remark: (!parsed.remark.is_empty()).then_some(parsed.remark.clone()),
            bx_state: parsed.bx_state,
            is_reimburse: parsed.bx_state != 0,
            is_pre: parsed.is_pre,
            last_update_ms: now_ms,
            import_batch_id: Some(batch_id),
            import_row_key: row_key,
            ..Default::default()
        };
        let row_id = DetailRepo::new(&tx).insert(&detail)?;
        DetailRepo::new(&tx).set_currency_snapshot(
            row_id,
            parsed.currency_rate_e8,
            "",
            parsed.currency_rate_source,
            parsed.currency_rate_est,
        )?;
        for id in [Some(parsed.account_id), parsed.target_account_id]
            .into_iter()
            .flatten()
        {
            if !touched_accounts.contains(&id) {
                touched_accounts.push(id);
            }
        }
        report.imported += 1;
    }
    tx.execute(
        "UPDATE import_batches SET imported = ?1, skipped = ?2, status = 1 WHERE id = ?3",
        rusqlite::params![
            i64::try_from(report.imported).unwrap_or(0),
            i64::try_from(report.skipped).unwrap_or(0),
            batch_id
        ],
    )?;
    // 余额与批次、明细同事务：重算失败则整批回滚，不能留下「导入成功但余额未更新」。
    let a_repo = AccountRepo::new(&tx);
    for id in touched_accounts {
        a_repo.recalc_balance(id)?;
    }
    tx.commit()?;
    Ok(report)
}

/// OLE2/CFB 复合文档签名（Excel 97-2003 `.xls`、旧版 Office 文档）。
const OLE2_SIGNATURE: [u8; 8] = [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1];

/// 按字节读取 CSV 文本，并把「选错文件」与「编码不对」说清楚。
///
/// 文本通道只接受 UTF-8 文本。用户若误选 `.xls`/`.xlsx` 等二进制文档，按文件
/// 魔数直接给出可操作的提示；其余非 UTF-8 内容也明确报编码问题，不能退化成
/// [`std::io::Error`] 的 `stream did not contain valid UTF-8`（那会把「选错文件」
/// 伪装成文件系统故障）。
pub fn read_csv_text(path: &Path) -> Result<String, StorageError> {
    let bytes = std::fs::read(path)?;
    if bytes.starts_with(&OLE2_SIGNATURE) {
        return Err(StorageError::Invalid(
            "这不是 CSV 文本文件（看起来是 Excel 97-2003 .xls）；若为小星导出，请用「从小星导入」"
                .into(),
        ));
    }
    if bytes.starts_with(b"PK\x03\x04")
        || bytes.starts_with(b"PK\x05\x06")
        || bytes.starts_with(b"PK\x07\x08")
    {
        return Err(StorageError::Invalid(
            "这不是 CSV 文本文件（看起来是 ZIP 压缩包或 .xlsx）；若为小星导入的图片包，请用「从小星导入」"
                .into(),
        ));
    }
    String::from_utf8(bytes).map_err(|_| {
        StorageError::Invalid(
            "这不是 UTF-8 文本文件，无法按 CSV 解析；请确认选择的是 CSV 文件".into(),
        )
    })
}

/// 从 CSV 文件导入（读取失败/缺表头 → 错误）。
///
/// 默认拒绝同一账本下「同文件内容」的重复导入；`allow_duplicate = true` 是用户
/// 在提示后显式确认再次导入的入口，两次会各建一个批次，均可分别撤销。
pub fn import_book_from_path(
    conn: &Connection,
    book_id: i64,
    utc_offset_ms: i64,
    path: &Path,
    now_ms: i64,
) -> Result<ImportReport, StorageError> {
    import_book_from_path_with(conn, book_id, utc_offset_ms, path, now_ms, false)
}

/// 带「允许重复」开关的文件导入（桥接层用）。
pub fn import_book_from_path_with(
    conn: &Connection,
    book_id: i64,
    utc_offset_ms: i64,
    path: &Path,
    now_ms: i64,
    allow_duplicate: bool,
) -> Result<ImportReport, StorageError> {
    let content = read_csv_text(path)?;
    let file_name = path
        .file_name()
        .map(|s| s.to_string_lossy().to_string())
        .unwrap_or_default();
    import_book_from_str_meta(
        conn,
        book_id,
        utc_offset_ms,
        &content,
        now_ms,
        "csv",
        &file_name,
        None,
        None,
        None,
        Some(&import_fingerprint(&content, None)),
        allow_duplicate,
    )
}

/// 通用 CSV 列映射：值都是源文件表头名（空串 = 不使用该列）。
///
/// 必需：`detail_type`/`date`/`amount`/`account`；其余为空时按默认值处理。
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct CsvColumnMapping {
    /// 类型列（支出/收入/转账/借入/借出等）
    pub detail_type: String,
    /// 日期列
    pub date: String,
    /// 大类列
    pub group: String,
    /// 小类/分类列
    pub category: String,
    /// 金额列（外币时为原币金额）
    pub amount: String,
    /// 账户列
    pub account: String,
    /// 对方账户列（转账必填）
    pub target_account: String,
    /// 报销状态列
    pub reimburse: String,
    /// 备注列
    pub remark: String,
    /// 币种列
    pub currency: String,
    /// 基准金额列（外币）
    pub base_amount: String,
    /// 原币金额列（外币）
    pub original_amount: String,
    /// 汇率 ×1000 列（外币）
    pub rate: String,
}

/// 读取 CSV 表头：返回 `(0-based 表头行号, 列名)`。
///
/// 取第一条含至少 2 列的非空行（忽略 UTF-8 BOM）；调用方据此让用户映射列。
pub fn preview_csv_columns(content: &str) -> Result<(usize, Vec<String>), StorageError> {
    for (idx, line) in content.lines().enumerate() {
        let text = line.trim().trim_start_matches(BOM);
        if text.is_empty() {
            continue;
        }
        let columns: Vec<String> = split_csv_line(text)
            .into_iter()
            .map(|c| c.trim().to_string())
            .collect();
        if columns.len() >= 2 {
            return Ok((idx, columns));
        }
    }
    Err(StorageError::Invalid("CSV 缺少表头行".into()))
}

/// 表头名 → 列下标（先精确、再忽略 ASCII 大小写）。
fn header_pos(headers: &[String], name: &str) -> Option<usize> {
    let name = name.trim();
    if name.is_empty() {
        return None;
    }
    headers.iter().position(|h| h.trim() == name).or_else(|| {
        headers
            .iter()
            .position(|h| h.trim().eq_ignore_ascii_case(name))
    })
}

/// 按列映射导入 CSV 文本。
///
/// 内部把源文件转换成标准 v2 行后复用 [`import_book_from_str_meta`] 的校验/批次
/// 逻辑；返回的 [`RowIssue.line`] 已换算回源文件行号。导入身份 = 源文件内容 +
/// 列映射，所以同一文件换映射重导不算重复。
pub fn import_book_from_mapped_str(
    conn: &Connection,
    book_id: i64,
    utc_offset_ms: i64,
    content: &str,
    mapping: &CsvColumnMapping,
    now_ms: i64,
    source: &str,
    file_name: &str,
) -> Result<ImportReport, StorageError> {
    import_book_from_mapped_str_with(
        conn,
        book_id,
        utc_offset_ms,
        content,
        mapping,
        now_ms,
        source,
        file_name,
        false,
    )
}

/// 带「允许重复」开关的映射导入（桥接层用）。
#[allow(clippy::too_many_arguments)]
pub fn import_book_from_mapped_str_with(
    conn: &Connection,
    book_id: i64,
    utc_offset_ms: i64,
    content: &str,
    mapping: &CsvColumnMapping,
    now_ms: i64,
    source: &str,
    file_name: &str,
    allow_duplicate: bool,
) -> Result<ImportReport, StorageError> {
    let (header_idx, headers) = preview_csv_columns(content)?;
    for (label, name) in [
        ("类型", &mapping.detail_type),
        ("日期", &mapping.date),
        ("金额", &mapping.amount),
        ("账户", &mapping.account),
    ] {
        if name.trim().is_empty() {
            return Err(StorageError::Invalid(format!("请选择{label}列")));
        }
        if header_pos(&headers, name).is_none() {
            return Err(StorageError::Invalid(format!(
                "表头中找不到{label}列：{name}"
            )));
        }
    }
    if headers.iter().any(|h| h.trim() == HEADER_V3) {
        return Err(StorageError::Invalid(format!(
            "{ERR_V3_UNSUPPORTED} 当前版本不支持 CSV v3，请用当前版本重新导出后再导入"
        )));
    }
    let records = collect_csv_records(content.split('\n').enumerate().skip(header_idx + 1));
    // 原始 CSV 若含旧列（角色/标签/商家）且任一非空，整文件拒绝
    let legacy_header_idx: Vec<usize> = headers
        .iter()
        .enumerate()
        .filter(|(_, h)| matches!(h.trim(), "角色" | "标签" | "商家"))
        .map(|(i, _)| i)
        .collect();
    if !legacy_header_idx.is_empty() {
        for (_, record) in &records {
            let fields = split_csv_line(record);
            for &col in &legacy_header_idx {
                if let Some(value) = fields.get(col) {
                    if !normalize_field(value).is_empty() {
                        return Err(StorageError::Invalid(format!(
                            "{ERR_LEGACY_REMOVED_COLUMNS} 旧版 CSV 的角色/标签/商家列包含数据，当前版本不再支持"
                        )));
                    }
                }
            }
        }
    }
    let mut generated = String::from(HEADER_V4);
    generated.push_str(LINE_END);
    let mut source_lines: Vec<usize> = Vec::with_capacity(records.len());
    for (line_idx, record) in &records {
        source_lines.push(*line_idx);
        let fields = split_csv_line(record);
        let pick = |name: &str| -> String {
            header_pos(&headers, name)
                .and_then(|i| fields.get(i))
                .cloned()
                .unwrap_or_default()
        };
        // 纯本币文件常只映射一列金额：未映射基准/原币列时把金额同时作为
        // 基准金额（基准行要求第 5/11 列一致），外币文件仍需显式映射三列。
        let amount_value = pick(&mapping.amount);
        let base_value =
            if mapping.base_amount.trim().is_empty() && mapping.original_amount.trim().is_empty() {
                amount_value.clone()
            } else {
                pick(&mapping.base_amount)
            };
        let row = [
            pick(&mapping.detail_type),
            pick(&mapping.date),
            pick(&mapping.group),
            pick(&mapping.category),
            amount_value,
            pick(&mapping.account),
            pick(&mapping.target_account),
            pick(&mapping.reimburse),
            pick(&mapping.remark),
            String::new(),
            pick(&mapping.currency),
            base_value,
            pick(&mapping.original_amount),
            pick(&mapping.rate),
        ];
        let escaped: Vec<String> = row.iter().map(|f| csv_escape(f)).collect();
        generated.push_str(&escaped.join(","));
        generated.push_str(LINE_END);
    }
    let report = import_book_from_str_meta(
        conn,
        book_id,
        utc_offset_ms,
        &generated,
        now_ms,
        source,
        file_name,
        Some(&source_lines),
        None,
        None,
        Some(&import_fingerprint(content, Some(mapping))),
        allow_duplicate,
    )?;
    Ok(report)
}

/// 支付宝账单表头别名（App 内导出与网页版导出列名不同，按别名逐个尝试）。
const ALIPAY_HEADER_DATE: &[&str] = &["交易时间", "交易创建时间", "付款时间"];
const ALIPAY_HEADER_TYPE: &[&str] = &["收/支", "收支"];
const ALIPAY_HEADER_AMOUNT: &[&str] = &["金额（元）", "金额(元)", "金额"];
const ALIPAY_HEADER_ACCOUNT: &[&str] = &["收/付款方式", "付款方式", "收付款方式"];
const ALIPAY_HEADER_STATUS: &[&str] = &["交易状态"];
const ALIPAY_HEADER_REMARK: &[&str] = &["商品说明", "商品名称"];
const ALIPAY_HEADER_ORDER: &[&str] = &["交易订单号", "交易号"];
const ALIPAY_HEADER_PARTY: &[&str] = &["交易对方"];

/// 在表头里按别名找列（先精确、再忽略大小写）。
fn alipay_col(headers: &[String], aliases: &[&str]) -> Option<usize> {
    aliases.iter().find_map(|a| header_pos(headers, a))
}

/// 金额文本清洗：去掉币种符号、千分位与方向符号，方向由「收/支」列决定。
fn alipay_amount(raw: &str) -> String {
    raw.chars()
        .filter(|c| !matches!(c, '¥' | '￥' | ',' | '，' | '+' | '-' | ' ' | '\u{00a0}'))
        .collect()
}

/// 支付宝账单 CSV 导入（from=IMPORT）。
///
/// 支付宝导出文件前几行是「账号/起止日期」等说明，表头按「交易时间+收/支+金额」
/// 自动定位；`不计收支`、非 `交易成功` 的行按业务规则跳过并在报告里给出原因。
/// 收/付款方式能对上账户名就用该账户，对不上（如「余额宝」「花呗」未建账）回落到
/// 调用方指定的兜底账户，避免整行丢失。
pub fn import_alipay_csv_from_str(
    conn: &Connection,
    book_id: i64,
    utc_offset_ms: i64,
    content: &str,
    fallback_account_id: i64,
    now_ms: i64,
    file_name: &str,
) -> Result<ImportReport, StorageError> {
    import_alipay_csv_from_str_with(
        conn,
        book_id,
        utc_offset_ms,
        content,
        fallback_account_id,
        now_ms,
        file_name,
        false,
    )
}

/// 带「允许重复」开关的支付宝账单导入（桥接层用）。
#[allow(clippy::too_many_arguments)]
pub fn import_alipay_csv_from_str_with(
    conn: &Connection,
    book_id: i64,
    utc_offset_ms: i64,
    content: &str,
    fallback_account_id: i64,
    now_ms: i64,
    file_name: &str,
    allow_duplicate: bool,
) -> Result<ImportReport, StorageError> {
    let book = BookRepo::new(conn).get(book_id)?;
    if book.currency_id != seed::RMB_ID {
        return Err(StorageError::Invalid(
            "支付宝账单以人民币记账，当前账本主币种不是人民币；请切换账本或改用「CSV 列映射」导入"
                .into(),
        ));
    }
    let accounts = AccountRepo::new(conn).list_by_book(book_id)?;
    let fallback = accounts
        .iter()
        .find(|a| a.id == fallback_account_id)
        .ok_or_else(|| StorageError::Invalid("兜底账户不属于当前账本".into()))?;
    // 表头可能在第 3~6 行（前面是账号/日期说明），只认同时含三列必需字段的行。
    let mut header: Option<(usize, Vec<String>)> = None;
    for (idx, line) in content.lines().enumerate() {
        let text = line.trim().trim_start_matches(BOM);
        if text.is_empty() {
            continue;
        }
        let cols: Vec<String> = split_csv_line(text)
            .into_iter()
            .map(|c| c.trim().trim_start_matches(BOM).to_string())
            .collect();
        if cols.len() >= 4
            && alipay_col(&cols, ALIPAY_HEADER_DATE).is_some()
            && alipay_col(&cols, ALIPAY_HEADER_TYPE).is_some()
            && alipay_col(&cols, ALIPAY_HEADER_AMOUNT).is_some()
        {
            header = Some((idx, cols));
            break;
        }
    }
    let Some((header_idx, headers)) = header else {
        return Err(StorageError::Invalid(
            "未识别到支付宝账单表头（需要「交易时间」「收/支」「金额」列）".into(),
        ));
    };
    let date_col = alipay_col(&headers, ALIPAY_HEADER_DATE).unwrap_or(0);
    let type_col = alipay_col(&headers, ALIPAY_HEADER_TYPE).unwrap_or(0);
    let amount_col = alipay_col(&headers, ALIPAY_HEADER_AMOUNT).unwrap_or(0);
    let account_col = alipay_col(&headers, ALIPAY_HEADER_ACCOUNT);
    let status_col = alipay_col(&headers, ALIPAY_HEADER_STATUS);
    let remark_col = alipay_col(&headers, ALIPAY_HEADER_REMARK);
    let order_col = alipay_col(&headers, ALIPAY_HEADER_ORDER);
    let party_col = alipay_col(&headers, ALIPAY_HEADER_PARTY);
    let records = collect_csv_records(content.split('\n').enumerate().skip(header_idx + 1));
    let mut generated = String::from(HEADER_V4);
    generated.push_str(LINE_END);
    let mut source_lines: Vec<usize> = Vec::with_capacity(records.len());
    let mut reasons: Vec<String> = Vec::with_capacity(records.len());
    let mut row_keys: Vec<String> = Vec::with_capacity(records.len());
    for (line_idx, record) in &records {
        source_lines.push(*line_idx);
        let fields = split_csv_line(record);
        let at = |i: usize| -> String {
            fields
                .get(i)
                .map(|s| s.trim().to_string())
                .unwrap_or_default()
        };
        let raw_type = at(type_col);
        let raw_status = status_col.map(at).unwrap_or_default();
        let raw_date = at(date_col);
        let raw_amount = at(amount_col);
        let raw_account = account_col.map(at).unwrap_or_default();
        let raw_remark = remark_col.map(at).unwrap_or_default();
        let raw_party = party_col.map(at).unwrap_or_default();
        // 业务过滤优先于解析：支付宝流水里「不计收支」（转账/理财/还款）与
        // 退款/关闭交易不是本账本的收支，直接跳过并说明原因。
        // 交易对方列按退场口径忽略（不写商家）。
        let refund_text = [raw_status.as_str(), raw_remark.as_str(), raw_party.as_str()]
            .iter()
            .any(|s| s.contains("退款") || s.contains("退回"));
        let reason = if raw_type.is_empty() {
            Some("缺少收/支".to_string())
        } else if raw_type == "不计收支" {
            Some("不计收支".to_string())
        } else if refund_text {
            Some("退款".to_string())
        } else if raw_type != "支出" && raw_type != "收入" {
            Some(format!("未知收/支类型：{raw_type}"))
        } else if !raw_status.is_empty() && raw_status != "交易成功" {
            Some(format!("交易状态：{raw_status}"))
        } else if raw_date.is_empty() || parse_datetime(&raw_date, utc_offset_ms).is_none() {
            Some("日期无法解析".to_string())
        } else if alipay_amount(&raw_amount).is_empty()
            || parse_amount_cents(&alipay_amount(&raw_amount)).is_none()
        {
            Some("金额无法解析".to_string())
        } else {
            None
        };
        if let Some(reason) = reason {
            reasons.push(reason);
            row_keys.push(String::new());
            // 占位行必须非空，否则会被 collect_csv_records 跳过、导致行号错位。
            let mut skip = vec![String::new(); 14];
            skip[0] = "__skip__".into();
            let escaped: Vec<String> = skip.iter().map(|f| csv_escape(f)).collect();
            generated.push_str(&escaped.join(","));
            generated.push_str(LINE_END);
            continue;
        }
        reasons.push(String::new());
        // 订单号做行级去重键；账单导出总带交易号/交易订单号，缺失时不猜测。
        let raw_order = order_col.map(at).unwrap_or_default();
        row_keys.push(if raw_order.is_empty() {
            String::new()
        } else {
            format!("alipay:{raw_order}")
        });
        // 账户：精确名 → 包含匹配 → 兜底账户（收/付款方式常带卡号后缀）。
        let matched = if raw_account.is_empty() {
            None
        } else {
            accounts.iter().find(|a| a.name == raw_account).or_else(|| {
                accounts.iter().find(|a| {
                    !a.name.is_empty()
                        && (raw_account.contains(a.name.as_str())
                            || a.name.contains(raw_account.as_str()))
                })
            })
        };
        let account_name = matched.unwrap_or(fallback).name.clone();
        let cleaned_amount = alipay_amount(&raw_amount);
        let row = [
            raw_type,
            raw_date,
            String::new(),
            String::new(),
            cleaned_amount.clone(),
            account_name,
            String::new(),
            String::new(),
            remark_col.map(at).unwrap_or_default(),
            String::new(),
            String::new(),
            cleaned_amount,
            String::new(),
            String::new(),
        ];
        let escaped: Vec<String> = row.iter().map(|f| csv_escape(f)).collect();
        generated.push_str(&escaped.join(","));
        generated.push_str(LINE_END);
    }
    import_book_from_str_meta(
        conn,
        book_id,
        utc_offset_ms,
        &generated,
        now_ms,
        "alipay",
        file_name,
        Some(&source_lines),
        Some(&reasons),
        Some(&row_keys),
        Some(&import_fingerprint(content, None)),
        allow_duplicate,
    )
}

/// 一次撤销需要处理的派生关系。
#[derive(Default)]
struct UndoPlan {
    /// 需要软删的有效行（批次原单、拆分子单、合并结果）。
    to_delete: Vec<i64>,
    /// 混合来源合并里属于其他来源、应恢复为有效单的原单。
    to_restore: Vec<i64>,
}

impl UndoPlan {
    fn push_delete(&mut self, id: i64) {
        if !self.to_delete.contains(&id) {
            self.to_delete.push(id);
        }
    }

    fn push_restore(&mut self, id: i64) {
        if !self.to_restore.contains(&id) {
            self.to_restore.push(id);
        }
    }
}

/// 沿「原单 → 合并结果 / 拆分父子」收集撤销影响面。
///
/// 合并结果只记「来源 → 结果」一个方向，所以必须从批次原单出发反查；不能
/// 用 `merged_into_id IN (批次原单)` 匹配（方向相反，永远空集）。混合来源的
/// 合并在结果金额与来源合计一致时拆回：本批原单随批次移除，其他原单恢复有效。
fn plan_undo_batch(
    conn: &Connection,
    batch_id: i64,
    seed_ids: &[i64],
    book_id: i64,
) -> Result<UndoPlan, StorageError> {
    let d_repo = DetailRepo::new(conn);
    let mut plan = UndoPlan::default();
    let mut seen: Vec<i64> = Vec::new();
    let mut results_seen: Vec<i64> = Vec::new();
    let mut stack: Vec<i64> = seed_ids.to_vec();
    while let Some(id) = stack.pop() {
        if seen.contains(&id) {
            continue;
        }
        seen.push(id);
        let row = d_repo.get(id)?;
        // 批次原单自身（未因拆分/合并退出有效账）也随批次软删。
        if !row.deleted {
            plan.push_delete(id);
        }

        // 拆分派生的子单不带批次号，但必须随父单一起撤销。
        {
            let mut stmt = conn.prepare(
                "SELECT id FROM details
                 WHERE split_parent_id = ?1 AND deleted = 0 AND book_id = ?2",
            )?;
            let children = stmt
                .query_map(rusqlite::params![id, book_id], |r| r.get::<_, i64>(0))?
                .collect::<Result<Vec<_>, _>>()?;
            for child in children {
                plan.push_delete(child);
                stack.push(child);
            }
        }

        let Some(result_id) = row.merged_into_id else {
            continue;
        };
        if results_seen.contains(&result_id) {
            continue;
        }
        results_seen.push(result_id);
        let result = d_repo.get(result_id)?;
        let sources = d_repo.list_merge_sources(result_id)?;
        if sources.is_empty() {
            return Err(StorageError::Invalid(
                "合并结果缺少来源，无法撤销本次导入".into(),
            ));
        }
        let sum = sources
            .iter()
            .try_fold(0i64, |acc, s| acc.checked_add(s.amount_cents))
            .ok_or_else(|| StorageError::Invalid("合并金额溢出".into()))?;
        let all_from_batch = sources.iter().all(|s| s.import_batch_id == Some(batch_id));
        if all_from_batch {
            if !result.deleted {
                plan.push_delete(result_id);
                stack.push(result_id);
            }
            continue;
        }
        // 混合来源：结果必须仍是当时生成的形态，才能按来源拆回。
        if result.deleted
            || sum != result.amount_cents
            || result.refund_amount_cents.unwrap_or(0) != 0
            || result.is_pre
            || !d_repo.list_refunds(result_id)?.is_empty()
            || !d_repo.list_combo_group(result_id)?.is_empty()
        {
            return Err(StorageError::Invalid(
                "合并结果已被修改，无法无损撤销本次导入".into(),
            ));
        }
        for s in &sources {
            if s.import_batch_id == Some(batch_id) {
                continue;
            }
            if s.deleted && s.merged_into_id == Some(result_id) && s.split_parent_id.is_none() {
                plan.push_restore(s.id);
            } else {
                return Err(StorageError::Invalid(
                    "合并来源不可无损拆回，无法撤销本次导入".into(),
                ));
            }
        }
        plan.push_delete(result_id);
        stack.push(result_id);
    }
    Ok(plan)
}

/// 撤销一次导入批次（软删该批次明细与其拆分/合并派生行，并重算余额）。
///
/// 返回软删的明细行数；批次不属于该账本 / 已撤销 → 错误。
pub fn undo_import_batch(
    conn: &Connection,
    book_id: i64,
    batch_id: i64,
) -> Result<usize, StorageError> {
    let batch_book: i64 = conn
        .query_row(
            "SELECT book_id FROM import_batches WHERE id = ?1 AND deleted = 0",
            [batch_id],
            |row| row.get(0),
        )
        .map_err(|_| StorageError::Invalid("导入批次不存在或已撤销".into()))?;
    if batch_book != book_id {
        return Err(StorageError::Invalid("导入批次不属于当前账本".into()));
    }
    let seed_ids: Vec<i64> = {
        let mut stmt = conn.prepare(
            "SELECT id FROM details
             WHERE book_id = ?1 AND import_batch_id = ?2
             ORDER BY id",
        )?;
        let rows = stmt.query_map(rusqlite::params![book_id, batch_id], |row| {
            row.get::<_, i64>(0)
        })?;
        rows.collect::<Result<Vec<_>, _>>()?
    };
    if seed_ids.is_empty() {
        return Err(StorageError::Invalid("导入批次没有明细".into()));
    }
    let plan = plan_undo_batch(conn, batch_id, &seed_ids, book_id)?;

    let tx = conn.unchecked_transaction()?;
    let mut accounts: Vec<i64> = Vec::new();
    {
        let push_accounts = |id: i64, accounts: &mut Vec<i64>| -> Result<(), StorageError> {
            let row = DetailRepo::new(&tx).get(id)?;
            for a in [row.account_id, row.target_account_id, row.refund_account_id]
                .into_iter()
                .flatten()
            {
                if !accounts.contains(&a) {
                    accounts.push(a);
                }
            }
            Ok(())
        };
        for id in &plan.to_delete {
            push_accounts(*id, &mut accounts)?;
        }
        for id in &plan.to_restore {
            push_accounts(*id, &mut accounts)?;
        }
    }
    for id in &plan.to_delete {
        tx.execute(
            "UPDATE details SET deleted = 1 WHERE id = ?1 AND deleted = 0",
            [id],
        )?;
    }
    for id in &plan.to_restore {
        tx.execute(
            "UPDATE details SET deleted = 0, merged_into_id = NULL
             WHERE id = ?1 AND deleted = 1",
            [id],
        )?;
    }
    tx.execute(
        "UPDATE import_batches SET status = 2, deleted = 1 WHERE id = ?1",
        [batch_id],
    )?;
    // 余额与批次状态、有效行同事务：失败回滚，避免「撤销成功但余额仍旧」。
    let a_repo = AccountRepo::new(&tx);
    for id in accounts {
        a_repo.recalc_balance(id)?;
    }
    tx.commit()?;
    Ok(plan.to_delete.len())
}

/// 单行解析结果。
struct ParsedRow {
    /// 账单类型
    detail_type: i32,
    /// 发生时间（毫秒 UTC）
    time_ms: i64,
    /// 基准币金额（分）
    amount_cents: i64,
    /// 币种 id
    currency_id: i64,
    /// 原币金额（分；非人民币时记录）
    currency_amount_cents: Option<i64>,
    /// 汇率 ×1000
    currency_rate_x1000: i64,
    /// 原币 → 账本主币 e8 快照
    currency_rate_e8: i64,
    /// 快照来源
    currency_rate_source: &'static str,
    /// 快照估算标记
    currency_rate_est: bool,
    /// 一级分类 id
    group_id: Option<i64>,
    /// 二级分类 id
    category_id: Option<i64>,
    /// 账户 id
    account_id: i64,
    /// 转账/借贷对方账户 id
    target_account_id: Option<i64>,
    /// 报销状态
    bx_state: i32,
    /// 预付标记（应付款/应收款）
    is_pre: bool,
    /// 备注
    remark: String,
}

/// 单行解析结果：入库行或跳过（稳定错误键；None = 通用说明）。
enum RowOutcome {
    Import(ParsedRow),
    Skip(Option<&'static str>),
}

/// 行内币种解析上下文（账本主币 + 全部未删币种）。
struct ImportCurrencyCtx {
    base: Currency,
    currencies: Vec<Currency>,
}

impl ImportCurrencyCtx {
    fn load(conn: &Connection, base_id: i64) -> Result<Self, StorageError> {
        let currencies = CurrencyRepo::new(conn).list_all()?;
        let base = match currencies.iter().find(|c| c.id == base_id) {
            Some(c) => c.clone(),
            None => match CurrencyRepo::new(conn).get(base_id) {
                Ok(c) => c,
                Err(StorageError::NotFound(..)) if base_id == seed::RMB_ID => Currency {
                    id: seed::RMB_ID,
                    code: "CNY".to_string(),
                    name: "人民币".to_string(),
                    enabled: true,
                    decimals: 2,
                    ..Default::default()
                },
                Err(e) => return Err(e),
            },
        };
        Ok(Self { base, currencies })
    }

    fn resolve_currency<'a>(&'a self, raw: &str) -> Result<&'a Currency, &'static str> {
        let trimmed = normalize_field(raw).trim();
        let found = if trimmed.is_empty() {
            Some(&self.base)
        } else {
            self.currencies
                .iter()
                .find(|c| c.code.eq_ignore_ascii_case(trimmed))
                .or_else(|| self.currencies.iter().find(|c| c.name == trimmed))
        };
        let Some(c) = found else {
            return Err(REASON_CURRENCY_UNKNOWN);
        };
        validate_row_currency(c)?;
        Ok(c)
    }

    /// 第一遍：识别 v2 基准行（第 16 列原币金额为空）并求唯一来源主币。
    ///
    /// 无基准行、多币种或任一基准行币种不可解析 → None（最保守，跨主币拒绝）。
    fn detect_v2_source_base(&self, records: &[(usize, Vec<String>)]) -> Option<i64> {
        let mut found_any = false;
        let mut common: Option<i64> = None;
        for (_, fields) in records {
            if fields.len() < 17 {
                continue;
            }
            if !normalize_field(&fields[15]).trim().is_empty() {
                continue;
            }
            found_any = true;
            let Ok(currency) = self.resolve_currency(&fields[12]) else {
                return None;
            };
            match common {
                None => common = Some(currency.id),
                Some(id) if id == currency.id => {}
                Some(_) => return None,
            }
        }
        if found_any {
            common
        } else {
            None
        }
    }
}

/// 行内币种必须未删、启用、小数位 0/2 且已知。
fn validate_row_currency(c: &Currency) -> Result<(), &'static str> {
    if c.deleted {
        return Err(REASON_CURRENCY_UNKNOWN);
    }
    if !c.enabled {
        return Err(REASON_CURRENCY_DISABLED);
    }
    if c.decimals_unknown || (c.decimals != 0 && c.decimals != 2) {
        return Err(REASON_CURRENCY_DECIMALS_UNSUPPORTED);
    }
    Ok(())
}

/// 金额单元格 → i64 分；空串/非法/负数/超出 `MAX_CONVERT_AMOUNT_CENTS` 均拒绝。
fn parse_checked_cents(raw: &str) -> Result<i64, &'static str> {
    let Some(cents) = parse_amount_cents(raw) else {
        return Err(REASON_AMOUNT_OVERFLOW);
    };
    if cents > MAX_CONVERT_AMOUNT_CENTS {
        return Err(REASON_AMOUNT_OVERFLOW);
    }
    Ok(cents)
}

/// 可选金额单元格：空（含模板占位 `/`）→ None，否则按 [`parse_checked_cents`] 校验。
fn parse_optional_cents(raw: &str) -> Result<Option<i64>, &'static str> {
    let trimmed = normalize_field(raw).trim();
    if trimmed.is_empty() {
        Ok(None)
    } else {
        parse_checked_cents(trimmed).map(Some)
    }
}

/// 单行币种/金额/快照部分（v1/v2 共用解析结果）。
struct RowCurrencyPart {
    amount_cents: i64,
    currency_id: i64,
    currency_amount_cents: Option<i64>,
    currency_rate_x1000: i64,
    currency_rate_e8: i64,
    currency_rate_source: &'static str,
    currency_rate_est: bool,
}

/// v1 行：仅接受账本主币；写 identity 快照，不再按当前汇率换算外币。
fn parse_v1_currency(
    fields: &[String],
    ctx: &ImportCurrencyCtx,
) -> Result<RowCurrencyPart, &'static str> {
    let f = |i: usize| normalize_field(&fields[i]);
    let currency = ctx.resolve_currency(f(12))?;
    if currency.id != ctx.base.id {
        return Err(REASON_V1_FOREIGN_CURRENCY);
    }
    let cents = parse_checked_cents(f(4))?;
    Ok(RowCurrencyPart {
        amount_cents: cents,
        currency_id: seed::RMB_ID,
        currency_amount_cents: None,
        currency_rate_x1000: 1000,
        currency_rate_e8: 100_000_000,
        currency_rate_source: "identity",
        currency_rate_est: false,
    })
}

/// v2 行：按来源主币判定 + 基准金额权威 + 推导容差校验 + csv_v2 快照。
fn parse_v2_currency(
    fields: &[String],
    ctx: &ImportCurrencyCtx,
    source_base_id: Option<i64>,
) -> Result<RowCurrencyPart, &'static str> {
    let f = |i: usize| normalize_field(&fields[i]);
    let orig_raw = f(15).trim();
    if orig_raw.is_empty() {
        // 基准行（直记）：币种解析必须成功且与账本主币一致。
        let currency = ctx.resolve_currency(f(12))?;
        if source_base_id != Some(ctx.base.id) || currency.id != ctx.base.id {
            return Err(REASON_V2_SOURCE_BASE_MISMATCH);
        }
        let c5 = parse_optional_cents(f(4))?;
        let base = parse_optional_cents(f(14))?;
        let (Some(c5), Some(base)) = (c5, base) else {
            return Err(REASON_V2_BASE_ROW_INVALID);
        };
        if c5 != base {
            return Err(REASON_V2_BASE_ROW_INVALID);
        }
        let rate_raw = f(16).trim();
        if !rate_raw.is_empty() && rate_raw != "1000" {
            return Err(REASON_V2_BASE_ROW_INVALID);
        }
        return Ok(RowCurrencyPart {
            amount_cents: base,
            currency_id: seed::RMB_ID,
            currency_amount_cents: None,
            currency_rate_x1000: 1000,
            currency_rate_e8: 100_000_000,
            currency_rate_source: "identity",
            currency_rate_est: false,
        });
    }

    // 外币行：先判来源主币，再校验行内币种/金额/汇率。
    match source_base_id {
        None => return Err(REASON_V2_SOURCE_BASE_UNKNOWN),
        Some(s) if s != ctx.base.id => return Err(REASON_V2_SOURCE_BASE_MISMATCH),
        Some(_) => {}
    }
    let currency = ctx.resolve_currency(f(12))?;
    if currency.id == ctx.base.id {
        return Err(REASON_V2_FOREIGN_ROW_INVALID);
    }
    let orig = parse_checked_cents(orig_raw)?;
    let Some(base) = parse_optional_cents(f(14))? else {
        return Err(REASON_V2_FOREIGN_ROW_INVALID);
    };
    if let Some(v) = parse_optional_cents(f(4))? {
        if v != orig {
            return Err(REASON_V2_FOREIGN_ROW_INVALID);
        }
    }
    let rate_raw = f(16).trim();
    if rate_raw.is_empty() || !rate_raw.bytes().all(|b| b.is_ascii_digit()) {
        return Err(REASON_V2_RATE_INVALID);
    }
    let Ok(rate) = rate_raw.parse::<i64>() else {
        return Err(REASON_V2_RATE_INVALID);
    };
    if !(0..=MAX_RATE_X1000).contains(&rate) {
        return Err(REASON_V2_RATE_INVALID);
    }
    let rate_e8 = if orig == 0 {
        if base != 0 {
            return Err(REASON_V2_FOREIGN_ROW_INVALID);
        }
        let e8 = if rate > 0 {
            rate.checked_mul(100_000).ok_or(REASON_V2_RATE_INVALID)?
        } else {
            100_000_000
        };
        if !(1..=MAX_RATE_E8).contains(&e8) {
            return Err(REASON_V2_RATE_INVALID);
        }
        e8
    } else if base == 0 {
        return Err(REASON_V2_RATE_UNDERFLOW);
    } else {
        let base_scaled = i128::from(base)
            .checked_mul(1000)
            .ok_or(REASON_V2_RATE_MISMATCH)?;
        let orig_scaled = i128::from(orig)
            .checked_mul(i128::from(rate))
            .ok_or(REASON_V2_RATE_MISMATCH)?;
        let diff_milli = base_scaled
            .checked_sub(orig_scaled)
            .and_then(|v| v.checked_abs())
            .ok_or(REASON_V2_RATE_MISMATCH)?;
        let tol_cents: i128 = if ctx.base.decimals == 0 { 100 } else { 1 };
        let lhs = diff_milli
            .checked_mul(1_000_000)
            .ok_or(REASON_V2_RATE_MISMATCH)?;
        let rhs = i128::from(orig)
            .checked_mul(500_005)
            .and_then(|v| v.checked_add(tol_cents * 1_000_000_000))
            .ok_or(REASON_V2_RATE_MISMATCH)?;
        if lhs > rhs {
            return Err(REASON_V2_RATE_MISMATCH);
        }
        let numer = i128::from(base)
            .checked_mul(100_000_000)
            .ok_or(REASON_V2_RATE_MISMATCH)?;
        let e8 = round_div_half_up(numer, i128::from(orig)).map_err(|_| REASON_V2_RATE_MISMATCH)?;
        if !(1..=MAX_RATE_E8).contains(&e8) {
            return Err(REASON_V2_RATE_MISMATCH);
        }
        e8
    };
    Ok(RowCurrencyPart {
        amount_cents: base,
        currency_id: currency.id,
        currency_amount_cents: Some(orig),
        currency_rate_x1000: rate,
        currency_rate_e8: rate_e8,
        currency_rate_source: "csv_v2",
        currency_rate_est: true,
    })
}

/// 模板「类型」列 → 账单类型（应付款/应收款 = 预付支出/收入；未知 → None）。
fn parse_type(s: &str) -> Option<(i32, bool)> {
    match s {
        "支出" => Some((detail_type::EXPENSE, false)),
        "应付款" => Some((detail_type::EXPENSE, true)),
        "收入" => Some((detail_type::INCOME, false)),
        "应收款" => Some((detail_type::INCOME, true)),
        "转账" => Some((detail_type::TRANSFER, false)),
        "借贷" => Some((detail_type::BORROW, false)),
        _ => None,
    }
}

/// 报销列 → bx_state（未知文本 → None 视为异常行）。
fn parse_reimburse(s: &str) -> Option<i32> {
    match s {
        "" => Some(0),
        "待报销" => Some(1),
        "已报销" => Some(2),
        _ => None,
    }
}

/// 解析一行数据：字段不足/类型日期账户分类不合法 → 通用跳过；
/// 币种/金额/版本行不一致 → 稳定错误键跳过。
#[allow(clippy::too_many_arguments)]
fn parse_row(
    fields: &[String],
    utc_offset_ms: i64,
    accounts: &HashMap<String, i64>,
    ctx: &ImportCurrencyCtx,
    book_id: i64,
    c_repo: &CategoryRepo<'_>,
    v2: bool,
    source_base_id: Option<i64>,
) -> Result<RowOutcome, StorageError> {
    let min_cols = if v2 { 17 } else { 14 };
    if fields.len() < min_cols {
        return Ok(RowOutcome::Skip(None));
    }
    let f = |i: usize| normalize_field(&fields[i]);
    let Some((dt, is_pre)) = parse_type(f(0)) else {
        return Ok(RowOutcome::Skip(None));
    };
    let Some(time_ms) = parse_datetime(f(1), utc_offset_ms) else {
        return Ok(RowOutcome::Skip(None));
    };
    let Some(bx_state) = parse_reimburse(f(7)) else {
        return Ok(RowOutcome::Skip(None));
    };
    // 账户必填；转账必须有账户2（借贷可选，见下）
    let Some(account_id) = accounts.get(f(5)).copied() else {
        return Ok(RowOutcome::Skip(None));
    };
    // 转账必须有对方账户；借贷（借入/借出）允许不填（库内 target 可为空）
    let target_account_id = match dt {
        detail_type::TRANSFER => match accounts.get(f(6)).copied() {
            Some(id) => Some(id),
            None => return Ok(RowOutcome::Skip(None)),
        },
        detail_type::BORROW => accounts.get(f(6)).copied(),
        _ => None,
    };
    // 分类：必须限定 detail_type；有组名时同时校验组；歧义整行跳过（不取第一条）
    let group_from_row = if f(2).is_empty() {
        None
    } else {
        c_repo
            .list_groups(book_id, dt)?
            .into_iter()
            .find(|g| g.name == f(2))
            .map(|g| g.id)
    };
    let (group_id, category_id) = if f(3).trim().is_empty() {
        (group_from_row, None)
    } else {
        let group_name = (!f(2).is_empty()).then(|| f(2));
        match c_repo.resolve_category(book_id, dt, f(3), group_name)? {
            CategoryMatch::One(c) => (Some(c.group_id), Some(c.id)),
            CategoryMatch::None if group_name.is_some() => return Ok(RowOutcome::Skip(None)),
            CategoryMatch::None => (None, None),
            CategoryMatch::Ambiguous => return Ok(RowOutcome::Skip(None)),
        }
    };
    let part = match if v2 {
        parse_v2_currency(fields, ctx, source_base_id)
    } else {
        parse_v1_currency(fields, ctx)
    } {
        Ok(part) => part,
        Err(key) => return Ok(RowOutcome::Skip(Some(key))),
    };
    Ok(RowOutcome::Import(ParsedRow {
        detail_type: dt,
        time_ms,
        amount_cents: part.amount_cents,
        currency_id: part.currency_id,
        currency_amount_cents: part.currency_amount_cents,
        currency_rate_x1000: part.currency_rate_x1000,
        currency_rate_e8: part.currency_rate_e8,
        currency_rate_source: part.currency_rate_source,
        currency_rate_est: part.currency_rate_est,
        group_id,
        category_id,
        account_id,
        target_account_id,
        bx_state,
        is_pre,
        remark: f(8).to_string(),
    }))
}

/// v3 汇率来源允许值域（与明细汇率快照来源一致）。
const V3_RATE_SOURCES: &[&str] = &[
    "identity",
    "manual",
    "frankfurter",
    "ecb",
    "legacy_x1000",
    "legacy_invalid",
    "csv_v2",
    "cross",
];

/// `validate_v3_row` 的解析结果：待写入明细的币种、金额与汇率快照字段。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct V3ParsedRow {
    /// 写入明细的币种 id（直记行 = 0）
    pub currency_id: i64,
    /// 第 5 列金额（分；空 = None）
    pub amount_cents: Option<i64>,
    /// 基准金额（账本主币分）
    pub base_amount_cents: i64,
    /// 原币金额（分；直记行为 None）
    pub original_amount_cents: Option<i64>,
    /// 原币 → 基准汇率 e8（直记 1e8）
    pub rate_e8: i64,
    /// 快照汇率日期（YYYY-MM-DD 或空）
    pub rate_date: String,
    /// 快照汇率来源
    pub rate_source: String,
    /// 是否直记行
    pub direct: bool,
}

/// 严格 `YYYY-MM-DD` 真实日历日期校验。
fn is_valid_iso_date(raw: &str) -> bool {
    let bytes = raw.as_bytes();
    if bytes.len() != 10 || bytes[4] != b'-' || bytes[7] != b'-' {
        return false;
    }
    if !bytes
        .iter()
        .enumerate()
        .all(|(i, b)| i == 4 || i == 7 || b.is_ascii_digit())
    {
        return false;
    }
    let Ok(year) = raw[0..4].parse::<i32>() else {
        return false;
    };
    let Ok(month) = raw[5..7].parse::<i32>() else {
        return false;
    };
    let Ok(day) = raw[8..10].parse::<i32>() else {
        return false;
    };
    if !(1..=9999).contains(&year) || !(1..=12).contains(&month) {
        return false;
    }
    let max_day = match month {
        4 | 6 | 9 | 11 => 30,
        2 => {
            let leap = (year % 4 == 0 && year % 100 != 0) || year % 400 == 0;
            if leap {
                29
            } else {
                28
            }
        }
        _ => 31,
    };
    (1..=max_day).contains(&day)
}

/// v3 纯函数：校验一行 19 列 CSV（币种代码、直记/外币规则、half-up 校验、日期/来源值域），
/// 校验失败时返回对应的稳定行错误键。
pub fn validate_v3_row(
    fields: &[String],
    book_currency: &Currency,
    currencies: &[Currency],
) -> Result<V3ParsedRow, &'static str> {
    if fields.len() < 19 {
        return Err(REASON_V3_ROW_INVALID);
    }
    validate_row_currency(book_currency)?;
    let f = |i: usize| normalize_field(&fields[i]);
    let code_raw = f(12).trim();
    let currency = if code_raw.is_empty() {
        book_currency
    } else {
        currencies
            .iter()
            .find(|c| !c.deleted && c.code.eq_ignore_ascii_case(code_raw))
            .ok_or(REASON_CURRENCY_UNKNOWN)?
    };
    validate_row_currency(currency)?;
    let c5 = parse_optional_cents(f(4))?;
    let base_opt = parse_optional_cents(f(14))?;
    let orig_opt = parse_optional_cents(f(15))?;
    let rate_date = f(17).trim().to_string();
    if !rate_date.is_empty() && !is_valid_iso_date(&rate_date) {
        return Err(REASON_V3_RATE_DATE_INVALID);
    }
    let rate_raw = f(16).trim();
    let source_raw = f(18).trim();
    let Some(orig) = orig_opt else {
        // 直记行：币种为账本主币，汇率 e8 空或 1e8，日期空、来源 identity。
        if currency.id != book_currency.id {
            return Err(REASON_V3_BASE_ROW_INVALID);
        }
        let Some(base) = base_opt else {
            return Err(REASON_V3_BASE_ROW_INVALID);
        };
        if let Some(v) = c5 {
            if v != base {
                return Err(REASON_V3_BASE_ROW_INVALID);
            }
        }
        if !rate_raw.is_empty() && rate_raw != "100000000" {
            return Err(REASON_V3_RATE_INVALID);
        }
        if !rate_date.is_empty() {
            return Err(REASON_V3_BASE_ROW_INVALID);
        }
        let source = if source_raw.is_empty() {
            "identity".to_string()
        } else {
            source_raw.to_string()
        };
        if source != "identity" {
            return Err(REASON_V3_RATE_SOURCE_INVALID);
        }
        return Ok(V3ParsedRow {
            currency_id: seed::RMB_ID,
            amount_cents: c5,
            base_amount_cents: base,
            original_amount_cents: None,
            rate_e8: 100_000_000,
            rate_date: String::new(),
            rate_source: source,
            direct: true,
        });
    };
    if currency.id == book_currency.id {
        return Err(REASON_V3_FOREIGN_ROW_INVALID);
    }
    let Some(base) = base_opt else {
        return Err(REASON_V3_FOREIGN_ROW_INVALID);
    };
    if let Some(v) = c5 {
        if v != orig {
            return Err(REASON_V3_FOREIGN_ROW_INVALID);
        }
    }
    if rate_raw.is_empty() || !rate_raw.bytes().all(|b| b.is_ascii_digit()) {
        return Err(REASON_V3_RATE_INVALID);
    }
    let Ok(rate_e8) = rate_raw.parse::<i64>() else {
        return Err(REASON_V3_RATE_INVALID);
    };
    if !(1..=MAX_RATE_E8).contains(&rate_e8) {
        return Err(REASON_V3_RATE_INVALID);
    }
    if source_raw.is_empty() || source_raw == "identity" || !V3_RATE_SOURCES.contains(&source_raw) {
        return Err(REASON_V3_RATE_SOURCE_INVALID);
    }
    let converted =
        convert_with_rate(orig, rate_e8, book_currency.decimals).map_err(|e| match e {
            rstar_core::currency::CurrencyError::AmountOverflow => REASON_AMOUNT_OVERFLOW,
            _ => REASON_V3_RATE_INVALID,
        })?;
    if converted != base {
        return Err(REASON_V3_RATE_MISMATCH);
    }
    Ok(V3ParsedRow {
        currency_id: currency.id,
        amount_cents: c5,
        base_amount_cents: base,
        original_amount_cents: Some(orig),
        rate_e8,
        rate_date,
        rate_source: source_raw.to_string(),
        direct: false,
    })
}

/// 前置校验：账本必须存在（防误导入到不存在的 book_id）。
pub(crate) fn ensure_book(conn: &Connection, book_id: i64) -> Result<(), StorageError> {
    BookRepo::new(conn).get(book_id).map(|_| ())
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used, clippy::expect_used)]
    use super::*;
    use crate::repo::currency::Currency;
    use crate::testutil::seeded_conn;

    const CST: i64 = 8 * HOUR_MS;

    /// UTC 毫秒快捷构造（本地时区 CST 下书写便于阅读）。
    fn utc_ms(y: i32, m: u32, d: u32, h: i64, mi: i64, s: i64) -> i64 {
        days_from_civil(y, m, d) * DAY_MS + h * HOUR_MS + mi * MIN_MS + s * SEC_MS
    }

    #[test]
    fn range_export_only_includes_window() {
        let conn = seeded_conn();
        let acc = crate::seed::DEFAULT_ACCOUNT_ID;
        for (i, t) in [1_700_000_000_000i64, 1_700_100_000_000].iter().enumerate() {
            crate::repo::DetailRepo::new(&conn)
                .insert(&crate::repo::Detail {
                    book_id: crate::seed::DEFAULT_BOOK_ID,
                    detail_type: 0,
                    from_src: 0,
                    time_ms: *t,
                    amount_cents: 100 * (i as i64 + 1),
                    currency_id: crate::seed::RMB_ID,
                    currency_rate_x1000: 1000,
                    account_id: Some(acc),
                    last_update_ms: *t,
                    ..Default::default()
                })
                .unwrap();
        }
        let dir = std::env::temp_dir().join(format!("rstar_csv_range_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let p = dir.join("range.csv");
        // 只取第一笔（窗口 [.., +1h)）
        let (rows, sum) = export_book_range_to_path(
            &conn,
            crate::seed::DEFAULT_BOOK_ID,
            1_700_000_000_000,
            1_700_000_000_001,
            0,
            &p,
        )
        .unwrap();
        assert_eq!(rows, 1);
        assert_eq!(sum, 100);
        // 全部
        let (rows, sum) =
            export_book_range_to_path(&conn, crate::seed::DEFAULT_BOOK_ID, 0, 0, 0, &p).unwrap();
        assert_eq!(rows, 2);
        assert_eq!(sum, 300);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn amount_cents_text_roundtrip() {
        // 解析端只收非负（方向由类型列决定），往返覆盖非负值
        for cents in [0, 5, 50, 100, 1234, 3668, 1_000_000] {
            assert_eq!(parse_amount_cents(&cents_to_str(cents)), Some(cents));
        }
        assert_eq!(cents_to_str(3668), "36.68");
        assert_eq!(cents_to_str(1250), "12.5");
        assert_eq!(cents_to_str(1600), "16");
        assert_eq!(cents_to_str(-550), "-5.5");
        // 非法输入
        assert_eq!(parse_amount_cents(""), None);
        assert_eq!(parse_amount_cents("abc"), None);
        assert_eq!(parse_amount_cents("-3"), None);
        assert_eq!(parse_amount_cents("1.234"), None); // 超 2 位小数
        assert_eq!(parse_amount_cents("1,000"), None); // 千分位不支持
        assert_eq!(parse_amount_cents("12.3"), Some(1230));
        assert_eq!(parse_amount_cents(".5"), Some(50));
    }

    #[test]
    fn datetime_format_and_parse() {
        let ms = utc_ms(2021, 10, 1, 6, 10, 1);
        assert_eq!(format_datetime(ms, 0), "2021-10-01 06:10:01");
        assert_eq!(parse_datetime("2021-10-01 06:10:01", 0), Some(ms));
        assert_eq!(parse_datetime("2021/10/01 06:10:01", 0), Some(ms));
        assert_eq!(
            parse_datetime("2021/10/01", 0),
            Some(utc_ms(2021, 10, 1, 0, 0, 0))
        );
        // 带时区偏移往返
        let local_ms = utc_ms(2021, 10, 1, 14, 10, 1);
        assert_eq!(format_datetime(local_ms, CST), "2021-10-01 22:10:01");
        assert_eq!(parse_datetime("2021-10-01 22:10:01", CST), Some(local_ms));
        // 非法
        assert_eq!(parse_datetime("2021-13-01", 0), None);
        assert_eq!(parse_datetime("2021-02-30", 0), None);
        assert_eq!(parse_datetime("not a date", 0), None);
        assert_eq!(parse_datetime("2021-10-01 25:00", 0), None);
    }

    #[test]
    fn csv_escape_and_split_roundtrip() {
        let cases = ["plain", "含,逗号", "含\"引号", "多行\n文本", ""];
        for field in cases {
            let line = csv_escape(field);
            assert_eq!(split_csv_line(&line)[0], field);
        }
        // 整行往返：14 列
        let fields: Vec<String> = (0..14).map(|i| format!("f{i},x\"")).collect();
        let line = fields
            .iter()
            .map(|f| csv_escape(f))
            .collect::<Vec<_>>()
            .join(",");
        assert_eq!(split_csv_line(&line), fields);
        // 行尾 \r 容忍
        assert_eq!(split_csv_line("a,b\r\n"), vec!["a", "b"]);
    }

    /// 在种子库插入一笔支出明细（现金 / 餐饮-午餐），返回 (id, 金额分)。
    fn seed_expense(conn: &Connection, time_ms: i64, amount: i64, remark: &str) -> i64 {
        // 种子必含「午餐」二级分类（seed.rs SEED_GROUPS）
        let cat = CategoryRepo::new(conn)
            .find_category_by_name(seed::DEFAULT_BOOK_ID, "午餐")
            .unwrap()
            .unwrap();
        DetailRepo::new(conn)
            .insert(&Detail {
                book_id: seed::DEFAULT_BOOK_ID,
                detail_type: detail_type::EXPENSE,
                from_src: source::MANUAL,
                time_ms,
                amount_cents: amount,
                currency_id: seed::RMB_ID,
                currency_rate_x1000: 1000,
                group_id: Some(cat.group_id),
                category_id: Some(cat.id),
                account_id: Some(seed::DEFAULT_ACCOUNT_ID),
                remark: (!remark.is_empty()).then(|| remark.to_string()),
                last_update_ms: time_ms,
                ..Default::default()
            })
            .unwrap()
    }

    #[test]
    fn export_has_bom_and_header() {
        let conn = seeded_conn();
        let (content, n) = export_book_to_string(&conn, seed::DEFAULT_BOOK_ID, 0).unwrap();
        assert_eq!(n, 0);
        assert!(content.starts_with(BOM));
        assert!(content.contains(HEADER_V4));
    }

    /// R1b 审 B8 反例：备注含换行时 CSV 整本往返。
    ///
    /// 导出侧给含换行的字段加引号；导入侧按「逻辑记录」切分（引号内换行不拆行），
    /// 两笔账的行数、金额与备注必须逐字节还原。
    #[test]
    fn r1b_b8_multiline_remark_roundtrip() {
        let src = seeded_conn();
        let t0 = utc_ms(2026, 11, 1, 8, 0, 0);
        let multiline = "第一行\r\n第二行,含\"引号\"";
        seed_expense(&src, t0, 1111, multiline);
        seed_expense(&src, t0 + 60_000, 2222, "普通备注");

        let (csv, n) = export_book_to_string(&src, seed::DEFAULT_BOOK_ID, 0).unwrap();
        assert_eq!(n, 2);

        let dst = seeded_conn();
        let report = import_book_from_str(
            &dst,
            seed::DEFAULT_BOOK_ID,
            0,
            &csv,
            utc_ms(2026, 11, 28, 0, 0, 0),
        )
        .unwrap();
        assert_eq!(
            (report.total, report.imported, report.skipped),
            (2, 2, 0),
            "跨行备注被拆行：{report:?}"
        );
        assert!(report.batch_id.is_some());
        let mut got: Vec<(i64, Option<String>)> = DetailRepo::new(&dst)
            .list_by_range(seed::DEFAULT_BOOK_ID, 0, i64::MAX)
            .unwrap()
            .into_iter()
            .map(|d| (d.amount_cents, d.remark))
            .collect();
        got.sort();
        let mut want = vec![
            (1111i64, Some(multiline.to_string())),
            (2222i64, Some("普通备注".to_string())),
        ];
        want.sort();
        assert_eq!(got, want);
    }

    /// T5 映射入口：备注跨行时仍按一条记录导入，坏行的报错指向源文件物理起始行。
    #[test]
    fn mapped_import_keeps_multiline_remark_and_source_lines() {
        let conn = seeded_conn();
        let content = "交易时间,收/支,金额,付款账户,分类,备注\r\n\
2026-03-01 12:00:00,支出,12.34,现金,餐饮,\"第一行\r\n第二行,含\"\"引号\"\"\"\r\n\
2026-03-01 13:00:00,支出,bad,现金,餐饮,坏行\r\n";
        let mapping = CsvColumnMapping {
            detail_type: "收/支".into(),
            date: "交易时间".into(),
            amount: "金额".into(),
            account: "付款账户".into(),
            category: "分类".into(),
            remark: "备注".into(),
            ..Default::default()
        };
        let report = import_book_from_mapped_str(
            &conn,
            seed::DEFAULT_BOOK_ID,
            0,
            content,
            &mapping,
            utc_ms(2026, 11, 28, 0, 0, 0),
            "csv",
            "",
        )
        .unwrap();
        assert_eq!(
            (report.total, report.imported, report.skipped),
            (2, 1, 1),
            "跨行备注被拆行：{report:?}"
        );
        assert_eq!(report.issues[0].line, 4, "坏行应指向源文件第 4 行");
        let rows = DetailRepo::new(&conn)
            .list_by_range(seed::DEFAULT_BOOK_ID, 0, i64::MAX)
            .unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].amount_cents, 1234);
        assert_eq!(
            rows[0].remark.as_deref(),
            Some("第一行\r\n第二行,含\"引号\""),
            "备注必须逐字节保留"
        );
    }

    #[test]
    fn roundtrip_export_import_amounts_match() {
        let src = seeded_conn();
        // 三笔：支出（含备注逗号/引号）、收入（无分类）、转账（双账户）
        let t0 = utc_ms(2026, 11, 1, 8, 0, 0);
        seed_expense(&src, t0, 2345, "午餐,含\"辣\"");
        let t1 = utc_ms(2026, 11, 2, 9, 30, 0);
        seed_expense(&src, t1, 5000, "");
        DetailRepo::new(&src)
            .insert(&Detail {
                book_id: seed::DEFAULT_BOOK_ID,
                detail_type: detail_type::INCOME,
                from_src: source::MANUAL,
                time_ms: t1,
                amount_cents: 8800,
                currency_id: seed::RMB_ID,
                currency_rate_x1000: 1000,
                account_id: Some(seed::DEFAULT_ACCOUNT_ID),
                last_update_ms: t1,
                ..Default::default()
            })
            .unwrap();
        // 第二账户用于转账
        let aid2 = AccountRepo::new(&src)
            .insert(&crate::repo::Account {
                book_id: seed::DEFAULT_BOOK_ID,
                name: "银行卡".into(),
                currency_id: seed::RMB_ID,
                ..Default::default()
            })
            .unwrap();
        DetailRepo::new(&src)
            .insert(&Detail {
                book_id: seed::DEFAULT_BOOK_ID,
                detail_type: detail_type::TRANSFER,
                from_src: source::MANUAL,
                time_ms: t1,
                amount_cents: 10_000,
                currency_id: seed::RMB_ID,
                currency_rate_x1000: 1000,
                account_id: Some(seed::DEFAULT_ACCOUNT_ID),
                target_account_id: Some(aid2),
                last_update_ms: t1,
                ..Default::default()
            })
            .unwrap();

        let (csv, n) = export_book_to_string(&src, seed::DEFAULT_BOOK_ID, 0).unwrap();
        assert_eq!(n, 4);

        // 导入到全新种子库
        let dst = seeded_conn();
        AccountRepo::new(&dst)
            .insert(&crate::repo::Account {
                book_id: seed::DEFAULT_BOOK_ID,
                name: "银行卡".into(),
                currency_id: seed::RMB_ID,
                ..Default::default()
            })
            .unwrap();
        let report = import_book_from_str(
            &dst,
            seed::DEFAULT_BOOK_ID,
            0,
            &csv,
            utc_ms(2026, 11, 28, 0, 0, 0),
        )
        .unwrap();
        assert_eq!((report.total, report.imported, report.skipped), (4, 4, 0));
        assert!(report.batch_id.is_some());
        // 金额多重集一致（ADR-8：i64 分严格往返）
        let mut src_amounts: Vec<i64> = DetailRepo::new(&src)
            .list_by_range(seed::DEFAULT_BOOK_ID, 0, i64::MAX)
            .unwrap()
            .into_iter()
            .map(|d| d.amount_cents)
            .collect();
        let mut dst_amounts: Vec<i64> = DetailRepo::new(&dst)
            .list_by_range(seed::DEFAULT_BOOK_ID, 0, i64::MAX)
            .unwrap()
            .into_iter()
            .map(|d| d.amount_cents)
            .collect();
        src_amounts.sort_unstable();
        dst_amounts.sort_unstable();
        assert_eq!(src_amounts, dst_amounts);
        // 导入来源 = IMPORT(4)；转账金额进入余额重算（现金账户 88 - 100 - 23.45 - 50 = -85.45…按种子实算）
        let details = DetailRepo::new(&dst)
            .list_by_range(seed::DEFAULT_BOOK_ID, 0, i64::MAX)
            .unwrap();
        assert!(details.iter().all(|d| d.from_src == source::IMPORT));
        // 支出/收入/转账类型分布一致
        let types_src: Vec<i32> = {
            let mut v: Vec<i32> = DetailRepo::new(&src)
                .list_by_range(seed::DEFAULT_BOOK_ID, 0, i64::MAX)
                .unwrap()
                .into_iter()
                .map(|d| d.detail_type)
                .collect();
            v.sort_unstable();
            v
        };
        let mut types_dst: Vec<i32> = details.iter().map(|d| d.detail_type).collect();
        types_dst.sort_unstable();
        assert_eq!(types_src, types_dst);
    }

    #[test]
    fn bad_rows_are_skipped() {
        let dst = seeded_conn();
        // 好行：14 列齐整（12.5 元 = 1250 分）
        let good = "支出,2026-11-01 08:00:00,餐饮,午餐,12.5,现金,,,,,,,人民币,";
        let csv = format!(
            "{HEADER}\r\n{good}\r\n\
             未知类型,2026-11-01 08:00:00,,,10,现金\r\n\
             支出,坏日期,,午餐,10,现金\r\n\
             支出,2026-11-01 08:00:00,餐饮,午餐,abc,现金\r\n\
             支出,2026-11-01 08:00:00,餐饮,午餐,10,不存在账户\r\n\
             转账,2026-11-01 08:00:00,,账户互转,10,现金\r\n"
        );
        let report = import_book_from_str(&dst, seed::DEFAULT_BOOK_ID, 0, &csv, 0).unwrap();
        assert_eq!(report.total, 6);
        assert_eq!(report.imported, 1);
        assert_eq!(report.skipped, 5);
        // 好行入库且金额正确（12.5 元 = 1250 分）
        let details = DetailRepo::new(&dst)
            .list_by_range(seed::DEFAULT_BOOK_ID, 0, i64::MAX)
            .unwrap();
        assert_eq!(details.len(), 1);
        assert_eq!(details[0].amount_cents, 1250);
        assert_eq!(details[0].from_src, source::IMPORT);
    }

    #[test]
    fn import_rejects_missing_header() {
        let dst = seeded_conn();
        let r = import_book_from_str(
            &dst,
            seed::DEFAULT_BOOK_ID,
            0,
            "支出,2026-11-01,餐饮,午餐,1,现金",
            0,
        );
        assert!(matches!(r, Err(StorageError::Invalid(_))));
    }

    #[test]
    fn alipay_import_filters_and_cleans() {
        let conn = seeded_conn();
        let csv = r#"支付宝交易记录明细查询
账号:[test@example.com]
起始日期:[2026-11-01 00:00:00]    终止日期:[2026-11-30 23:59:59]
---------------------------------交易记录明细列表------------------------------------
交易号,商家订单号,交易创建时间,付款时间,最近修改时间,交易来源地,类型,交易对方,商品名称,金额（元）,收/支,交易状态,服务费（元）,成功退款（元）,备注,资金状态
2026110122001,T1,2026-11-01 08:00:00,2026-11-01 08:00:05,2026-11-01 08:00:05,支付宝网站,即时到账交易,早餐店,包子,12.50,支出,交易成功,0.00,0.00,,已支出
2026110122002,T2,2026-11-02 09:00:00,2026-11-02 09:00:01,2026-11-02 09:00:01,支付宝网站,即时到账交易,退款,红包,"1,000.00",收入,交易成功,0.00,0.00,,已收入
2026110122003,T3,2026-11-03 10:00:00,2026-11-03 10:00:01,2026-11-03 10:00:01,支付宝网站,转账,余额宝,转入,500.00,不计收支,交易成功,0.00,0.00,,已支出
2026110122004,T4,2026-11-04 11:00:00,2026-11-04 11:00:01,2026-11-04 11:00:01,支付宝网站,即时到账交易,超市,零食,20.00,支出,交易关闭,0.00,0.00,,已关闭
"#;
        let report = import_alipay_csv_from_str(
            &conn,
            seed::DEFAULT_BOOK_ID,
            0,
            csv,
            seed::DEFAULT_ACCOUNT_ID,
            utc_ms(2026, 11, 30, 0, 0, 0),
            "alipay.csv",
        )
        .unwrap();
        assert_eq!(report.total, 4);
        assert_eq!(report.imported, 1);
        assert_eq!(report.skipped, 3);
        assert!(report.issues.iter().any(|i| i.reason == "不计收支"));
        assert!(report.issues.iter().any(|i| i.reason == "退款"));
        assert!(report
            .issues
            .iter()
            .any(|i| i.reason == "交易状态：交易关闭"));
        let details = DetailRepo::new(&conn)
            .list_by_range(seed::DEFAULT_BOOK_ID, 0, i64::MAX)
            .unwrap();
        assert_eq!(details.len(), 1);
        // 兜底账户 + 金额清洗（去掉千分位）+ 方向由收/支决定
        assert!(details
            .iter()
            .all(|d| d.account_id == Some(seed::DEFAULT_ACCOUNT_ID)));
        assert!(details.iter().any(|d| d.amount_cents == 1250));
        // 退款行（交易对方=退款/商品=红包）不得作为收入导入
        assert!(!details.iter().any(|d| d.amount_cents == 100_000));
    }

    #[test]
    fn alipay_import_matches_account_name_with_suffix() {
        let conn = seeded_conn();
        let bank_id = AccountRepo::new(&conn)
            .insert(&crate::repo::Account {
                book_id: seed::DEFAULT_BOOK_ID,
                name: "招商银行".into(),
                ..Default::default()
            })
            .unwrap();
        let csv = "交易时间,交易分类,交易对方,商品说明,收/支,金额,收/付款方式,交易状态\n\
2026-11-05 12:00:00,餐饮,餐厅,午饭,支出,¥30.00,招商银行储蓄卡(1234),交易成功\n\
2026-11-05 13:00:00,购物,便利店,水,支出,2.50,现金,交易成功\n";
        let report = import_alipay_csv_from_str(
            &conn,
            seed::DEFAULT_BOOK_ID,
            0,
            csv,
            seed::DEFAULT_ACCOUNT_ID,
            0,
            "",
        )
        .unwrap();
        assert_eq!(report.imported, 2);
        assert_eq!(report.skipped, 0);
        let details = DetailRepo::new(&conn)
            .list_by_range(seed::DEFAULT_BOOK_ID, 0, i64::MAX)
            .unwrap();
        assert!(details.iter().any(|d| d.account_id == Some(bank_id)
            && d.amount_cents == 3000
            && d.remark.as_deref() == Some("午饭")));
        assert!(details
            .iter()
            .any(|d| d.account_id == Some(seed::DEFAULT_ACCOUNT_ID) && d.amount_cents == 250));
    }

    #[test]
    fn alipay_import_needs_header_and_valid_fallback() {
        let conn = seeded_conn();
        let bad_header = import_alipay_csv_from_str(
            &conn,
            seed::DEFAULT_BOOK_ID,
            0,
            "账号:[x]\n只有一列\n",
            seed::DEFAULT_ACCOUNT_ID,
            0,
            "",
        );
        assert!(matches!(bad_header, Err(StorageError::Invalid(_))));
        let bad_account = import_alipay_csv_from_str(
            &conn,
            seed::DEFAULT_BOOK_ID,
            0,
            "交易时间,收/支,金额\n2026-11-01 00:00:00,支出,1.00\n",
            999,
            0,
            "",
        );
        assert!(matches!(bad_account, Err(StorageError::Invalid(_))));
    }

    #[test]
    fn alipay_import_rejects_same_file_twice() {
        let conn = seeded_conn();
        let csv = "交易时间,收/支,金额,收/付款方式\n2026-11-01 00:00:00,支出,1.00,现金\n";
        import_alipay_csv_from_str(
            &conn,
            seed::DEFAULT_BOOK_ID,
            0,
            csv,
            seed::DEFAULT_ACCOUNT_ID,
            0,
            "a.csv",
        )
        .unwrap();
        let again = import_alipay_csv_from_str(
            &conn,
            seed::DEFAULT_BOOK_ID,
            0,
            csv,
            seed::DEFAULT_ACCOUNT_ID,
            0,
            "a.csv",
        );
        assert!(matches!(again, Err(StorageError::Invalid(ref m)) if m.contains("重复导入")));
    }

    #[test]
    fn alipay_import_dedupes_same_order_across_files() {
        let conn = seeded_conn();
        let head = "交易号,交易时间,收/支,金额（元）,交易状态\n";
        let first = format!("{head}20261101001,2026-11-01 08:00:00,支出,10.00,交易成功\n");
        let report1 = import_alipay_csv_from_str(
            &conn,
            seed::DEFAULT_BOOK_ID,
            0,
            &first,
            seed::DEFAULT_ACCOUNT_ID,
            0,
            "1.csv",
        )
        .unwrap();
        assert_eq!(report1.imported, 1);
        // 第二份账单与第一份重叠一行（同交易号），另有一行新交易。
        let second = format!(
            "{head}20261101001,2026-11-01 08:00:00,支出,10.00,交易成功\n\
20261102002,2026-11-02 09:00:00,支出,20.00,交易成功\n"
        );
        let report2 = import_alipay_csv_from_str(
            &conn,
            seed::DEFAULT_BOOK_ID,
            0,
            &second,
            seed::DEFAULT_ACCOUNT_ID,
            0,
            "2.csv",
        )
        .unwrap();
        assert_eq!(report2.imported, 1);
        assert_eq!(report2.skipped, 1);
        assert!(report2
            .issues
            .iter()
            .any(|i| i.reason.contains("订单号已导入")));
        // 撤销第一批后订单号释放，同一文件可重新导入。
        undo_import_batch(&conn, seed::DEFAULT_BOOK_ID, report1.batch_id.unwrap()).unwrap();
        let again = import_alipay_csv_from_str(
            &conn,
            seed::DEFAULT_BOOK_ID,
            0,
            &first,
            seed::DEFAULT_ACCOUNT_ID,
            0,
            "1.csv",
        );
        assert_eq!(again.unwrap().imported, 1);
    }

    #[test]
    fn import_reimburse_and_foreign_currency() {
        let dst = seeded_conn();
        // 种子只有人民币；补一个美元（对人民币汇率 6.5 → rate_x1000 = 6500）
        CurrencyRepo::new(&dst)
            .insert(&Currency {
                code: "USD".into(),
                name: "美元".into(),
                rate_x1000: 6500,
                enabled: true,
                ..Default::default()
            })
            .unwrap();
        // v1 外币行不再按当前汇率换算：整行拒绝并给稳定键。
        let csv =
            format!("{HEADER}\r\n支出,2026-11-01 08:00:00,餐饮,午餐,5,现金,,已报销,,,,,美元,\r\n");
        let report = import_book_from_str(&dst, seed::DEFAULT_BOOK_ID, 0, &csv, 0).unwrap();
        assert_eq!(report.imported, 0);
        assert_eq!(report.skipped, 1);
        assert_eq!(report.issues[0].reason, REASON_V1_FOREIGN_CURRENCY);
        assert!(DetailRepo::new(&dst)
            .list_by_range(seed::DEFAULT_BOOK_ID, 0, i64::MAX)
            .unwrap()
            .is_empty());
        // 同格式本币行照常入库：报销状态保留，写 identity 快照。
        let local = format!(
            "{HEADER}\r\n支出,2026-11-01 08:00:00,餐饮,午餐,5,现金,,已报销,,,,,人民币,\r\n"
        );
        let report2 = import_book_from_str(&dst, seed::DEFAULT_BOOK_ID, 0, &local, 0).unwrap();
        assert_eq!(report2.imported, 1);
        let rows = DetailRepo::new(&dst)
            .list_by_range(seed::DEFAULT_BOOK_ID, 0, i64::MAX)
            .unwrap();
        let d = &rows[0];
        assert_eq!(d.bx_state, 2);
        assert!(d.is_reimburse);
        assert_eq!(d.amount_cents, 500);
        assert_eq!(d.currency_id, seed::RMB_ID);
        assert_eq!(d.currency_amount_cents, None);
        assert_eq!(d.currency_rate_x1000, 1000);
        let snap = DetailRepo::new(&dst).currency_snapshot(d.id).unwrap();
        assert_eq!(
            snap,
            (100_000_000, String::new(), "identity".to_string(), false)
        );
    }

    #[test]
    fn export_row_uses_offset_for_local_time() {
        // 导出时间列带本地时区偏移往返（storage 层纯函数，offset 由调用方传）
        let conn = seeded_conn();
        let t = utc_ms(2026, 11, 28, 16, 0, 0); // UTC 16:00 = 北京 24:00（次日 0 点）
        seed_expense(&conn, t, 100, "");
        let (csv, _) = export_book_to_string(&conn, seed::DEFAULT_BOOK_ID, CST).unwrap();
        assert!(csv.contains("2026-11-29 00:00:00"));
    }

    #[test]
    fn ensure_book_rejects_unknown_book() {
        let conn = seeded_conn();
        assert!(ensure_book(&conn, 1).is_ok());
        assert!(matches!(
            ensure_book(&conn, 999),
            Err(StorageError::NotFound(999, "books"))
        ));
    }

    #[test]
    fn import_borrow_without_target_account() {
        let dst = seeded_conn();
        let csv = format!(
            "{HEADER}
借贷,2026-11-01 08:00:00,借贷,借入,100,现金,,,备注,,,,人民币,
"
        );
        let report = import_book_from_str(
            &dst,
            seed::DEFAULT_BOOK_ID,
            0,
            &csv,
            utc_ms(2026, 11, 28, 0, 0, 0),
        )
        .unwrap();
        assert_eq!((report.total, report.imported, report.skipped), (1, 1, 0));
        assert!(report.batch_id.is_some());
        let rows = DetailRepo::new(&dst)
            .list_by_range(seed::DEFAULT_BOOK_ID, 0, i64::MAX)
            .unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].detail_type, detail_type::BORROW);
        assert_eq!(rows[0].amount_cents, 10_000);
        assert_eq!(rows[0].target_account_id, None);
    }

    // ---- RP-03：外币 v2 往返与分类解析 ----

    fn add_usd(conn: &Connection) -> i64 {
        CurrencyRepo::new(conn)
            .insert(&crate::repo::Currency {
                code: "USD".into(),
                name: "美元".into(),
                rate_x1000: 6500,
                enabled: true,
                ..Default::default()
            })
            .unwrap()
    }

    /// 5 USD @6.5 → 基准 3250 分；导出再导入后三者一字不差（含一条本币基准行）。
    #[test]
    fn v2_foreign_currency_roundtrip_keeps_base_orig_and_rate() {
        let src = seeded_conn();
        let usd = add_usd(&src);
        let t = utc_ms(2026, 11, 3, 10, 0, 0);
        seed_expense(&src, t - 60_000, 123, "base");
        DetailRepo::new(&src)
            .insert(&Detail {
                book_id: seed::DEFAULT_BOOK_ID,
                detail_type: detail_type::EXPENSE,
                from_src: source::MANUAL,
                time_ms: t,
                amount_cents: 3_250,
                currency_id: usd,
                currency_amount_cents: Some(500),
                currency_rate_x1000: 6500,
                account_id: Some(seed::DEFAULT_ACCOUNT_ID),
                last_update_ms: t,
                ..Default::default()
            })
            .unwrap();
        let (csv, _) = export_book_to_string(&src, seed::DEFAULT_BOOK_ID, 0).unwrap();
        assert!(csv.contains(HEADER_V4));
        let dst = seeded_conn();
        let dst_usd = add_usd(&dst);
        let report = import_book_from_str(
            &dst,
            seed::DEFAULT_BOOK_ID,
            0,
            &csv,
            utc_ms(2026, 11, 28, 0, 0, 0),
        )
        .unwrap();
        assert_eq!(report.imported, 2);
        assert_eq!(report.skipped, 0);
        let rows = DetailRepo::new(&dst)
            .list_by_range(seed::DEFAULT_BOOK_ID, 0, i64::MAX)
            .unwrap();
        let foreign = rows
            .iter()
            .find(|d| d.currency_id == dst_usd)
            .expect("外币行应导入");
        assert_eq!(foreign.amount_cents, 3_250, "基准金额不得二次换算");
        assert_eq!(foreign.currency_amount_cents, Some(500));
        assert_eq!(foreign.currency_rate_x1000, 6500);
        assert_eq!(foreign.currency_id, dst_usd);
        let base = rows
            .iter()
            .find(|d| d.currency_id == seed::RMB_ID)
            .expect("本币行应导入");
        assert_eq!(base.amount_cents, 123);
    }

    /// 导出后修改当前汇率，再导入历史明细仍保持记录汇率与基准金额。
    #[test]
    fn v2_import_ignores_changed_current_rate() {
        let src = seeded_conn();
        let usd = add_usd(&src);
        let t = utc_ms(2026, 11, 3, 10, 0, 0);
        seed_expense(&src, t - 60_000, 77, "base");
        DetailRepo::new(&src)
            .insert(&Detail {
                book_id: seed::DEFAULT_BOOK_ID,
                detail_type: detail_type::EXPENSE,
                from_src: source::MANUAL,
                time_ms: t,
                amount_cents: 3_250,
                currency_id: usd,
                currency_amount_cents: Some(500),
                currency_rate_x1000: 6500,
                account_id: Some(seed::DEFAULT_ACCOUNT_ID),
                last_update_ms: t,
                ..Default::default()
            })
            .unwrap();
        let (csv, _) = export_book_to_string(&src, seed::DEFAULT_BOOK_ID, 0).unwrap();
        let dst = seeded_conn();
        let dst_usd = add_usd(&dst);
        // 当前汇率改成 7.0，导入不得用新汇率重算历史
        let mut c = CurrencyRepo::new(&dst).get(dst_usd).unwrap();
        c.rate_x1000 = 7000;
        CurrencyRepo::new(&dst).update(&c).unwrap();
        let report = import_book_from_str(
            &dst,
            seed::DEFAULT_BOOK_ID,
            0,
            &csv,
            utc_ms(2026, 11, 28, 0, 0, 0),
        )
        .unwrap();
        assert_eq!(report.imported, 2);
        let rows = DetailRepo::new(&dst)
            .list_by_range(seed::DEFAULT_BOOK_ID, 0, i64::MAX)
            .unwrap();
        let foreign = rows
            .iter()
            .find(|d| d.currency_id == dst_usd)
            .expect("外币行应导入");
        assert_eq!(foreign.amount_cents, 3_250);
        assert_eq!(foreign.currency_rate_x1000, 6500);
    }

    /// 跨收支同名分类：支出「基金」与收入「基金」互不串台。
    #[test]
    fn category_resolution_respects_detail_type() {
        let src = seeded_conn();
        let cats = CategoryRepo::new(&src);
        let eg = cats
            .insert_group(&crate::repo::CategoryGroup {
                book_id: seed::DEFAULT_BOOK_ID,
                detail_type: detail_type::EXPENSE,
                name: "投资".into(),
                ..Default::default()
            })
            .unwrap();
        let ec = cats
            .insert_category(&crate::repo::Category {
                book_id: seed::DEFAULT_BOOK_ID,
                detail_type: detail_type::EXPENSE,
                group_id: eg,
                name: "基金".into(),
                ..Default::default()
            })
            .unwrap();
        let ig = cats
            .insert_group(&crate::repo::CategoryGroup {
                book_id: seed::DEFAULT_BOOK_ID,
                detail_type: detail_type::INCOME,
                name: "理财".into(),
                ..Default::default()
            })
            .unwrap();
        let ic = cats
            .insert_category(&crate::repo::Category {
                book_id: seed::DEFAULT_BOOK_ID,
                detail_type: detail_type::INCOME,
                group_id: ig,
                name: "基金".into(),
                ..Default::default()
            })
            .unwrap();
        let t = utc_ms(2026, 11, 4, 10, 0, 0);
        DetailRepo::new(&src)
            .insert(&Detail {
                book_id: seed::DEFAULT_BOOK_ID,
                detail_type: detail_type::INCOME,
                from_src: source::MANUAL,
                time_ms: t,
                amount_cents: 10_000,
                currency_id: seed::RMB_ID,
                group_id: Some(ig),
                category_id: Some(ic),
                account_id: Some(seed::DEFAULT_ACCOUNT_ID),
                last_update_ms: t,
                ..Default::default()
            })
            .unwrap();
        let (csv, _) = export_book_to_string(&src, seed::DEFAULT_BOOK_ID, 0).unwrap();
        let dst = seeded_conn();
        let dc = CategoryRepo::new(&dst);
        let deg = dc
            .insert_group(&crate::repo::CategoryGroup {
                book_id: seed::DEFAULT_BOOK_ID,
                detail_type: detail_type::EXPENSE,
                name: "投资".into(),
                ..Default::default()
            })
            .unwrap();
        let dec = dc
            .insert_category(&crate::repo::Category {
                book_id: seed::DEFAULT_BOOK_ID,
                detail_type: detail_type::EXPENSE,
                group_id: deg,
                name: "基金".into(),
                ..Default::default()
            })
            .unwrap();
        let dig = dc
            .insert_group(&crate::repo::CategoryGroup {
                book_id: seed::DEFAULT_BOOK_ID,
                detail_type: detail_type::INCOME,
                name: "理财".into(),
                ..Default::default()
            })
            .unwrap();
        let dic = dc
            .insert_category(&crate::repo::Category {
                book_id: seed::DEFAULT_BOOK_ID,
                detail_type: detail_type::INCOME,
                group_id: dig,
                name: "基金".into(),
                ..Default::default()
            })
            .unwrap();
        import_book_from_str(
            &dst,
            seed::DEFAULT_BOOK_ID,
            0,
            &csv,
            utc_ms(2026, 11, 28, 0, 0, 0),
        )
        .unwrap();
        let rows = DetailRepo::new(&dst)
            .list_by_range(seed::DEFAULT_BOOK_ID, 0, i64::MAX)
            .unwrap();
        assert_eq!(rows[0].detail_type, detail_type::INCOME);
        assert_eq!(rows[0].category_id, Some(dic), "必须挂到收入分类");
        assert_ne!(rows[0].category_id, Some(dec));
        let _ = ec;
    }

    /// 同类型不同组同名分类 + 无组信息 → 歧义整行跳过，不取第一条。
    #[test]
    fn ambiguous_same_type_category_skips_row() {
        let dst = seeded_conn();
        let cats = CategoryRepo::new(&dst);
        for name in ["组A", "组B"] {
            let g = cats
                .insert_group(&crate::repo::CategoryGroup {
                    book_id: seed::DEFAULT_BOOK_ID,
                    detail_type: detail_type::EXPENSE,
                    name: name.into(),
                    ..Default::default()
                })
                .unwrap();
            cats.insert_category(&crate::repo::Category {
                book_id: seed::DEFAULT_BOOK_ID,
                detail_type: detail_type::EXPENSE,
                group_id: g,
                name: "同名".into(),
                ..Default::default()
            })
            .unwrap();
        }
        let mk = |group: &str| {
            format!(
                "{HEADER_V2}\r\n支出,2026-11-05 10:00:00,{group},同名,12.00,现金,,, ,,,,人民币,,12.00,,1000\r\n"
            )
        };
        let no_group = import_book_from_str(
            &dst,
            seed::DEFAULT_BOOK_ID,
            0,
            &mk(""),
            utc_ms(2026, 11, 28, 0, 0, 0),
        )
        .unwrap();
        assert_eq!(no_group.imported, 0);
        assert_eq!(no_group.skipped, 1, "歧义不得随便取第一条");
        let with_group = import_book_from_str(
            &dst,
            seed::DEFAULT_BOOK_ID,
            0,
            &mk("组A"),
            utc_ms(2026, 11, 29, 0, 0, 0),
        )
        .unwrap();
        assert_eq!(with_group.imported, 1);
    }

    /// 旧 v1 CSV 仍可导入（明确兼容分支）。
    #[test]
    fn v1_csv_still_imports() {
        let dst = seeded_conn();
        let csv = format!(
            "{HEADER}\r\n支出,2026-11-06 12:00:00,餐饮,午餐,23.45,现金,,,v1 兼容,,,,人民币,\r\n"
        );
        let report = import_book_from_str(
            &dst,
            seed::DEFAULT_BOOK_ID,
            0,
            &csv,
            utc_ms(2026, 11, 28, 0, 0, 0),
        )
        .unwrap();
        assert_eq!(report.imported, 1);
        let rows = DetailRepo::new(&dst)
            .list_by_range(seed::DEFAULT_BOOK_ID, 0, i64::MAX)
            .unwrap();
        assert_eq!(rows[0].amount_cents, 2_345);
    }

    /// 批次撤销：只删本批次（含导入后派生行），余额重算，其他批次不受影响。
    #[test]
    fn undo_import_batch_soft_deletes_only_that_batch() {
        let dst = seeded_conn();
        let csv =
            format!("{HEADER}\r\n支出,2026-11-06 12:00:00,餐饮,午餐,23.45,现金,,,,,,,人民币,\r\n");
        let first = import_book_from_str(
            &dst,
            seed::DEFAULT_BOOK_ID,
            0,
            &csv,
            utc_ms(2026, 11, 28, 0, 0, 0),
        )
        .unwrap();
        let second = import_book_from_str(
            &dst,
            seed::DEFAULT_BOOK_ID,
            0,
            &csv,
            utc_ms(2026, 11, 29, 0, 0, 0),
        )
        .unwrap();
        let first_batch = first.batch_id.unwrap();
        assert_ne!(first_batch, second.batch_id.unwrap());
        assert_eq!(
            DetailRepo::new(&dst)
                .list_by_range(seed::DEFAULT_BOOK_ID, 0, i64::MAX)
                .unwrap()
                .len(),
            2
        );
        let deleted = undo_import_batch(&dst, seed::DEFAULT_BOOK_ID, first_batch).unwrap();
        assert_eq!(deleted, 1);
        let rows = DetailRepo::new(&dst)
            .list_by_range(seed::DEFAULT_BOOK_ID, 0, i64::MAX)
            .unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].import_batch_id, second.batch_id);
        // 重复撤销 / 错账本都拒绝
        assert!(undo_import_batch(&dst, seed::DEFAULT_BOOK_ID, first_batch).is_err());
        assert!(undo_import_batch(&dst, 999_999, second.batch_id.unwrap()).is_err());
    }

    #[test]
    fn mapped_import_uses_named_columns_and_reports_lines() {
        let conn = crate::testutil::seeded_conn();
        let content = "交易时间,收/支,金额,付款账户,分类,备注\r\n\
2026-03-01 12:00:00,支出,12.34,现金,餐饮,午饭\r\n\
2026-03-01 13:00:00,支出,not-a-number,现金,餐饮,坏行\r\n";
        let (header_row, columns) = preview_csv_columns(content).unwrap();
        assert_eq!(header_row, 0);
        assert_eq!(columns.len(), 6);
        let mapping = CsvColumnMapping {
            detail_type: "收/支".into(),
            date: "交易时间".into(),
            amount: "金额".into(),
            account: "付款账户".into(),
            category: "分类".into(),
            remark: "备注".into(),
            ..Default::default()
        };
        let report = import_book_from_mapped_str(
            &conn,
            seed::DEFAULT_BOOK_ID,
            CST,
            content,
            &mapping,
            1_795_860_000_000,
            "csv-mapped",
            "synthetic.csv",
        )
        .unwrap();
        assert_eq!(report.total, 2);
        assert_eq!(report.imported, 1);
        assert_eq!(report.skipped, 1);
        assert_eq!(report.issues.len(), 1);
        // 第 3 行是坏行（表头 1 + 两行数据）
        assert_eq!(report.issues[0].line, 3);
        let rows = DetailRepo::new(&conn)
            .list_by_range(seed::DEFAULT_BOOK_ID, 0, i64::MAX)
            .unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].amount_cents, 1_234);
        assert_eq!(rows[0].remark.as_deref(), Some("午饭"));

        // 缺少必需列 → 拒绝且不落库。
        let bad = CsvColumnMapping {
            detail_type: "收/支".into(),
            date: "交易时间".into(),
            amount: "金额".into(),
            account: "不存在的账户列".into(),
            ..Default::default()
        };
        assert!(import_book_from_mapped_str(
            &conn,
            seed::DEFAULT_BOOK_ID,
            CST,
            content,
            &bad,
            1,
            "csv-mapped",
            "x.csv"
        )
        .is_err());
    }

    // ===== ADR-0049：按账本 + 文件摘要 + 列映射识别重复导入 =====

    /// 临时目录（测试自清理）。
    fn temp_dir(tag: &str) -> std::path::PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "rstar-csvio-{tag}-{}-{:?}",
            std::process::id(),
            std::thread::current().id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn batch_count(conn: &Connection) -> i64 {
        conn.query_row("SELECT COUNT(*) FROM import_batches", [], |r| r.get(0))
            .unwrap()
    }

    const ONE_ROW_CSV: &str =
        "类型,日期,大类,小类,金额,账户,账户2,报销,备注,图片,角色,标签,币种,商家\r\n\
         支出,2026-11-06 12:00:00,餐饮,午餐,23.45,现金,,,,,,,人民币,\r\n";

    /// 同一文件第二次导入被拒（双击/重试不多建批次），显式确认后各建一批。
    #[test]
    fn same_file_import_is_rejected_until_confirmed() {
        let conn = seeded_conn();
        let dir = temp_dir("dup-confirm");
        let path = dir.join("ledger.csv");
        std::fs::write(&path, ONE_ROW_CSV).unwrap();

        let first = import_book_from_path(
            &conn,
            seed::DEFAULT_BOOK_ID,
            CST,
            &path,
            utc_ms(2026, 11, 28, 0, 0, 0),
        )
        .unwrap();
        let err = import_book_from_path(
            &conn,
            seed::DEFAULT_BOOK_ID,
            CST,
            &path,
            utc_ms(2026, 11, 28, 0, 1, 0),
        )
        .unwrap_err();
        let msg = err.to_string();
        assert!(msg.contains("重复导入"), "{msg}");
        assert!(
            msg.contains(&format!("#{}", first.batch_id.unwrap())),
            "{msg}"
        );
        // 拒绝发生在写库前：没有只含 0 行的第三批。
        assert_eq!(batch_count(&conn), 1);

        let again = import_book_from_path_with(
            &conn,
            seed::DEFAULT_BOOK_ID,
            CST,
            &path,
            utc_ms(2026, 11, 28, 0, 2, 0),
            true,
        )
        .unwrap();
        assert_ne!(first.batch_id, again.batch_id);
        assert_eq!(batch_count(&conn), 2);
        assert_eq!(
            DetailRepo::new(&conn)
                .list_by_range(seed::DEFAULT_BOOK_ID, 0, i64::MAX)
                .unwrap()
                .len(),
            2
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// 导入失败（余额重算报错）时批次、明细、身份键一并回滚；修好后可重导。
    #[test]
    fn failed_import_rolls_back_batch_details_and_identity() {
        let conn = seeded_conn();
        let dir = temp_dir("dup-fail");
        let path = dir.join("ledger.csv");
        std::fs::write(&path, ONE_ROW_CSV).unwrap();
        conn.execute_batch(
            "CREATE TRIGGER fail_balance BEFORE UPDATE OF balance_cents ON accounts
             BEGIN SELECT RAISE(ABORT, 'boom'); END;",
        )
        .unwrap();
        assert!(import_book_from_path(
            &conn,
            seed::DEFAULT_BOOK_ID,
            CST,
            &path,
            utc_ms(2026, 11, 28, 0, 0, 0),
        )
        .is_err());
        assert_eq!(batch_count(&conn), 0);
        assert_eq!(
            DetailRepo::new(&conn)
                .list_by_range(seed::DEFAULT_BOOK_ID, 0, i64::MAX)
                .unwrap()
                .len(),
            0
        );
        assert!(ConfigRepo::new(&conn)
            .list_prefix("import_fp:")
            .unwrap()
            .is_empty());

        // 故障解除后同一文件可正常导入：失败没有把它记成「已导入」。
        conn.execute_batch("DROP TRIGGER fail_balance;").unwrap();
        import_book_from_path(
            &conn,
            seed::DEFAULT_BOOK_ID,
            CST,
            &path,
            utc_ms(2026, 11, 28, 0, 1, 0),
        )
        .unwrap();
        assert_eq!(batch_count(&conn), 1);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// 跨重启仍能识别：身份落在库里（configs），不是进程内缓存。
    #[test]
    fn duplicate_identity_survives_reopen() {
        let dir = temp_dir("dup-reopen");
        let db = dir.join("ledger.db");
        let path = dir.join("ledger.csv");
        std::fs::write(&path, ONE_ROW_CSV).unwrap();
        {
            let conn = crate::testutil::test_open(&db).unwrap();
            seed::seed_default_data(&conn).unwrap();
            import_book_from_path(
                &conn,
                seed::DEFAULT_BOOK_ID,
                CST,
                &path,
                utc_ms(2026, 11, 28, 0, 0, 0),
            )
            .unwrap();
        }
        // 重开连接 == 重启后的进程。
        let conn = crate::testutil::test_open(&db).unwrap();
        let err = import_book_from_path(
            &conn,
            seed::DEFAULT_BOOK_ID,
            CST,
            &path,
            utc_ms(2026, 11, 28, 0, 5, 0),
        )
        .unwrap_err();
        assert!(err.to_string().contains("重复导入"), "{err}");
        assert_eq!(batch_count(&conn), 1);
        drop(conn);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// 撤销后允许重导（显式操作），并建出新批次。
    #[test]
    fn undo_then_reimport_same_file_is_allowed() {
        let conn = seeded_conn();
        let dir = temp_dir("dup-undo");
        let path = dir.join("ledger.csv");
        std::fs::write(&path, ONE_ROW_CSV).unwrap();
        let first = import_book_from_path(
            &conn,
            seed::DEFAULT_BOOK_ID,
            CST,
            &path,
            utc_ms(2026, 11, 28, 0, 0, 0),
        )
        .unwrap();
        undo_import_batch(&conn, seed::DEFAULT_BOOK_ID, first.batch_id.unwrap()).unwrap();
        let second = import_book_from_path(
            &conn,
            seed::DEFAULT_BOOK_ID,
            CST,
            &path,
            utc_ms(2026, 11, 28, 0, 1, 0),
        )
        .unwrap();
        assert_ne!(first.batch_id, second.batch_id);
        assert_eq!(
            DetailRepo::new(&conn)
                .list_by_range(seed::DEFAULT_BOOK_ID, 0, i64::MAX)
                .unwrap()
                .len(),
            1
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// 映射身份：同一文件换映射不算重复；同文件同映射才算。
    #[test]
    fn mapped_import_duplicate_uses_mapping_identity() {
        let conn = seeded_conn();
        let content = "收/支,交易时间,金额,付款账户,备注,备用列\n\
                       支出,2026-11-06 12:00:00,12.34,现金,午饭,A\n";
        let with_remark = CsvColumnMapping {
            detail_type: "收/支".into(),
            date: "交易时间".into(),
            amount: "金额".into(),
            account: "付款账户".into(),
            remark: "备注".into(),
            ..Default::default()
        };
        // 映射身份不同（备注列不参与）→ 允许再导。
        let without_remark = CsvColumnMapping {
            remark: String::new(),
            ..with_remark.clone()
        };
        import_book_from_mapped_str(
            &conn,
            seed::DEFAULT_BOOK_ID,
            CST,
            content,
            &with_remark,
            utc_ms(2026, 11, 28, 0, 0, 0),
            "csv-mapped",
            "x.csv",
        )
        .unwrap();
        import_book_from_mapped_str(
            &conn,
            seed::DEFAULT_BOOK_ID,
            CST,
            content,
            &without_remark,
            utc_ms(2026, 11, 28, 0, 1, 0),
            "csv-mapped",
            "x.csv",
        )
        .unwrap();
        // 同一映射再来一次 → 拒绝。
        let err = import_book_from_mapped_str(
            &conn,
            seed::DEFAULT_BOOK_ID,
            CST,
            content,
            &without_remark,
            utc_ms(2026, 11, 28, 0, 2, 0),
            "csv-mapped",
            "x.csv",
        )
        .unwrap_err();
        assert!(err.to_string().contains("重复导入"), "{err}");
        assert_eq!(batch_count(&conn), 2);
    }

    /// 文本通道误选 OLE2 文档：按魔数给出「用小星导入」提示，不暴露 UTF-8/IO 错误。
    #[test]
    fn csv_text_read_rejects_ole2_with_actionable_hint() {
        let dir = std::env::temp_dir().join(format!("rstar_csv_ole2_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let p = dir.join("xxjz.xls");
        let mut bytes = vec![0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1];
        bytes.extend_from_slice(&[0x00, 0xFF, 0x80, 0x00]);
        std::fs::write(&p, &bytes).unwrap();

        let err = read_csv_text(&p).unwrap_err().to_string();
        assert!(err.contains("不是 CSV 文本文件"), "{err}");
        assert!(err.contains("从小星导入"), "{err}");
        assert!(!err.contains("文件 IO 错误"), "{err}");
        assert!(!err.contains("valid UTF-8"), "{err}");
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// ZIP（含 .xlsx）同样按魔数识别，避免把压缩包当文本解码。
    #[test]
    fn csv_text_read_rejects_zip_with_actionable_hint() {
        let dir = std::env::temp_dir().join(format!("rstar_csv_zip_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let p = dir.join("book.xlsx");
        std::fs::write(&p, b"PK\x03\x04rest-of-zip").unwrap();

        let err = read_csv_text(&p).unwrap_err().to_string();
        assert!(err.contains("不是 CSV 文本文件"), "{err}");
        assert!(err.contains("ZIP"), "{err}");
        assert!(!err.contains("valid UTF-8"), "{err}");
        let _ = std::fs::remove_dir_all(&dir);
    }

    // ===== C9：CSV v1/v2 收紧与 v3 纯函数 =====

    #[allow(clippy::too_many_arguments)]
    fn v2_record(
        ty: &str,
        date: &str,
        group: &str,
        category: &str,
        amount: &str,
        account: &str,
        currency: &str,
        base: &str,
        orig: &str,
        rate: &str,
    ) -> String {
        let fields = [
            ty, date, group, category, amount, account, "", "", "", "", "", "", currency, "", base,
            orig, rate,
        ];
        fields
            .iter()
            .map(|f| csv_escape(f))
            .collect::<Vec<_>>()
            .join(",")
    }

    fn v3_record(
        amount: &str,
        account: &str,
        currency: &str,
        base: &str,
        orig: &str,
        rate_e8: &str,
        rate_date: &str,
        source: &str,
    ) -> Vec<String> {
        [
            "支出",
            "2026-12-15 10:00:00",
            "餐饮",
            "午餐",
            amount,
            account,
            "",
            "",
            "",
            "",
            "",
            "",
            currency,
            "",
            base,
            orig,
            rate_e8,
            rate_date,
            source,
        ]
        .into_iter()
        .map(str::to_string)
        .collect()
    }

    fn add_v2_currency(
        conn: &Connection,
        code: &str,
        name: &str,
        enabled: bool,
        unknown: bool,
    ) -> i64 {
        CurrencyRepo::new(conn)
            .insert(&Currency {
                code: code.into(),
                name: name.into(),
                rate_x1000: 1000,
                enabled,
                decimals: 2,
                decimals_unknown: unknown,
                ..Default::default()
            })
            .unwrap()
    }

    fn add_book_with_account(conn: &Connection, book_id: i64, currency_id: i64) {
        conn.execute(
            "INSERT INTO books(id, name, currency_id, month_start, theme, sort)
             VALUES (?1, ?2, ?3, 1, 1, 0)",
            rusqlite::params![book_id, format!("Book{book_id}"), currency_id],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO accounts(id, book_id, type, name, currency_id)
             VALUES (?1, ?2, 0, '现金', ?3)",
            rusqlite::params![book_id * 10, book_id, currency_id],
        )
        .unwrap();
    }

    fn v2_import(conn: &Connection, book_id: i64, rows: &[String]) -> ImportReport {
        let mut csv = String::from(HEADER_V2);
        csv.push_str("\r\n");
        for row in rows {
            csv.push_str(row);
            csv.push_str("\r\n");
        }
        import_book_from_str(conn, book_id, CST, &csv, utc_ms(2026, 11, 28, 0, 0, 0)).unwrap()
    }

    #[test]
    fn csv_v1_rejects_foreign_unknown_and_writes_identity() {
        let conn = seeded_conn();
        add_usd(&conn);
        let records = [
            "支出,2026-11-01 08:00:00,餐饮,午餐,12.34,现金,,,,,,,,".to_string(),
            "支出,2026-11-01 08:01:00,餐饮,午餐,5,现金,,,,,,,美元,".to_string(),
            "支出,2026-11-01 08:02:00,餐饮,午餐,5,现金,,,,,,,XYZ,".to_string(),
            "支出,2026-11-01 08:03:00,餐饮,午餐,5,现金,,,,,,,usd,".to_string(),
        ];
        let mut csv = String::from(HEADER);
        csv.push_str("\r\n");
        for r in &records {
            csv.push_str(r);
            csv.push_str("\r\n");
        }
        let report = import_book_from_str(
            &conn,
            seed::DEFAULT_BOOK_ID,
            CST,
            &csv,
            utc_ms(2026, 11, 28, 0, 0, 0),
        )
        .unwrap();
        assert_eq!(report.imported, 1);
        assert_eq!(report.skipped, 3);
        let reasons: Vec<&str> = report.issues.iter().map(|i| i.reason.as_str()).collect();
        assert!(reasons.contains(&REASON_V1_FOREIGN_CURRENCY), "{reasons:?}");
        assert!(reasons.contains(&REASON_CURRENCY_UNKNOWN), "{reasons:?}");
        let rows = DetailRepo::new(&conn)
            .list_by_range(seed::DEFAULT_BOOK_ID, 0, i64::MAX)
            .unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].amount_cents, 1234);
        assert_eq!(rows[0].currency_id, seed::RMB_ID);
        assert_eq!(rows[0].currency_rate_x1000, 1000);
        assert_eq!(
            DetailRepo::new(&conn)
                .currency_snapshot(rows[0].id)
                .unwrap(),
            (100_000_000, String::new(), "identity".to_string(), false)
        );
    }

    #[test]
    fn csv_currency_disabled_and_unknown_decimals_reasons() {
        let conn = seeded_conn();
        add_v2_currency(&conn, "GBP", "英镑", false, false);
        add_v2_currency(&conn, "JPY", "日元", true, true);
        let rows = vec![
            v2_record(
                "支出",
                "2026-11-01 08:00:00",
                "餐饮",
                "午餐",
                "100.00",
                "现金",
                "人民币",
                "100.00",
                "",
                "1000",
            ),
            v2_record(
                "支出",
                "2026-11-01 08:01:00",
                "餐饮",
                "午餐",
                "10.00",
                "现金",
                "GBP",
                "90.00",
                "10.00",
                "9000",
            ),
            v2_record(
                "支出",
                "2026-11-01 08:02:00",
                "餐饮",
                "午餐",
                "10.00",
                "现金",
                "JPY",
                "90.00",
                "10.00",
                "9000",
            ),
            v2_record(
                "支出",
                "2026-11-01 08:03:00",
                "餐饮",
                "午餐",
                "10.00",
                "现金",
                "ZZZ",
                "90.00",
                "10.00",
                "9000",
            ),
        ];
        let report = v2_import(&conn, seed::DEFAULT_BOOK_ID, &rows);
        assert_eq!(report.imported, 1);
        assert_eq!(report.skipped, 3);
        let reasons: Vec<&str> = report.issues.iter().map(|i| i.reason.as_str()).collect();
        assert!(reasons.contains(&REASON_CURRENCY_DISABLED), "{reasons:?}");
        assert!(
            reasons.contains(&REASON_CURRENCY_DECIMALS_UNSUPPORTED),
            "{reasons:?}"
        );
        assert!(reasons.contains(&REASON_CURRENCY_UNKNOWN), "{reasons:?}");
    }

    #[test]
    fn csv_amount_over_max_rejected_without_truncation() {
        let conn = seeded_conn();
        let max_text = "100000000000.00"; // 1e13 分
        let over_text = "100000000000.01"; // 1e13 + 1 分
        let rows = vec![
            v2_record(
                "支出",
                "2026-11-01 08:00:00",
                "餐饮",
                "午餐",
                over_text,
                "现金",
                "人民币",
                over_text,
                "",
                "1000",
            ),
            v2_record(
                "支出",
                "2026-11-01 08:01:00",
                "餐饮",
                "午餐",
                max_text,
                "现金",
                "人民币",
                max_text,
                "",
                "1000",
            ),
        ];
        let report = v2_import(&conn, seed::DEFAULT_BOOK_ID, &rows);
        assert_eq!(report.imported, 1);
        assert_eq!(report.skipped, 1);
        assert_eq!(report.issues[0].reason, REASON_AMOUNT_OVERFLOW);
        let rows = DetailRepo::new(&conn)
            .list_by_range(seed::DEFAULT_BOOK_ID, 0, i64::MAX)
            .unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].amount_cents, MAX_CONVERT_AMOUNT_CENTS);
    }

    #[test]
    fn v2_currency_code_preferred_then_name_fallback() {
        let conn = seeded_conn();
        let usd = add_usd(&conn);
        let rows = vec![
            v2_record(
                "支出",
                "2026-11-01 08:00:00",
                "餐饮",
                "午餐",
                "100.00",
                "现金",
                "人民币",
                "100.00",
                "",
                "1000",
            ),
            v2_record(
                "支出",
                "2026-11-01 08:01:00",
                "餐饮",
                "午餐",
                "1.00",
                "现金",
                "usd",
                "6.50",
                "1.00",
                "6500",
            ),
            v2_record(
                "支出",
                "2026-11-01 08:02:00",
                "餐饮",
                "午餐",
                "2.00",
                "现金",
                "美元",
                "13.00",
                "2.00",
                "6500",
            ),
        ];
        let report = v2_import(&conn, seed::DEFAULT_BOOK_ID, &rows);
        assert_eq!(report.imported, 3);
        assert_eq!(report.skipped, 0);
        let rows = DetailRepo::new(&conn)
            .list_by_range(seed::DEFAULT_BOOK_ID, 0, i64::MAX)
            .unwrap();
        let base = rows
            .iter()
            .find(|d| d.currency_id == seed::RMB_ID)
            .expect("基准行");
        assert_eq!(base.amount_cents, 10000);
        assert_eq!(
            DetailRepo::new(&conn).currency_snapshot(base.id).unwrap(),
            (100_000_000, String::new(), "identity".to_string(), false)
        );
        let foreign: Vec<_> = rows.iter().filter(|d| d.currency_id == usd).collect();
        assert_eq!(foreign.len(), 2);
        let mut pairs: Vec<(i64, Option<i64>)> = foreign
            .iter()
            .map(|d| (d.amount_cents, d.currency_amount_cents))
            .collect();
        pairs.sort_unstable_by_key(|(base, _)| *base);
        assert_eq!(pairs, vec![(650, Some(100)), (1300, Some(200))]);
    }

    #[test]
    fn v2_base_row_invalid_variants() {
        let conn = seeded_conn();
        let rows = vec![
            // 第 5 列与第 15 列不相等
            v2_record(
                "支出",
                "2026-11-01 08:00:00",
                "餐饮",
                "午餐",
                "10.00",
                "现金",
                "人民币",
                "11.00",
                "",
                "1000",
            ),
            // 第 17 列非 1000
            v2_record(
                "支出",
                "2026-11-01 08:01:00",
                "餐饮",
                "午餐",
                "10.00",
                "现金",
                "人民币",
                "10.00",
                "",
                "0",
            ),
            // 基准金额缺失
            v2_record(
                "支出",
                "2026-11-01 08:02:00",
                "餐饮",
                "午餐",
                "10.00",
                "现金",
                "人民币",
                "",
                "",
                "",
            ),
        ];
        let report = v2_import(&conn, seed::DEFAULT_BOOK_ID, &rows);
        assert_eq!(report.imported, 0);
        assert_eq!(report.skipped, 3);
        assert!(report
            .issues
            .iter()
            .all(|i| i.reason == REASON_V2_BASE_ROW_INVALID));
    }

    #[test]
    fn v2_foreign_row_invalid_and_rate_invalid_variants() {
        let conn = seeded_conn();
        let usd = add_usd(&conn);
        let base_row = || {
            v2_record(
                "支出",
                "2026-11-01 08:00:00",
                "餐饮",
                "午餐",
                "100.00",
                "现金",
                "人民币",
                "100.00",
                "",
                "1000",
            )
        };
        let bad_rows = vec![
            // 原币为 0 且基准非 0
            v2_record(
                "支出",
                "2026-11-01 08:01:00",
                "餐饮",
                "午餐",
                "0",
                "现金",
                "USD",
                "1.00",
                "0",
                "6500",
            ),
            // 原币 > 0 且基准为 0 → underflow
            v2_record(
                "支出",
                "2026-11-01 08:02:00",
                "餐饮",
                "午餐",
                "1.00",
                "现金",
                "USD",
                "0",
                "1.00",
                "6500",
            ),
            // 汇率非整数
            v2_record(
                "支出",
                "2026-11-01 08:03:00",
                "餐饮",
                "午餐",
                "1.00",
                "现金",
                "USD",
                "6.50",
                "1.00",
                "abc",
            ),
            // 汇率为负
            v2_record(
                "支出",
                "2026-11-01 08:04:00",
                "餐饮",
                "午餐",
                "1.00",
                "现金",
                "USD",
                "6.50",
                "1.00",
                "-1",
            ),
            // 汇率越上界
            v2_record(
                "支出",
                "2026-11-01 08:05:00",
                "餐饮",
                "午餐",
                "1.00",
                "现金",
                "USD",
                "6.50",
                "1.00",
                "10000001",
            ),
            // 第 5 列金额与原币金额不一致
            v2_record(
                "支出",
                "2026-11-01 08:06:00",
                "餐饮",
                "午餐",
                "2.00",
                "现金",
                "USD",
                "6.50",
                "1.00",
                "6500",
            ),
            // 同为主币但有原币金额 → foreign_row_invalid
            v2_record(
                "支出",
                "2026-11-01 08:07:00",
                "餐饮",
                "午餐",
                "1.00",
                "现金",
                "人民币",
                "6.50",
                "1.00",
                "6500",
            ),
        ];
        let mut rows = vec![base_row()];
        rows.extend(bad_rows);
        let report = v2_import(&conn, seed::DEFAULT_BOOK_ID, &rows);
        assert_eq!(report.imported, 1);
        assert_eq!(report.skipped, 7);
        let reasons: Vec<&str> = report.issues.iter().map(|i| i.reason.as_str()).collect();
        assert!(
            reasons.contains(&REASON_V2_FOREIGN_ROW_INVALID),
            "{reasons:?}"
        );
        assert!(reasons.contains(&REASON_V2_RATE_UNDERFLOW), "{reasons:?}");
        assert!(reasons.contains(&REASON_V2_RATE_INVALID), "{reasons:?}");
        let _ = usd;
    }

    #[test]
    fn v2_tolerance_boundary_and_authoritative_base() {
        let conn = seeded_conn();
        let usd = add_usd(&conn);
        let rows = vec![
            v2_record(
                "支出",
                "2026-11-01 08:00:00",
                "餐饮",
                "午餐",
                "100.00",
                "现金",
                "人民币",
                "100.00",
                "",
                "1000",
            ),
            // 100 USD @7.123：精确 71230 分；+6 分落在容差边界内，基准金额权威
            v2_record(
                "支出",
                "2026-11-01 08:01:00",
                "餐饮",
                "午餐",
                "100.00",
                "现金",
                "USD",
                "712.36",
                "100.00",
                "7123",
            ),
            // +7 分超出容差
            v2_record(
                "支出",
                "2026-11-01 08:02:00",
                "餐饮",
                "午餐",
                "100.00",
                "现金",
                "USD",
                "712.37",
                "100.00",
                "7123",
            ),
        ];
        let report = v2_import(&conn, seed::DEFAULT_BOOK_ID, &rows);
        assert_eq!(report.imported, 2);
        assert_eq!(report.skipped, 1);
        assert_eq!(report.issues[0].reason, REASON_V2_RATE_MISMATCH);
        let rows = DetailRepo::new(&conn)
            .list_by_range(seed::DEFAULT_BOOK_ID, 0, i64::MAX)
            .unwrap();
        let foreign = rows
            .iter()
            .find(|d| d.currency_id == usd)
            .expect("容差内行应入库");
        assert_eq!(foreign.amount_cents, 71236, "基准金额原样入库");
        assert_eq!(foreign.currency_amount_cents, Some(10000));
        assert_eq!(foreign.currency_rate_x1000, 7123);
        let expected_e8 = round_div_half_up(71_236_i128 * 100_000_000, 10_000).unwrap();
        assert_eq!(
            DetailRepo::new(&conn)
                .currency_snapshot(foreign.id)
                .unwrap(),
            (expected_e8, String::new(), "csv_v2".to_string(), true)
        );
    }

    #[test]
    fn v2_zero_decimal_target_tolerance_boundary() {
        let conn = seeded_conn();
        let jpy = add_v2_currency(&conn, "JPY", "日元", true, false);
        {
            let repo = CurrencyRepo::new(&conn);
            let mut c = repo.get(jpy).unwrap();
            c.decimals = 0;
            repo.update(&c).unwrap();
        }
        let book_id = 7;
        add_book_with_account(&conn, book_id, jpy);
        let rows = vec![
            // 本币为 JPY（0 位）：基准行
            v2_record(
                "支出",
                "2026-11-01 08:00:00",
                "",
                "",
                "100.00",
                "现金",
                "JPY",
                "100.00",
                "",
                "1000",
            ),
            // 1000 CNY @24.199：精确 2419900 分（0 位主币的分值）；+100 分（tol 100）内
            v2_record(
                "支出",
                "2026-11-01 08:01:00",
                "",
                "",
                "1000.00",
                "现金",
                "CNY",
                "24200.00",
                "1000.00",
                "24199",
            ),
            // +200 分超出 tol=100 的容差
            v2_record(
                "支出",
                "2026-11-01 08:02:00",
                "",
                "",
                "1000.00",
                "现金",
                "CNY",
                "24201.00",
                "1000.00",
                "24199",
            ),
        ];
        let report = v2_import(&conn, book_id, &rows);
        assert_eq!(report.imported, 2);
        assert_eq!(report.skipped, 1);
        assert_eq!(report.issues[0].reason, REASON_V2_RATE_MISMATCH);
        let rows = DetailRepo::new(&conn)
            .list_by_range(book_id, 0, i64::MAX)
            .unwrap();
        let foreign = rows
            .iter()
            .find(|d| d.currency_id == seed::RMB_ID && d.currency_amount_cents.is_some())
            .expect("外币行应入库");
        assert_eq!(foreign.amount_cents, 2_420_000);
    }

    #[test]
    fn v2_export_import_roundtrip_usd_71234() {
        let src = seeded_conn();
        let usd = add_usd(&src);
        let t = utc_ms(2026, 11, 3, 10, 0, 0);
        seed_expense(&src, t - 60_000, 100, "base");
        DetailRepo::new(&src)
            .insert(&Detail {
                book_id: seed::DEFAULT_BOOK_ID,
                detail_type: detail_type::EXPENSE,
                from_src: source::MANUAL,
                time_ms: t,
                amount_cents: 71_234,
                currency_id: usd,
                currency_amount_cents: Some(10_000),
                currency_rate_x1000: 7123,
                account_id: Some(seed::DEFAULT_ACCOUNT_ID),
                last_update_ms: t,
                ..Default::default()
            })
            .unwrap();
        let (csv, _) = export_book_to_string(&src, seed::DEFAULT_BOOK_ID, 0).unwrap();
        let dst = seeded_conn();
        let dst_usd = add_usd(&dst);
        let report = import_book_from_str(
            &dst,
            seed::DEFAULT_BOOK_ID,
            0,
            &csv,
            utc_ms(2026, 11, 28, 0, 0, 0),
        )
        .unwrap();
        assert_eq!(report.imported, 2, "{report:?}");
        let rows = DetailRepo::new(&dst)
            .list_by_range(seed::DEFAULT_BOOK_ID, 0, i64::MAX)
            .unwrap();
        let foreign = rows.iter().find(|d| d.currency_id == dst_usd).unwrap();
        assert_eq!(foreign.amount_cents, 71_234);
        assert_eq!(foreign.currency_amount_cents, Some(10_000));
        assert_eq!(foreign.currency_rate_x1000, 7123);
        assert_eq!(
            DetailRepo::new(&dst).currency_snapshot(foreign.id).unwrap(),
            (712_340_000, String::new(), "csv_v2".to_string(), true)
        );
    }

    #[test]
    fn v2_export_import_roundtrip_jpy_24_199() {
        let src = seeded_conn();
        let jpy = add_v2_currency(&src, "JPY", "日元", true, false);
        {
            let repo = CurrencyRepo::new(&src);
            let mut c = repo.get(jpy).unwrap();
            c.decimals = 0;
            repo.update(&c).unwrap();
        }
        let t = utc_ms(2026, 11, 3, 10, 0, 0);
        seed_expense(&src, t - 60_000, 100, "base");
        DetailRepo::new(&src)
            .insert(&Detail {
                book_id: seed::DEFAULT_BOOK_ID,
                detail_type: detail_type::EXPENSE,
                from_src: source::MANUAL,
                time_ms: t,
                amount_cents: 4_800,
                currency_id: jpy,
                currency_amount_cents: Some(116_200),
                currency_rate_x1000: 41,
                account_id: Some(seed::DEFAULT_ACCOUNT_ID),
                last_update_ms: t,
                ..Default::default()
            })
            .unwrap();
        let (csv, _) = export_book_to_string(&src, seed::DEFAULT_BOOK_ID, 0).unwrap();
        let dst = seeded_conn();
        let dst_jpy = add_v2_currency(&dst, "JPY", "日元", true, false);
        {
            let repo = CurrencyRepo::new(&dst);
            let mut c = repo.get(dst_jpy).unwrap();
            c.decimals = 0;
            repo.update(&c).unwrap();
        }
        let report = import_book_from_str(
            &dst,
            seed::DEFAULT_BOOK_ID,
            0,
            &csv,
            utc_ms(2026, 11, 28, 0, 0, 0),
        )
        .unwrap();
        assert_eq!(report.imported, 2, "{report:?}");
        let rows = DetailRepo::new(&dst)
            .list_by_range(seed::DEFAULT_BOOK_ID, 0, i64::MAX)
            .unwrap();
        let foreign = rows.iter().find(|d| d.currency_id == dst_jpy).unwrap();
        assert_eq!(foreign.amount_cents, 4_800);
        assert_eq!(foreign.currency_amount_cents, Some(116_200));
        assert_eq!(foreign.currency_rate_x1000, 41);
        let expected = round_div_half_up(4_800_i128 * 100_000_000, 116_200).unwrap();
        let snap = DetailRepo::new(&dst).currency_snapshot(foreign.id).unwrap();
        assert_eq!(snap.0, expected);
        assert_eq!(snap.2, "csv_v2");
        assert!(snap.3);
    }

    #[test]
    fn v2_export_import_roundtrip_vnd_zero_mirror() {
        let src = seeded_conn();
        let vnd = add_v2_currency(&src, "VND", "越南盾", true, false);
        {
            let repo = CurrencyRepo::new(&src);
            let mut c = repo.get(vnd).unwrap();
            c.decimals = 0;
            repo.update(&c).unwrap();
        }
        let t = utc_ms(2026, 11, 3, 10, 0, 0);
        seed_expense(&src, t - 60_000, 100, "base");
        DetailRepo::new(&src)
            .insert(&Detail {
                book_id: seed::DEFAULT_BOOK_ID,
                detail_type: detail_type::EXPENSE,
                from_src: source::MANUAL,
                time_ms: t,
                amount_cents: 100,
                currency_id: vnd,
                currency_amount_cents: Some(350_000),
                currency_rate_x1000: 0,
                account_id: Some(seed::DEFAULT_ACCOUNT_ID),
                last_update_ms: t,
                ..Default::default()
            })
            .unwrap();
        let (csv, _) = export_book_to_string(&src, seed::DEFAULT_BOOK_ID, 0).unwrap();
        let dst = seeded_conn();
        let dst_vnd = add_v2_currency(&dst, "VND", "越南盾", true, false);
        {
            let repo = CurrencyRepo::new(&dst);
            let mut c = repo.get(dst_vnd).unwrap();
            c.decimals = 0;
            repo.update(&c).unwrap();
        }
        let report = import_book_from_str(
            &dst,
            seed::DEFAULT_BOOK_ID,
            0,
            &csv,
            utc_ms(2026, 11, 28, 0, 0, 0),
        )
        .unwrap();
        assert_eq!(report.imported, 2, "{report:?}");
        let rows = DetailRepo::new(&dst)
            .list_by_range(seed::DEFAULT_BOOK_ID, 0, i64::MAX)
            .unwrap();
        let foreign = rows.iter().find(|d| d.currency_id == dst_vnd).unwrap();
        assert_eq!(foreign.amount_cents, 100);
        assert_eq!(foreign.currency_amount_cents, Some(350_000));
        assert_eq!(foreign.currency_rate_x1000, 0, "0 镜像保留");
        let snap = DetailRepo::new(&dst).currency_snapshot(foreign.id).unwrap();
        assert_eq!(snap.0, 28_571);
        assert_eq!(snap.2, "csv_v2");
        assert!(snap.3);
    }

    #[test]
    fn v2_cross_base_cny_to_usd_rejects_foreign_row() {
        let dst = seeded_conn();
        let usd = add_usd(&dst);
        let book_id = 2;
        add_book_with_account(&dst, book_id, usd);
        let rows = vec![
            v2_record(
                "支出",
                "2026-11-01 08:00:00",
                "",
                "",
                "123.45",
                "现金",
                "人民币",
                "123.45",
                "",
                "1000",
            ),
            v2_record(
                "支出",
                "2026-11-01 08:01:00",
                "",
                "",
                "10.00",
                "现金",
                "EUR",
                "67.89",
                "10.00",
                "6500",
            ),
        ];
        let report = v2_import(&dst, book_id, &rows);
        assert_eq!(report.imported, 0);
        assert_eq!(report.skipped, 2);
        assert!(report
            .issues
            .iter()
            .all(|i| i.reason == REASON_V2_SOURCE_BASE_MISMATCH));
        assert!(DetailRepo::new(&dst)
            .list_by_range(book_id, 0, i64::MAX)
            .unwrap()
            .is_empty());
    }

    #[test]
    fn v2_all_foreign_no_base_rejected() {
        let dst = seeded_conn();
        add_usd(&dst);
        let rows = vec![v2_record(
            "支出",
            "2026-11-01 08:00:00",
            "餐饮",
            "午餐",
            "10.00",
            "现金",
            "USD",
            "65.00",
            "10.00",
            "6500",
        )];
        let report = v2_import(&dst, seed::DEFAULT_BOOK_ID, &rows);
        assert_eq!(report.imported, 0);
        assert_eq!(report.skipped, 1);
        assert_eq!(report.issues[0].reason, REASON_V2_SOURCE_BASE_UNKNOWN);
    }

    #[test]
    fn v2_export_non_rmb_base_roundtrip() {
        let conn = seeded_conn();
        let usd = add_usd(&conn);
        let book_id = 2;
        add_book_with_account(&conn, book_id, usd);
        let t = utc_ms(2026, 11, 3, 10, 0, 0);
        DetailRepo::new(&conn)
            .insert(&Detail {
                book_id,
                detail_type: detail_type::EXPENSE,
                from_src: source::MANUAL,
                time_ms: t,
                amount_cents: 12_345,
                currency_id: seed::RMB_ID,
                currency_rate_x1000: 1000,
                account_id: Some(book_id * 10),
                last_update_ms: t,
                ..Default::default()
            })
            .unwrap();
        let (csv, n) = export_book_to_string(&conn, book_id, 0).unwrap();
        assert_eq!(n, 1);
        assert!(
            csv.contains(",美元,"),
            "非 RMB 账本直记行按书主币名导出：{csv}"
        );
        let dst = seeded_conn();
        let dst_usd = add_usd(&dst);
        let dst_book = 3;
        add_book_with_account(&dst, dst_book, dst_usd);
        let report =
            import_book_from_str(&dst, dst_book, 0, &csv, utc_ms(2026, 11, 28, 0, 0, 0)).unwrap();
        assert_eq!(report.imported, 1, "{report:?}");
        let rows = DetailRepo::new(&dst)
            .list_by_range(dst_book, 0, i64::MAX)
            .unwrap();
        assert_eq!(rows[0].amount_cents, 12_345);
        assert_eq!(rows[0].currency_id, seed::RMB_ID);
    }

    #[test]
    fn v2_export_legacy_non_rmb_readonly_uses_cny_name() {
        let conn = seeded_conn();
        let usd = add_usd(&conn);
        let book_id = 2;
        add_book_with_account(&conn, book_id, usd);
        conn.execute(
            "UPDATE books SET currency_audit = 1 WHERE id = ?1",
            [book_id],
        )
        .unwrap();
        let t = utc_ms(2026, 11, 3, 10, 0, 0);
        DetailRepo::new(&conn)
            .insert(&Detail {
                book_id,
                detail_type: detail_type::EXPENSE,
                from_src: source::MANUAL,
                time_ms: t,
                amount_cents: 999,
                currency_id: seed::RMB_ID,
                currency_rate_x1000: 1000,
                account_id: Some(book_id * 10),
                last_update_ms: t,
                ..Default::default()
            })
            .unwrap();
        let (csv, n) = export_book_to_string(&conn, book_id, 0).unwrap();
        assert_eq!(n, 1);
        assert!(
            csv.contains(",人民币,"),
            "旧非 RMB 只读账本按 CNY 名导出：{csv}"
        );
        assert!(!csv.contains(",美元,"), "{csv}");
    }

    #[test]
    fn v3_header_has_19_columns() {
        assert_eq!(
            HEADER_V3,
            "类型,日期,大类,小类,金额,账户,账户2,报销,备注,图片,角色,标签,币种代码,商家,基准金额,原币金额,汇率e8,汇率日期,汇率来源"
        );
    }

    #[test]
    fn v3_direct_row_rules_and_errors() {
        let cny = Currency {
            id: 0,
            code: "CNY".into(),
            name: "人民币".into(),
            enabled: true,
            decimals: 2,
            ..Default::default()
        };
        let usd = Currency {
            id: 1,
            code: "USD".into(),
            name: "美元".into(),
            enabled: true,
            decimals: 2,
            ..Default::default()
        };
        let currencies = vec![cny.clone(), usd];
        let mut short = v3_record("12.34", "现金", "CNY", "12.34", "", "", "", "");
        short.truncate(18);
        assert_eq!(
            validate_v3_row(&short, &cny, &currencies).unwrap_err(),
            REASON_V3_ROW_INVALID
        );
        let ok = validate_v3_row(
            &v3_record("12.34", "现金", "CNY", "12.34", "", "", "", ""),
            &cny,
            &currencies,
        )
        .unwrap();
        assert!(ok.direct);
        assert_eq!(ok.currency_id, 0);
        assert_eq!(ok.base_amount_cents, 1234);
        assert_eq!(ok.rate_e8, 100_000_000);
        assert_eq!(ok.rate_source, "identity");
        assert_eq!(
            validate_v3_row(
                &v3_record(
                    "12.34",
                    "现金",
                    "CNY",
                    "12.34",
                    "",
                    "100000000",
                    "",
                    "identity"
                ),
                &cny,
                &currencies
            )
            .unwrap()
            .rate_e8,
            100_000_000
        );
        assert_eq!(
            validate_v3_row(
                &v3_record("12.34", "现金", "USD", "12.34", "", "", "", ""),
                &cny,
                &currencies
            )
            .unwrap_err(),
            REASON_V3_BASE_ROW_INVALID
        );
        assert_eq!(
            validate_v3_row(
                &v3_record("12.34", "现金", "CNY", "12.35", "", "", "", ""),
                &cny,
                &currencies
            )
            .unwrap_err(),
            REASON_V3_BASE_ROW_INVALID
        );
        assert_eq!(
            validate_v3_row(
                &v3_record("12.34", "现金", "CNY", "12.34", "", "1000", "", ""),
                &cny,
                &currencies
            )
            .unwrap_err(),
            REASON_V3_RATE_INVALID
        );
        assert_eq!(
            validate_v3_row(
                &v3_record("12.34", "现金", "CNY", "12.34", "", "", "2026-01-01", ""),
                &cny,
                &currencies
            )
            .unwrap_err(),
            REASON_V3_BASE_ROW_INVALID
        );
        assert_eq!(
            validate_v3_row(
                &v3_record("12.34", "现金", "CNY", "12.34", "", "", "", "manual"),
                &cny,
                &currencies
            )
            .unwrap_err(),
            REASON_V3_RATE_SOURCE_INVALID
        );
    }

    #[test]
    fn v3_foreign_row_half_up_validation() {
        let cny = Currency {
            id: 0,
            code: "CNY".into(),
            name: "人民币".into(),
            enabled: true,
            decimals: 2,
            ..Default::default()
        };
        let usd = Currency {
            id: 1,
            code: "USD".into(),
            name: "美元".into(),
            enabled: true,
            decimals: 2,
            ..Default::default()
        };
        let currencies = vec![cny.clone(), usd];
        let ok = validate_v3_row(
            &v3_record(
                "100.00",
                "现金",
                "USD",
                "712.34",
                "100.00",
                "712340000",
                "2024-02-29",
                "frankfurter",
            ),
            &cny,
            &currencies,
        )
        .unwrap();
        assert!(!ok.direct);
        assert_eq!(ok.currency_id, 1);
        assert_eq!(ok.base_amount_cents, 71_234);
        assert_eq!(ok.original_amount_cents, Some(10_000));
        assert_eq!(ok.rate_e8, 712_340_000);
        assert_eq!(ok.rate_source, "frankfurter");
        // half-up：0.5 分向上进位为 1 分
        let half = validate_v3_row(
            &v3_record(
                "0.01", "现金", "USD", "0.01", "0.01", "50000000", "", "manual",
            ),
            &cny,
            &currencies,
        )
        .unwrap();
        assert_eq!(half.base_amount_cents, 1);
        assert_eq!(
            validate_v3_row(
                &v3_record(
                    "100.00",
                    "现金",
                    "USD",
                    "712.35",
                    "100.00",
                    "712340000",
                    "",
                    "manual",
                ),
                &cny,
                &currencies
            )
            .unwrap_err(),
            REASON_V3_RATE_MISMATCH
        );
        assert_eq!(
            validate_v3_row(
                &v3_record(
                    "100.00",
                    "现金",
                    "CNY",
                    "712.34",
                    "100.00",
                    "712340000",
                    "",
                    "manual"
                ),
                &cny,
                &currencies
            )
            .unwrap_err(),
            REASON_V3_FOREIGN_ROW_INVALID
        );
        assert_eq!(
            validate_v3_row(
                &v3_record(
                    "100.00",
                    "现金",
                    "USD",
                    "712.34",
                    "100.00",
                    "712340000",
                    "2024-02-29",
                    "identity",
                ),
                &cny,
                &currencies
            )
            .unwrap_err(),
            REASON_V3_RATE_SOURCE_INVALID
        );
        assert_eq!(
            validate_v3_row(
                &v3_record(
                    "100.00",
                    "现金",
                    "USD",
                    "712.34",
                    "100.00",
                    "712340000",
                    "2026-02-30",
                    "manual",
                ),
                &cny,
                &currencies
            )
            .unwrap_err(),
            REASON_V3_RATE_DATE_INVALID
        );
    }

    #[test]
    fn v3_rejects_three_decimal_unknown_disabled_and_bad_rates() {
        let cny = Currency {
            id: 0,
            code: "CNY".into(),
            name: "人民币".into(),
            enabled: true,
            decimals: 2,
            ..Default::default()
        };
        // 构造绕过 DB CHECK 的 3 位币种，纯函数必须拒绝。
        let kwd = Currency {
            id: 1,
            code: "KWD".into(),
            name: "科威特第纳尔".into(),
            enabled: true,
            decimals: 3,
            ..Default::default()
        };
        let old = Currency {
            id: 2,
            code: "JPY".into(),
            name: "日元".into(),
            enabled: true,
            decimals: 2,
            decimals_unknown: true,
            ..Default::default()
        };
        let disabled = Currency {
            id: 3,
            code: "GBP".into(),
            name: "英镑".into(),
            enabled: false,
            decimals: 2,
            ..Default::default()
        };
        let currencies = vec![cny.clone(), kwd, old, disabled];
        let row = |code: &str, rate: &str, date: &str, source: &str| {
            v3_record(
                "100.00", "现金", code, "650.00", "100.00", rate, date, source,
            )
        };
        assert_eq!(
            validate_v3_row(&row("KWD", "650000000", "", "manual"), &cny, &currencies).unwrap_err(),
            REASON_CURRENCY_DECIMALS_UNSUPPORTED
        );
        assert_eq!(
            validate_v3_row(&row("JPY", "650000000", "", "manual"), &cny, &currencies).unwrap_err(),
            REASON_CURRENCY_DECIMALS_UNSUPPORTED
        );
        assert_eq!(
            validate_v3_row(&row("GBP", "650000000", "", "manual"), &cny, &currencies).unwrap_err(),
            REASON_CURRENCY_DISABLED
        );
        assert_eq!(
            validate_v3_row(&row("ZZZ", "650000000", "", "manual"), &cny, &currencies).unwrap_err(),
            REASON_CURRENCY_UNKNOWN
        );
        let usd = Currency {
            id: 4,
            code: "USD".into(),
            name: "美元".into(),
            enabled: true,
            decimals: 2,
            ..Default::default()
        };
        let with_usd = vec![cny.clone(), usd];
        for bad_rate in ["0", "-1", "1000000000001", "abc", ""] {
            assert_eq!(
                validate_v3_row(&row("USD", bad_rate, "", "manual"), &cny, &with_usd).unwrap_err(),
                REASON_V3_RATE_INVALID,
                "rate={bad_rate}"
            );
        }
        assert_eq!(
            validate_v3_row(&row("USD", "650000000", "", "bogus"), &cny, &with_usd).unwrap_err(),
            REASON_V3_RATE_SOURCE_INVALID
        );
        assert_eq!(
            validate_v3_row(&row("USD", "650000000", "", ""), &cny, &with_usd).unwrap_err(),
            REASON_V3_RATE_SOURCE_INVALID
        );
    }
}
