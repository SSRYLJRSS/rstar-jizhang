//! 多币种汇率/换算 bridge 内部实现（ADR-0077）。
//!
//! 稳定错误码统一通过 [`fx_err`] 构造，公开包装经 [`ensure_fx_error_prefix`]
//! 去除 `StorageError` 的 Display 前缀，保证 Dart 侧拿到 `FX_ERR:<code>: `。
//! 换算按 ADR §3.4 的唯一读取优先级执行，交叉汇率经 CNY 有理数合并后一次
//! half-up；本模块不保存任何浮点金额或汇率。联网开关的读取值 `enabled` 是
//! 「已同意（`fx_consent_version==1`）且未被显式关闭（`fx_enabled` 非
//! `"0"`/`"false"`）」的复合结果（ADR-0085）：未同意始终关闭，同意后缺键默认开启。

use std::collections::{BTreeMap, HashMap};

use rstar_core::currency::{
    cny_per_unit_from_e8, cny_per_unit_from_quote, convert_with_ratio, cross_ratio,
    derive_cache_from_quote_per_cny, iso_decimals_supported, parse_rate_e8_decimal,
    round_div_half_up, CurrencyError, RateRatio, MAX_CONVERT_AMOUNT_CENTS, MAX_RATE_E8, RATE_SCALE,
};
use rstar_storage::repo::{
    Book, BookRepo, ConfigRepo, Currency, CurrencyRepo, ExchangeRate, ExchangeRateRepo,
};
use rstar_storage::seed::RMB_ID;
use rstar_storage::StorageError;
use rusqlite::{Connection, OptionalExtension};

use crate::api::{
    BridgeError, CurrencyConversionDto, CurrencyConversionInput, FxCatalogMergeDto,
    FxCatalogMergeInput, FxRateDto, FxRateLegDto, FxSettingsDto, FxSettingsInput, FxStoreQuotesDto,
    FxStoreQuotesInput,
};

/// 稳定机器错误前缀；Dart 侧按 `FX_ERR:<code>:` 解析并映射本地化文案。
pub(crate) const FX_ERR_PREFIX: &str = "FX_ERR:";

/// 构造带稳定 `FX_ERR:<code>:` 前缀的存储层错误。
pub(crate) fn fx_err(code: &str, detail: impl Into<String>) -> StorageError {
    StorageError::Invalid(format!("{FX_ERR_PREFIX}{code}: {}", detail.into()))
}

/// 保证公开接口返回的 `BridgeError.message` 以 `FX_ERR:` 开头。
///
/// 非 FX 来源（如 SQLite 故障）统一归为 `internal`，Dart 侧回退通用本地化文案。
pub(crate) fn ensure_fx_error_prefix(mut e: BridgeError) -> BridgeError {
    match e.message.find(FX_ERR_PREFIX) {
        Some(0) => e,
        Some(idx) => {
            e.message = e.message[idx..].to_string();
            e
        }
        None => BridgeError {
            message: format!("{FX_ERR_PREFIX}internal: {}", e.message),
        },
    }
}

/// 换算引擎错误 → 稳定 `FX_ERR` 存储错误。
pub(crate) fn map_currency_err(err: CurrencyError) -> StorageError {
    match err {
        CurrencyError::DecimalsUnsupported(d) => {
            fx_err("decimals_unsupported", format!("decimals={d}"))
        }
        CurrencyError::RateMissing(detail) => fx_err("rate_missing", detail),
        CurrencyError::RateInvalid(detail) => fx_err("rate_invalid", detail),
        CurrencyError::AmountOverflow => fx_err("amount_overflow", "amount overflow"),
        CurrencyError::DecimalParse(detail) => {
            fx_err("rate_invalid", format!("decimal parse error: {detail}"))
        }
    }
}

/// 账本有效显示币种（`BookDto`/`AppInfo`/`CurrencyConversionDto` 共用）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct DisplayCurrency {
    pub(crate) code: String,
    pub(crate) symbol: String,
    pub(crate) decimals: i64,
    pub(crate) legacy_audit_read_only: bool,
}

/// 有效显示币种唯一 helper：旧非 RMB 待审计账本按 CNY 显示，其余按书币种。
///
/// `currency_id != 0 && currency_audit == 1` 为旧非 RMB 只读账本（Q3 A）；
/// CNY 任意 audit、新建非 RMB（audit=0）与已审计确认（audit=2）按书币种。
pub(crate) fn display_currency_for_book(
    currency_id: i64,
    currency_audit: i64,
    currencies: &HashMap<i64, Currency>,
) -> DisplayCurrency {
    if currency_id != RMB_ID && currency_audit == 1 {
        return DisplayCurrency {
            code: "CNY".to_string(),
            symbol: "¥".to_string(),
            decimals: 2,
            legacy_audit_read_only: true,
        };
    }
    let currency = currencies.get(&currency_id);
    let code = currency.map(|c| c.code.clone()).unwrap_or_else(|| {
        if currency_id == RMB_ID {
            "CNY".to_string()
        } else {
            currency_id.to_string()
        }
    });
    let symbol = currency.map(|c| c.symbol.clone()).unwrap_or_else(|| {
        if currency_id == RMB_ID {
            "¥".to_string()
        } else {
            String::new()
        }
    });
    let decimals = currency.map_or(2, |c| c.decimals);
    DisplayCurrency {
        code,
        symbol,
        decimals,
        legacy_audit_read_only: false,
    }
}

/// 未删除币种按 id 建索引（显示字段与换算币种解析共用）。
pub(crate) fn currency_map(conn: &Connection) -> Result<HashMap<i64, Currency>, StorageError> {
    Ok(CurrencyRepo::new(conn)
        .list_all()?
        .into_iter()
        .map(|c| (c.id, c))
        .collect())
}

/// 读取账本的 `currency_audit`；账本不存在映射为 `FX_ERR:book_not_found`。
pub(crate) fn book_currency_audit(conn: &Connection, book_id: i64) -> Result<i64, StorageError> {
    conn.query_row(
        "SELECT currency_audit FROM books WHERE id = ?1",
        [book_id],
        |row| row.get(0),
    )
    .map_err(|e| match e {
        rusqlite::Error::QueryReturnedNoRows => {
            fx_err("book_not_found", format!("book id={book_id}"))
        }
        other => StorageError::from(other),
    })
}

/// 唯一手动汇率写入 helper（`save_currency` 正 rate / `set_currency_rate` /
/// 后续 `fx_set_manual_rate` 共用）：写 `rate_e8`、`rate_source='manual'`、
/// `rate_date=''` 并镜像 `rate_x1000=round_half_up(rate_e8, 100_000)`。
///
/// 调用方负责开启事务以与同批写入保持原子性；CNY 行拒绝（`currency_read_only`）。
pub(crate) fn write_manual_rate_e8(
    conn: &Connection,
    currency_id: i64,
    rate_e8: i64,
) -> Result<(), StorageError> {
    if !(1..=MAX_RATE_E8).contains(&rate_e8) {
        return Err(fx_err(
            "rate_invalid",
            format!("rate_e8 out of range: {rate_e8}"),
        ));
    }
    if currency_id == RMB_ID {
        return Err(fx_err("currency_read_only", "CNY rate is read-only"));
    }
    let repo = CurrencyRepo::new(conn);
    let mut c = repo.get(currency_id).map_err(|e| match e {
        StorageError::NotFound(..) => {
            fx_err("currency_not_found", format!("currency id={currency_id}"))
        }
        other => other,
    })?;
    if c.id == RMB_ID || c.code.eq_ignore_ascii_case("CNY") {
        return Err(fx_err("currency_read_only", "CNY rate is read-only"));
    }
    let rate_x1000 = round_div_half_up(i128::from(rate_e8), 100_000).map_err(map_currency_err)?;
    c.rate_e8 = rate_e8;
    c.rate_x1000 = rate_x1000;
    c.rate_source = "manual".to_string();
    c.rate_date = String::new();
    c.rate_updated_ms = crate::api::wall_clock_ms();
    repo.update(&c)
}

/// 校验 `YYYY-MM-DD` 且为真实日历日期（不猜时区，ADR §5.1）。
pub(crate) fn is_valid_local_date(raw: &str) -> bool {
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

/// 某币种在交易日的 CNY-per-unit 有理数及对应腿信息。
struct ResolvedCny {
    ratio: RateRatio,
    leg: Option<FxRateLegDto>,
}

/// 按 ADR §3.4 唯一优先级解析某币种的 CNY-per-unit：
/// manual 优先；否则交易日历史表；否则旧 `currencies.rate_e8` 合法来源；
/// 均缺失返回 `rate_missing`（绝不静默 1:1）。
fn resolve_cny_per_unit(
    conn: &Connection,
    currency: &Currency,
    local_date: &str,
) -> Result<ResolvedCny, StorageError> {
    if currency.id == RMB_ID || currency.code.eq_ignore_ascii_case("CNY") {
        let ratio = cny_per_unit_from_e8(RMB_RATE_SCALE_FALLBACK).map_err(map_currency_err)?;
        return Ok(ResolvedCny { ratio, leg: None });
    }
    if currency.rate_source == "manual" {
        let ratio = cny_per_unit_from_e8(currency.rate_e8).map_err(map_currency_err)?;
        return Ok(ResolvedCny {
            ratio,
            leg: Some(FxRateLegDto {
                code: currency.code.clone(),
                cny_per_unit_e8_rounded: currency.rate_e8,
                rate_date: String::new(),
                source: "manual".to_string(),
                estimated: false,
            }),
        });
    }
    if let Some(resolved) =
        ExchangeRateRepo::new(conn).resolve_for_date("CNY", &currency.code, local_date)?
    {
        let quote_per_cny_e8 = resolved.rate.rate_e8;
        let ratio = cny_per_unit_from_quote(quote_per_cny_e8).map_err(map_currency_err)?;
        let rounded =
            derive_cache_from_quote_per_cny(quote_per_cny_e8).map_err(map_currency_err)?;
        return Ok(ResolvedCny {
            ratio,
            leg: Some(FxRateLegDto {
                code: currency.code.clone(),
                cny_per_unit_e8_rounded: rounded,
                rate_date: resolved.rate.rate_date,
                source: resolved.rate.source,
                estimated: resolved.estimated,
            }),
        });
    }
    if currency.rate_e8 > 0
        && matches!(
            currency.rate_source.as_str(),
            "legacy_x1000" | "frankfurter" | "ecb"
        )
    {
        let ratio = cny_per_unit_from_e8(currency.rate_e8).map_err(map_currency_err)?;
        return Ok(ResolvedCny {
            ratio,
            leg: Some(FxRateLegDto {
                code: currency.code.clone(),
                cny_per_unit_e8_rounded: currency.rate_e8,
                rate_date: currency.rate_date.clone(),
                source: currency.rate_source.clone(),
                estimated: true,
            }),
        });
    }
    Err(fx_err(
        "rate_missing",
        format!("no rate for {} on {local_date}", currency.code),
    ))
}

/// `1e8` 常量（`RATE_SCALE` 为 i128，CNY-per-unit identity 固定 1e8）。
const RMB_RATE_SCALE_FALLBACK: i64 = 100_000_000;

/// 合并比值定点到 `currency_rate_e8`（`round_half_up(ratio × 1e8)`，范围 1..=MAX）。
fn ratio_to_e8(ratio: RateRatio) -> Result<i64, StorageError> {
    let scaled = ratio
        .num
        .checked_mul(RATE_SCALE)
        .ok_or_else(|| fx_err("amount_overflow", "rate ratio scale overflow"))?;
    let value = round_div_half_up(scaled, ratio.den).map_err(map_currency_err)?;
    if !(1..=MAX_RATE_E8).contains(&value) {
        return Err(fx_err(
            "rate_invalid",
            format!("snapshot rate_e8 out of range: {value}"),
        ));
    }
    Ok(value)
}

/// 由汇率腿导出快照日期/来源/估算标记（单腿取腿值，双腿合为 cross）。
fn combine_legs(legs: &[FxRateLegDto]) -> (String, String, bool) {
    match legs.len() {
        0 => (String::new(), "identity".to_string(), false),
        1 => (
            legs[0].rate_date.clone(),
            legs[0].source.clone(),
            legs[0].estimated,
        ),
        _ => {
            let (a, b) = (&legs[0], &legs[1]);
            let date = match (a.rate_date.is_empty(), b.rate_date.is_empty()) {
                (true, true) => String::new(),
                (true, false) => b.rate_date.clone(),
                (false, true) => a.rate_date.clone(),
                (false, false) => {
                    if a.rate_date <= b.rate_date {
                        a.rate_date.clone()
                    } else {
                        b.rate_date.clone()
                    }
                }
            };
            (date, "cross".to_string(), a.estimated || b.estimated)
        }
    }
}

/// 写入门禁（ADR §8.4）：账本不存在为 `book_not_found`；已软删账本为 `book_deleted`；
/// 旧非 RMB 待审计账本（`currency_id != 0 && currency_audit == 1`）只读返回 `legacy_audit_pending`。
///
/// CNY 任意 audit、新非 RMB（audit=0）与已审计确认（audit=2）均可写。
pub(crate) fn ensure_book_writable(conn: &Connection, book_id: i64) -> Result<Book, StorageError> {
    let book = BookRepo::new(conn).get(book_id).map_err(|e| match e {
        StorageError::NotFound(..) => fx_err("book_not_found", format!("book id={book_id}")),
        other => other,
    })?;
    if book.deleted {
        return Err(fx_err(
            "book_deleted",
            format!("book id={} is deleted", book.id),
        ));
    }
    let audit = book_currency_audit(conn, book_id)?;
    if book.currency_id != RMB_ID && audit == 1 {
        return Err(fx_err(
            "legacy_audit_pending",
            format!("legacy non-RMB book id={} awaits currency audit", book.id),
        ));
    }
    Ok(book)
}

/// 明细写入统一换算结果（原币 → 账本主币 + 完整快照 + 旧列镜像）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct ConvertedAmount {
    /// 换算后的账本主币金额（分；直记行即输入金额）
    pub(crate) amount_cents: i64,
    /// 原币金额（分；直记行 = 0）
    pub(crate) currency_amount_cents: i64,
    /// 存入明细的币种 id（直记行 = 0）
    pub(crate) currency_id: i64,
    /// 原币 → 账本主币 e8 快照（直记行 1e8）
    pub(crate) currency_rate_e8: i64,
    /// 快照日期（直记行空）
    pub(crate) currency_rate_date: String,
    /// 快照来源（identity/manual/frankfurter/ecb/legacy_x1000/cross）
    pub(crate) currency_rate_source: String,
    /// 快照估算标记
    pub(crate) currency_rate_est: bool,
    /// 旧列 `currency_rate_x1000` 镜像：`round_half_up(rate_e8, 100_000)`
    pub(crate) currency_rate_x1000: i64,
    /// 所选币种小数位（0 或 2）
    pub(crate) currency_decimals: i64,
    /// 账本主币小数位（0 或 2）
    pub(crate) base_decimals: i64,
    /// 账本有效显示币种
    pub(crate) display: DisplayCurrency,
    /// 本次换算使用的汇率腿
    pub(crate) rate_legs: Vec<FxRateLegDto>,
}

/// identity 短路同样受换算金额绝对界约束（`i64::MIN` 不得取绝对值溢出）。
fn ensure_convert_amount(input_cents: i64) -> Result<(), StorageError> {
    if i128::from(input_cents).abs() > i128::from(MAX_CONVERT_AMOUNT_CENTS) {
        return Err(fx_err(
            "amount_overflow",
            format!("amount out of range: {input_cents}"),
        ));
    }
    Ok(())
}

/// 内部解析核心：`convert_currency_amount` 与所有明细写入共用同一实现。
///
/// `allow_disabled_currency` 仅用于编辑已有明细：保留原行已停用的币种，
/// 其余校验（存在/未删/小数位合法）不变。
fn resolve_amount_inner(
    conn: &Connection,
    book_id: i64,
    selected_currency_id: i64,
    input_cents: i64,
    local_date: &str,
    allow_disabled_currency: Option<i64>,
) -> Result<ConvertedAmount, StorageError> {
    // 门禁先于 0 金额/identity 短路（ADR §8.4）。
    let book = ensure_book_writable(conn, book_id)?;
    if !is_valid_local_date(local_date) {
        return Err(fx_err(
            "rate_invalid",
            format!("invalid local_date: {local_date}"),
        ));
    }
    let audit = book_currency_audit(conn, book.id)?;
    let currencies = currency_map(conn)?;
    let display = display_currency_for_book(book.currency_id, audit, &currencies);
    let base_currency = currencies.get(&book.currency_id);
    let base_decimals = if book.currency_id == RMB_ID {
        2
    } else {
        match base_currency {
            Some(c) if c.decimals_unknown || (c.decimals != 0 && c.decimals != 2) => {
                return Err(fx_err(
                    "decimals_unsupported",
                    format!("base currency decimals={}", c.decimals),
                ));
            }
            Some(c) => c.decimals,
            None => {
                return Err(fx_err(
                    "currency_not_found",
                    format!("book currency id={}", book.currency_id),
                ));
            }
        }
    };

    let selected_is_main = selected_currency_id == 0 || selected_currency_id == book.currency_id;
    let selected_currency = if selected_is_main {
        None
    } else {
        let Some(c) = currencies.get(&selected_currency_id) else {
            return Err(fx_err(
                "currency_not_found",
                format!("currency id={selected_currency_id}"),
            ));
        };
        if c.decimals_unknown || (c.decimals != 0 && c.decimals != 2) {
            return Err(fx_err(
                "decimals_unsupported",
                format!("currency {} decimals unsupported", c.code),
            ));
        }
        if !c.enabled && allow_disabled_currency != Some(c.id) {
            return Err(fx_err(
                "currency_disabled",
                format!("currency {} is disabled", c.code),
            ));
        }
        Some(c.clone())
    };
    let selected_decimals = selected_currency
        .as_ref()
        .map_or(base_decimals, |c| c.decimals);

    if input_cents == 0 || selected_is_main {
        ensure_convert_amount(input_cents)?;
        return Ok(ConvertedAmount {
            amount_cents: input_cents,
            currency_amount_cents: 0,
            currency_id: RMB_ID,
            currency_rate_e8: RMB_RATE_SCALE_FALLBACK,
            currency_rate_date: String::new(),
            currency_rate_source: "identity".to_string(),
            currency_rate_est: false,
            currency_rate_x1000: 1000,
            currency_decimals: selected_decimals,
            base_decimals,
            display,
            rate_legs: Vec::new(),
        });
    }
    let Some(selected) = selected_currency.as_ref() else {
        return Err(fx_err("internal", "selected currency unresolved"));
    };

    let mut legs: Vec<FxRateLegDto> = Vec::new();
    let selected_resolved = resolve_cny_per_unit(conn, selected, local_date)?;
    let from_ratio = selected_resolved.ratio;
    if let Some(leg) = selected_resolved.leg {
        legs.push(leg);
    }
    let to_ratio = if book.currency_id == RMB_ID {
        cny_per_unit_from_e8(RMB_RATE_SCALE_FALLBACK).map_err(map_currency_err)?
    } else {
        let Some(base) = base_currency else {
            return Err(fx_err(
                "currency_not_found",
                format!("book currency id={}", book.currency_id),
            ));
        };
        let resolved = resolve_cny_per_unit(conn, base, local_date)?;
        if let Some(leg) = resolved.leg {
            legs.push(leg);
        }
        resolved.ratio
    };
    let ratio = cross_ratio(from_ratio, to_ratio).map_err(map_currency_err)?;
    let amount = convert_with_ratio(input_cents, ratio, base_decimals).map_err(map_currency_err)?;
    let rate_e8 = ratio_to_e8(ratio)?;
    let rate_x1000 = round_div_half_up(i128::from(rate_e8), 100_000).map_err(map_currency_err)?;

    let (rate_date, rate_source, rate_est) = combine_legs(&legs);

    Ok(ConvertedAmount {
        amount_cents: amount,
        currency_amount_cents: input_cents,
        currency_id: selected.id,
        currency_rate_e8: rate_e8,
        currency_rate_date: rate_date,
        currency_rate_source: rate_source,
        currency_rate_est: rate_est,
        currency_rate_x1000: rate_x1000,
        currency_decimals: selected.decimals,
        base_decimals,
        display,
        rate_legs: legs,
    })
}

/// 明细写入统一 resolver：新选择币种要求启用；返回主币金额与完整快照。
pub(crate) fn resolve_detail_amount(
    conn: &Connection,
    book_id: i64,
    selected_currency_id: i64,
    input_cents: i64,
    local_date: &str,
) -> Result<ConvertedAmount, StorageError> {
    resolve_amount_inner(
        conn,
        book_id,
        selected_currency_id,
        input_cents,
        local_date,
        None,
    )
}

/// 编辑已有明细的 resolver：保留原行已停用的币种（仅当该行原本就用它）。
pub(crate) fn resolve_detail_amount_for_edit(
    conn: &Connection,
    book_id: i64,
    selected_currency_id: i64,
    input_cents: i64,
    local_date: &str,
    existing_currency_id: i64,
) -> Result<ConvertedAmount, StorageError> {
    resolve_amount_inner(
        conn,
        book_id,
        selected_currency_id,
        input_cents,
        local_date,
        (existing_currency_id != 0).then_some(existing_currency_id),
    )
}

/// 连接级 [`crate::api::convert_currency_amount`]。
#[cfg_attr(not(test), allow(dead_code))]
pub(crate) fn convert_currency_amount_on(
    conn: &Connection,
    input: CurrencyConversionInput,
) -> Result<CurrencyConversionDto, StorageError> {
    let resolved = resolve_detail_amount_for_edit(
        conn,
        input.book_id,
        input.selected_currency_id,
        input.input_cents,
        &input.local_date,
        input.existing_currency_id,
    )?;
    Ok(CurrencyConversionDto {
        amount_cents: resolved.amount_cents,
        currency_amount_cents: resolved.currency_amount_cents,
        currency_id: resolved.currency_id,
        currency_rate_e8: resolved.currency_rate_e8,
        currency_rate_date: resolved.currency_rate_date,
        currency_rate_source: resolved.currency_rate_source,
        currency_rate_est: resolved.currency_rate_est,
        currency_decimals: resolved.currency_decimals,
        base_decimals: resolved.base_decimals,
        display_currency_code: resolved.display.code,
        display_currency_symbol: resolved.display.symbol,
        display_currency_decimals: resolved.display.decimals,
        display_legacy_audit_read_only: resolved.display.legacy_audit_read_only,
        rate_legs: resolved.rate_legs,
    })
}

// ---------- FX 设置 ----------

const DEFAULT_SOURCE_ORDER: [&str; 2] = ["frankfurter", "ecb"];
const FX_TTL_HOURS: i64 = 12;
const MAX_SELF_HOST_URL_LEN: usize = 512;

const KEY_FX_ENABLED: &str = "fx_enabled";
const KEY_FX_CONSENT_VERSION: &str = "fx_consent_version";
const KEY_FX_SOURCE_ORDER: &str = "fx_source_order";
const KEY_FX_SELF_HOST_URL: &str = "fx_self_host_url";
const KEY_FX_LAST_SYNC_MS: &str = "fx_last_sync_ms";
const KEY_FX_LAST_SYNC_OK: &str = "fx_last_sync_ok";
const KEY_FX_LAST_SOURCE: &str = "fx_last_source";
const KEY_FX_LAST_RATE_DATE: &str = "fx_last_rate_date";
const KEY_FX_LAST_ERROR: &str = "fx_last_error";

fn config_flag(cfg: &ConfigRepo<'_>, key: &str) -> Result<bool, StorageError> {
    Ok(cfg
        .get(key)?
        .as_deref()
        .is_some_and(|v| v == "1" || v.eq_ignore_ascii_case("true")))
}

fn config_i64_or_zero(cfg: &ConfigRepo<'_>, key: &str) -> Result<i64, StorageError> {
    Ok(cfg
        .get(key)?
        .and_then(|v| v.trim().parse::<i64>().ok())
        .unwrap_or(0))
}

fn filter_source_order<'a>(parts: impl Iterator<Item = &'a str>) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    for part in parts {
        let item = part.trim().to_ascii_lowercase();
        if (item == "frankfurter" || item == "ecb") && !out.contains(&item) {
            out.push(item);
        }
    }
    if out.is_empty() {
        out = DEFAULT_SOURCE_ORDER
            .iter()
            .map(|s| (*s).to_string())
            .collect();
    }
    out
}

fn parse_source_order(raw: Option<&str>) -> Vec<String> {
    match raw {
        Some(value) => filter_source_order(value.split(',')),
        None => filter_source_order(std::iter::empty::<&str>()),
    }
}

/// 自托管 URL 仅允许 HTTPS：空串表示默认官方源；拒绝非 ASCII/控制字符与超长。
fn normalize_self_host_url(raw: &str) -> Result<String, StorageError> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Ok(String::new());
    }
    if trimmed.len() > MAX_SELF_HOST_URL_LEN {
        return Err(fx_err("invalid_url", "url too long"));
    }
    let bytes = trimmed.as_bytes();
    if bytes.len() < 8 || !bytes[..8].eq_ignore_ascii_case(b"https://") {
        return Err(fx_err("invalid_url", "only https:// URLs are allowed"));
    }
    let allowed = |b: u8| {
        b.is_ascii_alphanumeric()
            || matches!(
                b,
                b'-' | b'.'
                    | b'_'
                    | b'~'
                    | b':'
                    | b'/'
                    | b'['
                    | b']'
                    | b'@'
                    | b'!'
                    | b'$'
                    | b'&'
                    | b'\''
                    | b'('
                    | b')'
                    | b'*'
                    | b'+'
                    | b','
                    | b';'
                    | b'='
                    | b'%'
            )
    };
    if !bytes.iter().all(|&b| allowed(b)) {
        return Err(fx_err("invalid_url", "url contains invalid characters"));
    }
    let rest = &trimmed[8..];
    let host_end = rest.find(['/', '?', '#']).unwrap_or(rest.len());
    let host = &rest[..host_end];
    if host.is_empty() {
        return Err(fx_err("invalid_url", "url host is empty"));
    }
    let host_ok = host
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'.' | b':' | b'[' | b']'));
    if !host_ok {
        return Err(fx_err("invalid_url", "url host is invalid"));
    }
    Ok(trimmed.to_string())
}

/// 读取汇率设置：`enabled` 为「已同意（consent_version==1）且未显式关闭
/// （`fx_enabled` 不是 `"0"`/`"false"`）」的复合值，缺键或损坏视为未关闭；
/// 其余缺失配置回落安全默认（未同意、Frankfurter → ECB）。
pub(crate) fn fx_get_settings_on(conn: &Connection) -> Result<FxSettingsDto, StorageError> {
    let cfg = ConfigRepo::new(conn);
    let consent = config_i64_or_zero(&cfg, KEY_FX_CONSENT_VERSION)?.max(0);
    let turned_off = cfg
        .get(KEY_FX_ENABLED)?
        .as_deref()
        .is_some_and(|v| v == "0" || v.eq_ignore_ascii_case("false"));
    Ok(FxSettingsDto {
        enabled: consent == 1 && !turned_off,
        consent_version: consent,
        source_order: parse_source_order(cfg.get(KEY_FX_SOURCE_ORDER)?.as_deref()),
        self_host_url: cfg.get(KEY_FX_SELF_HOST_URL)?.unwrap_or_default(),
        ttl_hours: FX_TTL_HOURS,
        last_sync_ms: config_i64_or_zero(&cfg, KEY_FX_LAST_SYNC_MS)?,
        last_sync_ok: config_flag(&cfg, KEY_FX_LAST_SYNC_OK)?,
        last_source: cfg.get(KEY_FX_LAST_SOURCE)?.unwrap_or_default(),
        last_rate_date: cfg.get(KEY_FX_LAST_RATE_DATE)?.unwrap_or_default(),
        last_error: cfg.get(KEY_FX_LAST_ERROR)?.unwrap_or_default(),
    })
}

/// 接受隐私同意（仅版本 1）；成功后返回最新设置。
pub(crate) fn fx_accept_consent_on(
    conn: &Connection,
    version: i64,
) -> Result<FxSettingsDto, StorageError> {
    if version != 1 {
        return Err(fx_err(
            "consent_version",
            format!("unsupported consent version: {version}"),
        ));
    }
    ConfigRepo::new(conn).set(KEY_FX_CONSENT_VERSION, "1")?;
    fx_get_settings_on(conn)
}

/// 写入汇率设置：开启联网需已同意（版本 1），URL 非空时必须为合法 HTTPS；
/// 显式写 `fx_enabled` 为 `"1"`/`"0"`，关闭后再次开启必须重新写过开关。
pub(crate) fn fx_set_settings_on(
    conn: &Connection,
    input: FxSettingsInput,
) -> Result<FxSettingsDto, StorageError> {
    let cfg = ConfigRepo::new(conn);
    let consent = config_i64_or_zero(&cfg, KEY_FX_CONSENT_VERSION)?;
    if input.enabled && consent != 1 {
        return Err(fx_err(
            "consent_required",
            "consent version 1 is required before enabling FX",
        ));
    }
    let url = normalize_self_host_url(&input.self_host_url)?;
    let order = filter_source_order(input.source_order.iter().map(String::as_str)).join(",");
    let tx = begin_if_needed(conn)?;
    let c: &Connection = match &tx {
        Some(t) => t,
        None => conn,
    };
    let cfg = ConfigRepo::new(c);
    cfg.set(KEY_FX_ENABLED, if input.enabled { "1" } else { "0" })?;
    cfg.set(KEY_FX_SELF_HOST_URL, &url)?;
    cfg.set(KEY_FX_SOURCE_ORDER, &order)?;
    if let Some(t) = tx {
        t.commit()?;
    }
    fx_get_settings_on(conn)
}

/// 记录一次同步结果：失败只写 ok/error，保留上次成功的日期/来源/时间。
pub(crate) fn fx_record_sync_result_on(
    conn: &Connection,
    ok: bool,
    source: String,
    error: String,
    at_ms: i64,
    rate_date: String,
) -> Result<(), StorageError> {
    let tx = begin_if_needed(conn)?;
    let c: &Connection = match &tx {
        Some(t) => t,
        None => conn,
    };
    let cfg = ConfigRepo::new(c);
    if ok {
        cfg.set(KEY_FX_LAST_SYNC_MS, &at_ms.to_string())?;
        cfg.set(KEY_FX_LAST_SYNC_OK, "1")?;
        cfg.set(KEY_FX_LAST_SOURCE, &source)?;
        if !rate_date.is_empty() {
            cfg.set(KEY_FX_LAST_RATE_DATE, &rate_date)?;
        }
        cfg.set(KEY_FX_LAST_ERROR, "")?;
    } else {
        cfg.set(KEY_FX_LAST_SYNC_OK, "0")?;
        cfg.set(KEY_FX_LAST_ERROR, &error)?;
    }
    if let Some(t) = tx {
        t.commit()?;
    }
    Ok(())
}

fn begin_if_needed(conn: &Connection) -> Result<Option<rusqlite::Transaction<'_>>, StorageError> {
    if conn.is_autocommit() {
        Ok(Some(conn.unchecked_transaction()?))
    } else {
        Ok(None)
    }
}

// ---------- 报价入库（exchange_rates + 缓存） ----------

struct QuoteCurrencyRow {
    id: i64,
    code: String,
    enabled: bool,
    auto: bool,
    decimals: i64,
    decimals_unknown: bool,
    rate_source: String,
}

fn quote_currency_row(
    conn: &Connection,
    code: &str,
) -> Result<Option<QuoteCurrencyRow>, StorageError> {
    let row = conn
        .query_row(
            "SELECT id, code, use, auto, decimals, decimals_unknown, rate_source
             FROM currencies
             WHERE deleted = 0 AND UPPER(code) = ?1
             LIMIT 1",
            [code],
            |r| {
                Ok(QuoteCurrencyRow {
                    id: r.get(0)?,
                    code: r.get(1)?,
                    enabled: r.get(2)?,
                    auto: r.get(3)?,
                    decimals: r.get(4)?,
                    decimals_unknown: r.get(5)?,
                    rate_source: r.get(6)?,
                })
            },
        )
        .optional()?;
    Ok(row)
}

struct CacheUpdate {
    currency_id: i64,
    rate_e8: i64,
    source: String,
    rate_date: String,
    rate_updated_ms: i64,
    rate_x1000: i64,
}

fn plan_cache_update(
    row: &QuoteCurrencyRow,
    quote_per_cny_e8: i64,
    source: &str,
    rate_date: &str,
    fetched_ms: i64,
) -> Option<CacheUpdate> {
    if row.id == RMB_ID
        || !row.auto
        || !row.enabled
        || row.rate_source == "manual"
        || row.decimals_unknown
    {
        return None;
    }
    let rate_e8 = derive_cache_from_quote_per_cny(quote_per_cny_e8).ok()?;
    let rate_x1000 = round_div_half_up(i128::from(rate_e8), 100_000).ok()?;
    Some(CacheUpdate {
        currency_id: row.id,
        rate_e8,
        source: source.to_string(),
        rate_date: rate_date.to_string(),
        rate_updated_ms: fetched_ms,
        rate_x1000,
    })
}

/// ECB 报价归一化为 CNY 基准的 `quote_per_cny_e8`；结果须落在合法 e8 范围。
fn normalize_ecb_quote(quote_per_eur_e8: i64, cny_per_eur_e8: i64) -> Option<i64> {
    let scaled = i128::from(quote_per_eur_e8).checked_mul(RATE_SCALE)?;
    let value = round_div_half_up(scaled, i128::from(cny_per_eur_e8)).ok()?;
    (1..=MAX_RATE_E8).contains(&value).then_some(value)
}

/// 批量写入外部报价并更新缓存（单事务；结构错误整次回滚，单条无效计入 skipped）。
pub(crate) fn fx_store_quotes_on(
    conn: &Connection,
    input: FxStoreQuotesInput,
) -> Result<FxStoreQuotesDto, StorageError> {
    let source = input.source.trim().to_ascii_lowercase();
    let base = input.base_code.trim().to_ascii_uppercase();
    let ecb_cny: Option<(i64, String)> = match source.as_str() {
        "frankfurter" => {
            if base != "CNY" {
                return Err(fx_err(
                    "rate_invalid",
                    format!("frankfurter base_code must be CNY, got {}", input.base_code),
                ));
            }
            None
        }
        "ecb" => {
            if base != "EUR" {
                return Err(fx_err(
                    "rate_invalid",
                    format!("ecb base_code must be EUR, got {}", input.base_code),
                ));
            }
            let mut found = None;
            for quote in &input.quotes {
                if quote.quote_code.trim().eq_ignore_ascii_case("CNY") {
                    if let Ok(rate_e8) = parse_rate_e8_decimal(&quote.rate_decimal) {
                        if is_valid_local_date(&quote.rate_date) {
                            found = Some((rate_e8, quote.rate_date.clone()));
                            break;
                        }
                    }
                }
            }
            let Some(cny) = found else {
                return Err(fx_err(
                    "rate_invalid",
                    "ecb quotes require a parseable CNY quote for normalization",
                ));
            };
            Some(cny)
        }
        other => {
            return Err(fx_err(
                "rate_invalid",
                format!("unsupported source: {other}"),
            ));
        }
    };

    let tx = begin_if_needed(conn)?;
    let c: &Connection = match &tx {
        Some(t) => t,
        None => conn,
    };
    let rate_repo = ExchangeRateRepo::new(c);
    let mut stored = 0i64;
    let mut skipped = 0i64;
    let mut cache_updates: BTreeMap<i64, CacheUpdate> = BTreeMap::new();

    for quote in &input.quotes {
        let code = quote.quote_code.trim().to_ascii_uppercase();
        // CNY 永不写入历史表；ECB 的 CNY 只用于归一化。
        if code == "CNY" {
            skipped += 1;
            continue;
        }
        // ECB 无 EUR 自身行：输入 EUR 一律跳过，由下方统一派生。
        if source == "ecb" && code == "EUR" {
            skipped += 1;
            continue;
        }
        if code.len() != 3 || !code.bytes().all(|b| b.is_ascii_uppercase()) {
            skipped += 1;
            continue;
        }
        let Ok(rate_input) = parse_rate_e8_decimal(&quote.rate_decimal) else {
            skipped += 1;
            continue;
        };
        if !is_valid_local_date(&quote.rate_date) {
            skipped += 1;
            continue;
        }
        let Some(cur) = quote_currency_row(c, &code)? else {
            skipped += 1;
            continue;
        };
        if cur.decimals_unknown || !matches!(cur.decimals, 0 | 2) {
            skipped += 1;
            continue;
        }
        let quote_per_cny = if source == "frankfurter" {
            Some(rate_input)
        } else {
            match ecb_cny {
                Some((r_cny, _)) => normalize_ecb_quote(rate_input, r_cny),
                None => None,
            }
        };
        let Some(quote_per_cny) = quote_per_cny else {
            skipped += 1;
            continue;
        };
        rate_repo.upsert(&ExchangeRate {
            rate_date: quote.rate_date.clone(),
            base_code: "CNY".to_string(),
            quote_code: cur.code.clone(),
            rate_e8: quote_per_cny,
            source: source.clone(),
            fetched_ms: input.fetched_ms,
        })?;
        stored += 1;
        if let Some(update) = plan_cache_update(
            &cur,
            quote_per_cny,
            &source,
            &quote.rate_date,
            input.fetched_ms,
        ) {
            let replace = cache_updates
                .get(&cur.id)
                .is_none_or(|prev| update.rate_date >= prev.rate_date);
            if replace {
                cache_updates.insert(cur.id, update);
            }
        }
    }

    if source == "ecb" {
        if let Some((r_cny, cny_date)) = ecb_cny.as_ref() {
            if let Some(cur) = quote_currency_row(c, "EUR")? {
                if !(cur.decimals_unknown || !matches!(cur.decimals, 0 | 2)) {
                    if let Some(quote_per_eur) =
                        normalize_ecb_quote(RMB_RATE_SCALE_FALLBACK, *r_cny)
                    {
                        rate_repo.upsert(&ExchangeRate {
                            rate_date: cny_date.clone(),
                            base_code: "CNY".to_string(),
                            quote_code: cur.code.clone(),
                            rate_e8: quote_per_eur,
                            source: source.clone(),
                            fetched_ms: input.fetched_ms,
                        })?;
                        stored += 1;
                        if let Some(update) = plan_cache_update(
                            &cur,
                            quote_per_eur,
                            &source,
                            cny_date,
                            input.fetched_ms,
                        ) {
                            let replace = cache_updates
                                .get(&cur.id)
                                .is_none_or(|prev| update.rate_date >= prev.rate_date);
                            if replace {
                                cache_updates.insert(cur.id, update);
                            }
                        }
                    }
                }
            }
        }
    }

    let mut currencies_updated = 0i64;
    for update in cache_updates.values() {
        let affected = c.execute(
            "UPDATE currencies
             SET rate_e8 = ?1, rate_source = ?2, rate_date = ?3,
                 rate_updated_ms = ?4, rate_x1000 = ?5
             WHERE id = ?6 AND (rate_date IS NULL OR rate_date = '' OR rate_date <= ?3)",
            rusqlite::params![
                update.rate_e8,
                update.source,
                update.rate_date,
                update.rate_updated_ms,
                update.rate_x1000,
                update.currency_id
            ],
        )?;
        if affected > 0 {
            currencies_updated += 1;
        }
    }
    if let Some(t) = tx {
        t.commit()?;
    }
    Ok(FxStoreQuotesDto {
        stored,
        skipped,
        currencies_updated,
    })
}

// ---------- 手动汇率 ----------

fn map_currency_lookup_err(err: StorageError, currency_id: i64) -> StorageError {
    match err {
        StorageError::NotFound(..) => {
            fx_err("currency_not_found", format!("currency id={currency_id}"))
        }
        other => other,
    }
}

/// 设置手动汇率（十进制串由 Rust 整数解析，写入 manual 并镜像 `rate_x1000`）。
pub(crate) fn fx_set_manual_rate_on(
    conn: &Connection,
    currency_id: i64,
    rate_decimal: String,
) -> Result<(), StorageError> {
    if currency_id == RMB_ID {
        return Err(fx_err("currency_read_only", "CNY rate is read-only"));
    }
    let currency = CurrencyRepo::new(conn)
        .get(currency_id)
        .map_err(|e| map_currency_lookup_err(e, currency_id))?;
    if currency.code.eq_ignore_ascii_case("CNY") {
        return Err(fx_err("currency_read_only", "CNY rate is read-only"));
    }
    if currency.deleted {
        return Err(fx_err(
            "currency_not_found",
            format!("currency id={currency_id}"),
        ));
    }
    let rate_e8 = parse_rate_e8_decimal(&rate_decimal).map_err(map_currency_err)?;
    write_manual_rate_e8(conn, currency_id, rate_e8)
}

/// 清除手动汇率：按最新 `exchange_rates` 行（日期降序、同日 frankfurter 优先）
/// 恢复缓存与镜像；无历史行则清零。不修改 `exchange_rates`。
pub(crate) fn fx_clear_manual_rate_on(
    conn: &Connection,
    currency_id: i64,
) -> Result<(), StorageError> {
    if currency_id == RMB_ID {
        return Err(fx_err("currency_read_only", "CNY rate is read-only"));
    }
    let repo = CurrencyRepo::new(conn);
    let mut currency = repo
        .get(currency_id)
        .map_err(|e| map_currency_lookup_err(e, currency_id))?;
    if currency.code.eq_ignore_ascii_case("CNY") {
        return Err(fx_err("currency_read_only", "CNY rate is read-only"));
    }
    if currency.deleted {
        return Err(fx_err(
            "currency_not_found",
            format!("currency id={currency_id}"),
        ));
    }
    match ExchangeRateRepo::new(conn).latest("CNY", &currency.code)? {
        Some(row) => {
            let rate_e8 = derive_cache_from_quote_per_cny(row.rate_e8).map_err(map_currency_err)?;
            let rate_x1000 =
                round_div_half_up(i128::from(rate_e8), 100_000).map_err(map_currency_err)?;
            currency.rate_e8 = rate_e8;
            currency.rate_source = row.source;
            currency.rate_date = row.rate_date;
            currency.rate_updated_ms = crate::api::wall_clock_ms();
            currency.rate_x1000 = rate_x1000;
        }
        None => {
            currency.rate_e8 = 0;
            currency.rate_source = String::new();
            currency.rate_date = String::new();
            currency.rate_updated_ms = 0;
            currency.rate_x1000 = 0;
        }
    }
    repo.update(&currency)
}

// ---------- 汇率查询 ----------

#[cfg_attr(not(test), allow(dead_code))]
fn normalize_iso_code(raw: &str) -> Result<String, StorageError> {
    let code = raw.trim().to_ascii_uppercase();
    if code.len() != 3 || !code.bytes().all(|b| b.is_ascii_uppercase()) {
        return Err(fx_err(
            "currency_invalid",
            format!("invalid currency code: {raw:?}"),
        ));
    }
    Ok(code)
}

#[cfg_attr(not(test), allow(dead_code))]
fn find_currency_for_lookup(
    conn: &Connection,
    normalized_code: &str,
) -> Result<Currency, StorageError> {
    let currencies = CurrencyRepo::new(conn).list_all()?;
    let found = if normalized_code == "CNY" {
        currencies
            .into_iter()
            .find(|c| c.id == RMB_ID || c.code.eq_ignore_ascii_case("CNY"))
    } else {
        currencies
            .into_iter()
            .find(|c| c.code.eq_ignore_ascii_case(normalized_code))
    };
    let currency = match found {
        Some(c) => c,
        None if normalized_code == "CNY" => Currency {
            id: RMB_ID,
            code: "CNY".to_string(),
            name: "人民币".to_string(),
            enabled: true,
            decimals: 2,
            rate_e8: RMB_RATE_SCALE_FALLBACK,
            rate_source: "base".to_string(),
            ..Default::default()
        },
        None => {
            return Err(fx_err(
                "currency_not_found",
                format!("currency code={normalized_code}"),
            ));
        }
    };
    if currency.id != RMB_ID
        && !currency.code.eq_ignore_ascii_case("CNY")
        && (currency.decimals_unknown || !matches!(currency.decimals, 0 | 2))
    {
        return Err(fx_err(
            "decimals_unsupported",
            format!("currency {} decimals unsupported", currency.code),
        ));
    }
    Ok(currency)
}

/// 查询 from → to 在交易日的汇率（只读；方向 from→to，与换算共用解析优先级）。
#[cfg_attr(not(test), allow(dead_code))]
pub(crate) fn fx_lookup_rate_on(
    conn: &Connection,
    from_code: String,
    to_code: String,
    local_date: String,
) -> Result<FxRateDto, StorageError> {
    let from_norm = normalize_iso_code(&from_code)?;
    let to_norm = normalize_iso_code(&to_code)?;
    if !is_valid_local_date(&local_date) {
        return Err(fx_err(
            "rate_invalid",
            format!("invalid local_date: {local_date}"),
        ));
    }
    let from = find_currency_for_lookup(conn, &from_norm)?;
    let to = find_currency_for_lookup(conn, &to_norm)?;
    if from_norm == to_norm {
        return Ok(FxRateDto {
            from_code: from.code,
            to_code: to.code,
            rate_e8: RMB_RATE_SCALE_FALLBACK,
            rate_date: String::new(),
            source: "identity".to_string(),
            estimated: false,
            legs: Vec::new(),
        });
    }
    let from_resolved = resolve_cny_per_unit(conn, &from, &local_date)?;
    let to_resolved = resolve_cny_per_unit(conn, &to, &local_date)?;
    let mut legs: Vec<FxRateLegDto> = Vec::new();
    if let Some(leg) = from_resolved.leg {
        legs.push(leg);
    }
    if let Some(leg) = to_resolved.leg {
        legs.push(leg);
    }
    let ratio = cross_ratio(from_resolved.ratio, to_resolved.ratio).map_err(map_currency_err)?;
    let rate_e8 = ratio_to_e8(ratio)?;
    let (rate_date, source, estimated) = combine_legs(&legs);
    Ok(FxRateDto {
        from_code: from.code,
        to_code: to.code,
        rate_e8,
        rate_date,
        source,
        estimated,
        legs,
    })
}

// ---------- 目录合并 ----------

/// 合并外部币种目录：Rust 白名单决定小数位，已有币种只填空字段、不覆盖用户值。
pub(crate) fn fx_merge_catalog_on(
    conn: &Connection,
    input: FxCatalogMergeInput,
) -> Result<FxCatalogMergeDto, StorageError> {
    let tx = begin_if_needed(conn)?;
    let c: &Connection = match &tx {
        Some(t) => t,
        None => conn,
    };
    let repo = CurrencyRepo::new(c);
    let mut inserted = 0i64;
    let mut updated = 0i64;
    let mut skipped = 0i64;
    let mut next_sort: i64 = c.query_row(
        "SELECT COALESCE(MAX(sort), -1) + 1 FROM currencies",
        [],
        |r| r.get(0),
    )?;

    for entry in &input.entries {
        let code = entry.code.trim().to_ascii_uppercase();
        if code.len() != 3 || !code.bytes().all(|b| b.is_ascii_uppercase()) {
            skipped += 1;
            continue;
        }
        let Some(decimals) = iso_decimals_supported(&code) else {
            skipped += 1;
            continue;
        };
        let name = entry.name.trim();
        if name.is_empty() || name.chars().count() > 32 {
            skipped += 1;
            continue;
        }
        let symbol = entry.symbol.trim();
        if symbol.chars().count() > 4 {
            skipped += 1;
            continue;
        }
        let existing: Option<(i64, i64)> = c
            .query_row(
                "SELECT id, deleted FROM currencies WHERE UPPER(code) = ?1
                 ORDER BY deleted ASC, id ASC LIMIT 1",
                [&code],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;
        if let Some((id, deleted)) = existing {
            if deleted != 0 {
                skipped += 1;
                continue;
            }
            let mut currency = repo.get(id)?;
            let mut changed = false;
            if currency.symbol.is_empty() && !symbol.is_empty() {
                currency.symbol = symbol.to_string();
                changed = true;
            }
            if currency.name.trim().is_empty() {
                currency.name = name.to_string();
                changed = true;
            }
            if changed {
                repo.update(&currency)?;
                updated += 1;
            } else {
                skipped += 1;
            }
            continue;
        }
        repo.insert(&Currency {
            id: 0,
            code,
            name: name.to_string(),
            rate_x1000: 0,
            enabled: false,
            auto: true,
            custom: false,
            sort: next_sort,
            deleted: false,
            symbol: symbol.to_string(),
            decimals,
            decimals_unknown: false,
            rate_e8: 0,
            rate_source: String::new(),
            rate_date: String::new(),
            rate_updated_ms: 0,
        })?;
        next_sort += 1;
        inserted += 1;
    }
    if let Some(t) = tx {
        t.commit()?;
    }
    Ok(FxCatalogMergeDto {
        inserted,
        updated,
        skipped,
    })
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used, clippy::expect_used)]

    use super::*;
    use crate::api::{BridgeError, FxCatalogEntryInput, FxQuoteInput};
    use rstar_storage::seed;

    fn preset_conn() -> Connection {
        let conn = rstar_storage::open_memory().unwrap();
        seed::seed_default_data(&conn).unwrap();
        seed::ensure_preset_currencies(&conn).unwrap();
        conn
    }

    fn fx_code(err: &StorageError) -> String {
        let text = err.to_string();
        let marker = "FX_ERR:";
        let start = text.find(marker).unwrap_or(0);
        let rest = &text[start + marker.len()..];
        rest.split(':').next().unwrap_or("").trim().to_string()
    }

    fn currency(conn: &Connection, code: &str) -> Currency {
        CurrencyRepo::new(conn)
            .list_all()
            .unwrap()
            .into_iter()
            .find(|c| c.code.eq_ignore_ascii_case(code))
            .unwrap()
    }

    fn raw_currency(conn: &Connection, id: i64) -> Currency {
        CurrencyRepo::new(conn).get(id).unwrap()
    }

    fn exchange_count(conn: &Connection, quote: &str) -> i64 {
        conn.query_row(
            "SELECT COUNT(*) FROM exchange_rates WHERE quote_code = ?1",
            [quote],
            |r| r.get(0),
        )
        .unwrap()
    }

    fn config_value(conn: &Connection, key: &str) -> Option<String> {
        ConfigRepo::new(conn).get(key).unwrap()
    }

    fn quote(code: &str, rate_decimal: &str, date: &str) -> FxQuoteInput {
        FxQuoteInput {
            quote_code: code.to_string(),
            rate_decimal: rate_decimal.to_string(),
            rate_date: date.to_string(),
        }
    }

    #[test]
    fn fx_settings_consent_url_and_defaults() {
        let conn = preset_conn();
        let defaults = fx_get_settings_on(&conn).unwrap();
        assert_eq!(
            defaults,
            FxSettingsDto {
                enabled: false,
                consent_version: 0,
                source_order: vec!["frankfurter".into(), "ecb".into()],
                self_host_url: String::new(),
                ttl_hours: 12,
                last_sync_ms: 0,
                last_sync_ok: false,
                last_source: String::new(),
                last_rate_date: String::new(),
                last_error: String::new(),
            }
        );

        let disabled = fx_set_settings_on(
            &conn,
            FxSettingsInput {
                enabled: false,
                self_host_url: String::new(),
                source_order: vec!["ecb".into()],
            },
        )
        .unwrap();
        assert!(!disabled.enabled);
        assert_eq!(disabled.source_order, vec!["ecb".to_string()]);
        assert_eq!(
            config_value(&conn, "fx_source_order").as_deref(),
            Some("ecb")
        );

        let err = fx_set_settings_on(
            &conn,
            FxSettingsInput {
                enabled: true,
                self_host_url: String::new(),
                source_order: vec![],
            },
        )
        .unwrap_err();
        assert_eq!(fx_code(&err), "consent_required");
        assert_eq!(config_value(&conn, "fx_enabled").as_deref(), Some("0"));

        for bad in [0_i64, 2, -1] {
            let err = fx_accept_consent_on(&conn, bad).unwrap_err();
            assert_eq!(fx_code(&err), "consent_version");
        }
        assert_eq!(config_value(&conn, "fx_consent_version"), None);
        let accepted = fx_accept_consent_on(&conn, 1).unwrap();
        assert_eq!(accepted.consent_version, 1);
        assert_eq!(
            config_value(&conn, "fx_consent_version").as_deref(),
            Some("1")
        );
        assert_eq!(
            fx_accept_consent_on(&conn, 1).unwrap().source_order,
            vec!["ecb".to_string()]
        );

        let too_long = format!("https://example.com/{}", "a".repeat(512));
        for bad_url in [
            "http://example.com".to_string(),
            "HTTPS://".to_string(),
            "https://".to_string(),
            "https://exa mple.com".to_string(),
            "https://example.com/a\"b".to_string(),
            "javascript:alert(1)".to_string(),
            "ftp://example.com".to_string(),
            "https://例え.jp".to_string(),
            too_long,
        ] {
            let err = fx_set_settings_on(
                &conn,
                FxSettingsInput {
                    enabled: true,
                    self_host_url: bad_url.clone(),
                    source_order: vec!["frankfurter".into()],
                },
            )
            .unwrap_err();
            assert_eq!(fx_code(&err), "invalid_url", "url={bad_url}");
        }

        let query_err = fx_set_settings_on(
            &conn,
            FxSettingsInput {
                enabled: true,
                self_host_url: "https://fx.example.com/proxy?x=1".into(),
                source_order: vec!["frankfurter".into()],
            },
        )
        .unwrap_err();
        assert_eq!(fx_code(&query_err), "invalid_url");

        let ok = fx_set_settings_on(
            &conn,
            FxSettingsInput {
                enabled: true,
                self_host_url: "https://fx.example.com/proxy".into(),
                source_order: vec![
                    "ECB".into(),
                    "frankfurter".into(),
                    "ecb".into(),
                    "bogus".into(),
                ],
            },
        )
        .unwrap();
        assert!(ok.enabled);
        assert_eq!(ok.self_host_url, "https://fx.example.com/proxy");
        assert_eq!(
            ok.source_order,
            vec!["ecb".to_string(), "frankfurter".to_string()]
        );
        assert_eq!(ok.ttl_hours, 12);
        assert_eq!(config_value(&conn, "fx_enabled").as_deref(), Some("1"));
        assert_eq!(
            config_value(&conn, "fx_self_host_url").as_deref(),
            Some("https://fx.example.com/proxy")
        );
        assert_eq!(
            config_value(&conn, "fx_source_order").as_deref(),
            Some("ecb,frankfurter")
        );
        assert_eq!(fx_get_settings_on(&conn).unwrap(), ok);

        // 损坏的配置值回落默认而不是让整个设置页失败。
        let broken = preset_conn();
        for (key, value) in [
            ("fx_enabled", "maybe"),
            ("fx_consent_version", "x"),
            ("fx_last_sync_ms", "nan"),
            ("fx_last_sync_ok", "2"),
        ] {
            ConfigRepo::new(&broken).set(key, value).unwrap();
        }
        let fallback = fx_get_settings_on(&broken).unwrap();
        assert!(!fallback.enabled);
        assert_eq!(fallback.consent_version, 0);
        assert_eq!(fallback.last_sync_ms, 0);
        assert!(!fallback.last_sync_ok);
    }

    #[test]
    fn fx_enabled_combines_consent_and_explicit_off() {
        // 全新库：未同意 → 关闭。
        let fresh = preset_conn();
        let before = fx_get_settings_on(&fresh).unwrap();
        assert!(!before.enabled);
        assert_eq!(before.consent_version, 0);

        // 同意只写 consent，不写 fx_enabled；缺键视为未显式关闭 → 默认开启。
        let accepted = fx_accept_consent_on(&fresh, 1).unwrap();
        assert_eq!(accepted.consent_version, 1);
        assert!(accepted.enabled);
        assert_eq!(config_value(&fresh, "fx_enabled"), None);

        // 同意后按显式值判定：只有 "0"/"false" 才算关闭，缺键/空串/损坏不视为关闭。
        for (raw, expect_enabled) in [
            ("1", true),
            ("0", false),
            ("false", false),
            ("FALSE", false),
            ("", true),
            ("maybe", true),
            ("off", true),
        ] {
            let conn = preset_conn();
            ConfigRepo::new(&conn)
                .set("fx_consent_version", "1")
                .unwrap();
            ConfigRepo::new(&conn).set("fx_enabled", raw).unwrap();
            let settings = fx_get_settings_on(&conn).unwrap();
            assert_eq!(settings.enabled, expect_enabled, "fx_enabled={raw:?}");
        }

        // 先显式关闭再同意：保留显式关闭，accept 不会把开关重新打开。
        let closed = preset_conn();
        fx_set_settings_on(
            &closed,
            FxSettingsInput {
                enabled: false,
                self_host_url: String::new(),
                source_order: vec![],
            },
        )
        .unwrap();
        assert_eq!(config_value(&closed, "fx_enabled").as_deref(), Some("0"));
        let after_accept = fx_accept_consent_on(&closed, 1).unwrap();
        assert_eq!(after_accept.consent_version, 1);
        assert!(!after_accept.enabled);

        // 未同意或 consent 损坏时不开启，即使 fx_enabled 缺键或为真值。
        for raw in ["", "x", "0", "2"] {
            let conn = preset_conn();
            if !raw.is_empty() {
                ConfigRepo::new(&conn)
                    .set("fx_consent_version", raw)
                    .unwrap();
            }
            assert!(
                !fx_get_settings_on(&conn).unwrap().enabled,
                "consent={raw:?}"
            );
        }
    }

    #[test]
    fn fx_store_quotes_frankfurter_stores_history_and_updates_cache() {
        let conn = preset_conn();
        conn.execute("UPDATE currencies SET use = 0 WHERE code = 'RUB'", [])
            .unwrap();
        let gbp_id = currency(&conn, "GBP").id;
        fx_set_manual_rate_on(&conn, gbp_id, "9.1".into()).unwrap();
        let manual_before = raw_currency(&conn, gbp_id);
        assert_eq!(manual_before.rate_e8, 910_000_000);
        assert_eq!(manual_before.rate_source, "manual");
        let cad_id = currency(&conn, "CAD").id;
        CurrencyRepo::new(&conn).soft_delete(cad_id).unwrap();
        let old_id = CurrencyRepo::new(&conn)
            .insert(&Currency {
                code: "OLD".into(),
                name: "Old".into(),
                symbol: "O".into(),
                enabled: true,
                auto: true,
                decimals: 2,
                ..Default::default()
            })
            .unwrap();
        let mut old_cur = raw_currency(&conn, old_id);
        old_cur.decimals_unknown = true;
        CurrencyRepo::new(&conn).update(&old_cur).unwrap();

        let input = FxStoreQuotesInput {
            base_code: "CNY".into(),
            source: "frankfurter".into(),
            fetched_ms: 1_700_000_123_456,
            quotes: vec![
                quote("USD", "0.140382", "2026-12-15"),
                quote("CNY", "1", "2026-12-15"),
                quote("JPY", "24.199", "2026-12-15"),
                quote("RUB", "12.5", "2026-12-15"),
                quote("GBP", "0.11", "2026-12-15"),
                quote("EUR", "0", "2026-12-15"),
                quote("HKD", "1.08", "2026-02-30"),
                quote("AUD", "1e2", "2026-12-15"),
                quote("XAU", "100", "2026-12-15"),
                quote("OLD", "50", "2026-12-15"),
                quote("CAD", "5", "2026-12-15"),
                quote("NOPE", "2", "2026-12-15"),
            ],
        };
        let dto = fx_store_quotes_on(&conn, input).unwrap();
        assert_eq!(
            dto,
            FxStoreQuotesDto {
                stored: 4,
                skipped: 8,
                currencies_updated: 2,
            }
        );

        let usd_row: (String, i64, String, String, i64) = conn
            .query_row(
                "SELECT base_code, rate_e8, source, rate_date, fetched_ms
                 FROM exchange_rates WHERE quote_code = 'USD'",
                [],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
            )
            .unwrap();
        assert_eq!(
            usd_row,
            (
                "CNY".to_string(),
                14_038_200,
                "frankfurter".to_string(),
                "2026-12-15".to_string(),
                1_700_000_123_456
            )
        );
        let jpy_row: (i64, String, String) = conn
            .query_row(
                "SELECT rate_e8, source, rate_date FROM exchange_rates WHERE quote_code = 'JPY'",
                [],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .unwrap();
        assert_eq!(
            jpy_row,
            (
                2_419_900_000,
                "frankfurter".to_string(),
                "2026-12-15".to_string()
            )
        );
        let rub_row: (i64, String, String) = conn
            .query_row(
                "SELECT rate_e8, source, rate_date FROM exchange_rates WHERE quote_code = 'RUB'",
                [],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .unwrap();
        assert_eq!(
            rub_row,
            (
                1_250_000_000,
                "frankfurter".to_string(),
                "2026-12-15".to_string()
            )
        );

        let usd_cache = currency(&conn, "USD");
        let usd_expected = derive_cache_from_quote_per_cny(14_038_200).unwrap();
        assert_eq!(usd_cache.rate_e8, usd_expected);
        assert_eq!(usd_cache.rate_source, "frankfurter");
        assert_eq!(usd_cache.rate_date, "2026-12-15");
        assert_eq!(usd_cache.rate_updated_ms, 1_700_000_123_456);
        assert_eq!(
            usd_cache.rate_x1000,
            round_div_half_up(i128::from(usd_expected), 100_000).unwrap()
        );
        let jpy_cache = currency(&conn, "JPY");
        assert_eq!(jpy_cache.rate_e8, 4_132_402);
        assert_eq!(jpy_cache.rate_x1000, 41);
        assert_eq!(jpy_cache.rate_source, "frankfurter");
        assert_eq!(jpy_cache.rate_date, "2026-12-15");
        assert_eq!(jpy_cache.rate_updated_ms, 1_700_000_123_456);
        let rub_cache = currency(&conn, "RUB");
        assert_eq!(rub_cache.rate_e8, 0);
        assert_eq!(rub_cache.rate_source, "");
        assert_eq!(rub_cache.rate_x1000, 0);
        let gbp_after = raw_currency(&conn, gbp_id);
        assert_eq!(gbp_after.rate_e8, manual_before.rate_e8);
        assert_eq!(gbp_after.rate_source, "manual");
        assert_eq!(gbp_after.rate_date, "");
        assert_eq!(gbp_after.rate_x1000, 9100);

        for code in ["CNY", "EUR", "HKD", "AUD", "XAU", "OLD", "CAD", "NOPE"] {
            assert_eq!(exchange_count(&conn, code), 0, "code={code}");
        }

        // 同主键重发应覆盖而不是追加，缓存跟随新值。
        let second = fx_store_quotes_on(
            &conn,
            FxStoreQuotesInput {
                base_code: "CNY".into(),
                source: "frankfurter".into(),
                fetched_ms: 9999,
                quotes: vec![quote("USD", "0.125", "2026-12-15")],
            },
        )
        .unwrap();
        assert_eq!(
            second,
            FxStoreQuotesDto {
                stored: 1,
                skipped: 0,
                currencies_updated: 1,
            }
        );
        let usd = currency(&conn, "USD");
        assert_eq!(usd.rate_e8, 800_000_000);
        assert_eq!(usd.rate_source, "frankfurter");
        assert_eq!(usd.rate_x1000, 8000);
        assert_eq!(usd.rate_updated_ms, 9999);
        let usd_rows: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM exchange_rates WHERE quote_code = 'USD'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(usd_rows, 1);
    }

    #[test]
    fn fx_store_quotes_cny_identity_not_stored() {
        let conn = preset_conn();
        let res = fx_store_quotes_on(
            &conn,
            FxStoreQuotesInput {
                base_code: "CNY".into(),
                source: "frankfurter".into(),
                fetched_ms: 5,
                quotes: vec![quote("cny", "1", "2026-12-15")],
            },
        )
        .unwrap();
        assert_eq!(
            res,
            FxStoreQuotesDto {
                stored: 0,
                skipped: 1,
                currencies_updated: 0,
            }
        );
        let total: i64 = conn
            .query_row("SELECT COUNT(*) FROM exchange_rates", [], |r| r.get(0))
            .unwrap();
        assert_eq!(total, 0);

        let ecb = fx_store_quotes_on(
            &conn,
            FxStoreQuotesInput {
                base_code: "EUR".into(),
                source: "ecb".into(),
                fetched_ms: 6,
                quotes: vec![quote("CNY", "7.8", "2026-12-15")],
            },
        )
        .unwrap();
        assert_eq!(
            ecb,
            FxStoreQuotesDto {
                stored: 1,
                skipped: 1,
                currencies_updated: 1,
            }
        );
        assert_eq!(exchange_count(&conn, "CNY"), 0);
        assert_eq!(exchange_count(&conn, "EUR"), 1);
        let total: i64 = conn
            .query_row("SELECT COUNT(*) FROM exchange_rates", [], |r| r.get(0))
            .unwrap();
        assert_eq!(total, 1);
    }

    #[test]
    fn fx_store_quotes_ecb_stores_eur_quote() {
        let conn = preset_conn();
        let dto = fx_store_quotes_on(
            &conn,
            FxStoreQuotesInput {
                base_code: "EUR".into(),
                source: "ecb".into(),
                fetched_ms: 777,
                quotes: vec![
                    quote("CNY", "7.8", "2026-12-15"),
                    quote("USD", "1.0754", "2026-12-15"),
                    quote("JPY", "162.5", "2026-12-15"),
                    quote("EUR", "1.0", "2026-12-15"),
                ],
            },
        )
        .unwrap();
        assert_eq!(
            dto,
            FxStoreQuotesDto {
                stored: 3,
                skipped: 2,
                currencies_updated: 3,
            }
        );
        assert_eq!(
            normalize_ecb_quote(107_540_000, 780_000_000),
            Some(13_787_179)
        );
        assert_eq!(
            normalize_ecb_quote(16_250_000_000, 780_000_000),
            Some(2_083_333_333)
        );
        assert_eq!(
            normalize_ecb_quote(RMB_RATE_SCALE_FALLBACK, 780_000_000),
            Some(12_820_513)
        );
        assert_eq!(normalize_ecb_quote(1, 1_000_000_000_000), None);
        assert_eq!(normalize_ecb_quote(1_000_000_000_000, 1), None);
        let rows: Vec<(String, i64, String, String, i64)> = {
            let mut stmt = conn
                .prepare(
                    "SELECT quote_code, rate_e8, source, rate_date, fetched_ms
                     FROM exchange_rates ORDER BY quote_code",
                )
                .unwrap();
            stmt.query_map([], |r| {
                Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?))
            })
            .unwrap()
            .map(|r| r.unwrap())
            .collect()
        };
        assert_eq!(
            rows,
            vec![
                (
                    "EUR".to_string(),
                    12_820_513,
                    "ecb".to_string(),
                    "2026-12-15".to_string(),
                    777
                ),
                (
                    "JPY".to_string(),
                    2_083_333_333,
                    "ecb".to_string(),
                    "2026-12-15".to_string(),
                    777
                ),
                (
                    "USD".to_string(),
                    13_787_179,
                    "ecb".to_string(),
                    "2026-12-15".to_string(),
                    777
                ),
            ]
        );
        let non_cny_base: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM exchange_rates WHERE base_code <> 'CNY'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(non_cny_base, 0);
        for (code, quote_per_cny) in [
            ("USD", 13_787_179_i64),
            ("JPY", 2_083_333_333),
            ("EUR", 12_820_513),
        ] {
            let cached = currency(&conn, code);
            let expected = derive_cache_from_quote_per_cny(quote_per_cny).unwrap();
            assert_eq!(cached.rate_e8, expected, "code={code}");
            assert_eq!(cached.rate_source, "ecb", "code={code}");
            assert_eq!(cached.rate_date, "2026-12-15", "code={code}");
            assert_eq!(cached.rate_updated_ms, 777, "code={code}");
            assert_eq!(
                cached.rate_x1000,
                round_div_half_up(i128::from(expected), 100_000).unwrap(),
                "code={code}"
            );
        }
    }

    #[test]
    fn fx_store_quotes_ecb_derived_eur_requires_eligible_currency() {
        let mk_input = || FxStoreQuotesInput {
            base_code: "EUR".into(),
            source: "ecb".into(),
            fetched_ms: 42,
            quotes: vec![
                quote("CNY", "7.8", "2026-12-15"),
                quote("USD", "1.0754", "2026-12-15"),
            ],
        };

        let conn = preset_conn();
        let eur_id = currency(&conn, "EUR").id;
        CurrencyRepo::new(&conn).soft_delete(eur_id).unwrap();
        let dto = fx_store_quotes_on(&conn, mk_input()).unwrap();
        assert_eq!(
            dto,
            FxStoreQuotesDto {
                stored: 1,
                skipped: 1,
                currencies_updated: 1,
            }
        );
        assert_eq!(exchange_count(&conn, "EUR"), 0);
        assert_eq!(exchange_count(&conn, "USD"), 1);
        assert_eq!(raw_currency(&conn, eur_id).rate_e8, 0);

        let conn = preset_conn();
        conn.execute("DELETE FROM currencies WHERE code = 'EUR'", [])
            .unwrap();
        let dto = fx_store_quotes_on(&conn, mk_input()).unwrap();
        assert_eq!(
            dto,
            FxStoreQuotesDto {
                stored: 1,
                skipped: 1,
                currencies_updated: 1,
            }
        );
        assert_eq!(exchange_count(&conn, "EUR"), 0);

        let conn = preset_conn();
        conn.execute(
            "UPDATE currencies SET decimals_unknown = 1 WHERE code = 'EUR'",
            [],
        )
        .unwrap();
        let dto = fx_store_quotes_on(&conn, mk_input()).unwrap();
        assert_eq!(
            dto,
            FxStoreQuotesDto {
                stored: 1,
                skipped: 1,
                currencies_updated: 1,
            }
        );
        assert_eq!(exchange_count(&conn, "EUR"), 0);
        assert_eq!(currency(&conn, "EUR").rate_e8, 0);

        // 停用（use=0）仍写历史与派生行，只是不更新缓存。
        let conn = preset_conn();
        conn.execute("UPDATE currencies SET use = 0 WHERE code = 'EUR'", [])
            .unwrap();
        let dto = fx_store_quotes_on(&conn, mk_input()).unwrap();
        assert_eq!(
            dto,
            FxStoreQuotesDto {
                stored: 2,
                skipped: 1,
                currencies_updated: 1,
            }
        );
        let eur_row: i64 = conn
            .query_row(
                "SELECT rate_e8 FROM exchange_rates WHERE quote_code = 'EUR'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(eur_row, 12_820_513);
        let eur = currency(&conn, "EUR");
        assert_eq!(eur.rate_e8, 0);
        assert_eq!(eur.rate_source, "");
    }

    #[test]
    fn fx_store_quotes_disabled_and_unknown_decimals_policy() {
        let conn = preset_conn();
        conn.execute("UPDATE currencies SET use = 0 WHERE code = 'RUB'", [])
            .unwrap();
        conn.execute(
            "UPDATE currencies SET decimals_unknown = 1 WHERE code = 'CAD'",
            [],
        )
        .unwrap();
        conn.execute("UPDATE currencies SET auto = 0 WHERE code = 'JPY'", [])
            .unwrap();
        let dto = fx_store_quotes_on(
            &conn,
            FxStoreQuotesInput {
                base_code: "CNY".into(),
                source: "frankfurter".into(),
                fetched_ms: 11,
                quotes: vec![
                    quote("RUB", "12.5", "2026-12-15"),
                    quote("CAD", "5.2", "2026-12-15"),
                    quote("JPY", "24.199", "2026-12-15"),
                    quote("USD", "0.125", "2026-12-15"),
                ],
            },
        )
        .unwrap();
        assert_eq!(
            dto,
            FxStoreQuotesDto {
                stored: 3,
                skipped: 1,
                currencies_updated: 1,
            }
        );
        assert_eq!(exchange_count(&conn, "RUB"), 1);
        assert_eq!(exchange_count(&conn, "JPY"), 1);
        assert_eq!(exchange_count(&conn, "CAD"), 0);
        assert_eq!(exchange_count(&conn, "USD"), 1);
        let rub = currency(&conn, "RUB");
        assert_eq!(rub.rate_e8, 0);
        assert_eq!(rub.rate_source, "");
        let jpy = currency(&conn, "JPY");
        assert_eq!(jpy.rate_e8, 0);
        assert_eq!(jpy.rate_source, "");
        let cad = currency(&conn, "CAD");
        assert_eq!(cad.rate_e8, 0);
        let usd = currency(&conn, "USD");
        assert_eq!(usd.rate_e8, 800_000_000);
        assert_eq!(usd.rate_source, "frankfurter");
    }

    #[test]
    fn fx_store_quotes_structure_errors_leave_db_unchanged() {
        let conn = preset_conn();
        let cases = vec![
            FxStoreQuotesInput {
                base_code: "USD".into(),
                source: "frankfurter".into(),
                fetched_ms: 1,
                quotes: vec![quote("USD", "0.125", "2026-12-15")],
            },
            FxStoreQuotesInput {
                base_code: "CNY".into(),
                source: "ecb".into(),
                fetched_ms: 1,
                quotes: vec![quote("CNY", "7.8", "2026-12-15")],
            },
            FxStoreQuotesInput {
                base_code: "EUR".into(),
                source: "ecb".into(),
                fetched_ms: 1,
                quotes: vec![quote("USD", "1.0754", "2026-12-15")],
            },
            FxStoreQuotesInput {
                base_code: "EUR".into(),
                source: "ecb".into(),
                fetched_ms: 1,
                quotes: vec![
                    quote("CNY", "0", "2026-12-15"),
                    quote("USD", "1.0754", "2026-12-15"),
                ],
            },
            FxStoreQuotesInput {
                base_code: "EUR".into(),
                source: "ecb".into(),
                fetched_ms: 1,
                quotes: vec![
                    quote("CNY", "7.8", "bad-date"),
                    quote("USD", "1.0754", "2026-12-15"),
                ],
            },
            FxStoreQuotesInput {
                base_code: "CNY".into(),
                source: "manual".into(),
                fetched_ms: 1,
                quotes: vec![quote("USD", "0.125", "2026-12-15")],
            },
        ];
        for (i, input) in cases.into_iter().enumerate() {
            let err = fx_store_quotes_on(&conn, input).unwrap_err();
            assert_eq!(fx_code(&err), "rate_invalid", "case={i}");
            let rows: i64 = conn
                .query_row("SELECT COUNT(*) FROM exchange_rates", [], |r| r.get(0))
                .unwrap();
            assert_eq!(rows, 0, "case={i}");
            assert_eq!(currency(&conn, "USD").rate_e8, 0, "case={i}");
        }
    }

    #[test]
    fn fx_store_quotes_transaction_rolls_back_on_sql_error() {
        let conn = preset_conn();
        conn.execute_batch(
            "CREATE TRIGGER block_currency_cache BEFORE UPDATE ON currencies
             WHEN NEW.code = 'USD'
             BEGIN SELECT RAISE(ABORT, 'synthetic cache failure'); END;",
        )
        .unwrap();
        let err = fx_store_quotes_on(
            &conn,
            FxStoreQuotesInput {
                base_code: "CNY".into(),
                source: "frankfurter".into(),
                fetched_ms: 5,
                quotes: vec![quote("USD", "0.125", "2026-12-15")],
            },
        )
        .unwrap_err();
        assert!(err.to_string().contains("synthetic cache failure"), "{err}");
        assert_eq!(exchange_count(&conn, "USD"), 0);
        let usd = currency(&conn, "USD");
        assert_eq!(usd.rate_e8, 0);
        assert_eq!(usd.rate_source, "");
    }

    #[test]
    fn fx_clear_manual_restores_from_latest_with_priority_and_mirror() {
        let conn = preset_conn();
        let usd = currency(&conn, "USD").id;
        let repo = ExchangeRateRepo::new(&conn);
        for (date, rate_e8, source) in [
            ("2026-12-10", 710_000_000, "frankfurter"),
            ("2026-12-12", 720_000_000, "ecb"),
            ("2026-12-12", 730_000_000, "frankfurter"),
        ] {
            repo.upsert(&ExchangeRate {
                rate_date: date.into(),
                base_code: "CNY".into(),
                quote_code: "USD".into(),
                rate_e8,
                source: source.into(),
                fetched_ms: 1,
            })
            .unwrap();
        }
        fx_set_manual_rate_on(&conn, usd, "7.5".into()).unwrap();
        let manual = raw_currency(&conn, usd);
        assert_eq!(manual.rate_e8, 750_000_000);
        assert_eq!(manual.rate_x1000, 7500);
        assert_eq!(manual.rate_source, "manual");
        assert_eq!(manual.rate_date, "");
        assert!(manual.rate_updated_ms > 0);

        fx_clear_manual_rate_on(&conn, usd).unwrap();
        let cleared = raw_currency(&conn, usd);
        assert_eq!(
            derive_cache_from_quote_per_cny(730_000_000).unwrap(),
            13_698_630
        );
        assert_eq!(cleared.rate_e8, 13_698_630);
        assert_eq!(cleared.rate_source, "frankfurter");
        assert_eq!(cleared.rate_date, "2026-12-12");
        assert_eq!(cleared.rate_x1000, 137);
        let usd_rows: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM exchange_rates WHERE quote_code = 'USD'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(usd_rows, 3);

        // VND 镜像 half-up 可为 0，不 clamp。
        let vnd = currency(&conn, "VND").id;
        repo.upsert(&ExchangeRate {
            rate_date: "2026-12-14".into(),
            base_code: "CNY".into(),
            quote_code: "VND".into(),
            rate_e8: 350_000_000_000,
            source: "ecb".into(),
            fetched_ms: 2,
        })
        .unwrap();
        fx_set_manual_rate_on(&conn, vnd, "0.0003".into()).unwrap();
        assert_eq!(raw_currency(&conn, vnd).rate_e8, 30_000);
        fx_clear_manual_rate_on(&conn, vnd).unwrap();
        let vnd_after = raw_currency(&conn, vnd);
        assert_eq!(vnd_after.rate_e8, 28_571);
        assert_eq!(vnd_after.rate_x1000, 0);
        assert_eq!(vnd_after.rate_source, "ecb");
        assert_eq!(vnd_after.rate_date, "2026-12-14");
        let vnd_rows: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM exchange_rates WHERE quote_code = 'VND'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(vnd_rows, 1);

        // 无历史行：清零。
        let jpy = currency(&conn, "JPY").id;
        fx_set_manual_rate_on(&conn, jpy, "0.048".into()).unwrap();
        assert_eq!(raw_currency(&conn, jpy).rate_source, "manual");
        fx_clear_manual_rate_on(&conn, jpy).unwrap();
        let jpy_after = raw_currency(&conn, jpy);
        assert_eq!(
            (
                jpy_after.rate_e8,
                jpy_after.rate_x1000,
                jpy_after.rate_updated_ms
            ),
            (0, 0, 0)
        );
        assert_eq!(jpy_after.rate_source, "");
        assert_eq!(jpy_after.rate_date, "");

        assert_eq!(
            fx_code(&fx_set_manual_rate_on(&conn, 0, "7.0".into()).unwrap_err()),
            "currency_read_only"
        );
        assert_eq!(
            fx_code(&fx_clear_manual_rate_on(&conn, 0).unwrap_err()),
            "currency_read_only"
        );
        assert_eq!(
            fx_code(&fx_set_manual_rate_on(&conn, 999_999, "7.0".into()).unwrap_err()),
            "currency_not_found"
        );
        assert_eq!(
            fx_code(&fx_clear_manual_rate_on(&conn, 999_999).unwrap_err()),
            "currency_not_found"
        );
        for bad in ["", "abc", "0", "0.0", "-1", "1e2", "10001", " 1", "1.2.3"] {
            assert_eq!(
                fx_code(&fx_set_manual_rate_on(&conn, usd, bad.into()).unwrap_err()),
                "rate_invalid",
                "bad={bad}"
            );
        }
        assert_eq!(raw_currency(&conn, usd).rate_e8, 13_698_630);

        let rub = currency(&conn, "RUB").id;
        conn.execute("UPDATE currencies SET use = 0 WHERE id = ?1", [rub])
            .unwrap();
        fx_set_manual_rate_on(&conn, rub, "0.11".into()).unwrap();
        assert_eq!(raw_currency(&conn, rub).rate_source, "manual");

        let chf = CurrencyRepo::new(&conn)
            .insert(&Currency {
                code: "CHF".into(),
                name: "CHF".into(),
                decimals: 2,
                ..Default::default()
            })
            .unwrap();
        CurrencyRepo::new(&conn).soft_delete(chf).unwrap();
        assert_eq!(
            fx_code(&fx_set_manual_rate_on(&conn, chf, "8".into()).unwrap_err()),
            "currency_not_found"
        );
        assert_eq!(
            fx_code(&fx_clear_manual_rate_on(&conn, chf).unwrap_err()),
            "currency_not_found"
        );
    }

    #[test]
    fn fx_lookup_rate_direction_history_estimate_cross_and_errors() {
        let conn = preset_conn();
        let repo = ExchangeRateRepo::new(&conn);
        for (date, quote_code, rate_e8, source) in [
            ("2026-12-10", "USD", 14_000_000, "frankfurter"),
            ("2026-12-12", "USD", 13_000_000, "ecb"),
            ("2026-12-12", "USD", 12_500_000, "frankfurter"),
            ("2026-12-10", "JPY", 2_419_900_000, "frankfurter"),
        ] {
            repo.upsert(&ExchangeRate {
                rate_date: date.into(),
                base_code: "CNY".into(),
                quote_code: quote_code.into(),
                rate_e8,
                source: source.into(),
                fetched_ms: 1,
            })
            .unwrap();
        }

        let direct =
            fx_lookup_rate_on(&conn, "cny".into(), "USD".into(), "2026-12-12".into()).unwrap();
        assert_eq!(direct.from_code, "CNY");
        assert_eq!(direct.to_code, "USD");
        assert_eq!(direct.rate_e8, 12_500_000);
        assert_eq!(direct.rate_date, "2026-12-12");
        assert_eq!(direct.source, "frankfurter");
        assert!(!direct.estimated);
        assert_eq!(direct.legs.len(), 1);
        assert_eq!(direct.legs[0].code, "USD");
        assert_eq!(direct.legs[0].cny_per_unit_e8_rounded, 800_000_000);
        assert_eq!(direct.legs[0].source, "frankfurter");
        assert!(!direct.legs[0].estimated);

        let earlier =
            fx_lookup_rate_on(&conn, "CNY".into(), "USD".into(), "2026-12-11".into()).unwrap();
        assert_eq!(earlier.rate_e8, 14_000_000);
        assert_eq!(earlier.rate_date, "2026-12-10");
        assert!(!earlier.estimated);

        let est =
            fx_lookup_rate_on(&conn, "CNY".into(), "USD".into(), "2026-12-09".into()).unwrap();
        assert_eq!(est.rate_e8, 14_000_000);
        assert_eq!(est.rate_date, "2026-12-10");
        assert!(est.estimated);
        assert!(est.legs[0].estimated);

        let reverse =
            fx_lookup_rate_on(&conn, "USD".into(), "CNY".into(), "2026-12-12".into()).unwrap();
        assert_eq!(reverse.from_code, "USD");
        assert_eq!(reverse.to_code, "CNY");
        assert_eq!(reverse.rate_e8, 800_000_000);
        assert_eq!(reverse.source, "frankfurter");
        assert_eq!(reverse.legs.len(), 1);
        assert_eq!(reverse.legs[0].code, "USD");

        let same =
            fx_lookup_rate_on(&conn, "USD".into(), "usd".into(), "2026-12-12".into()).unwrap();
        assert_eq!(same.rate_e8, 100_000_000);
        assert_eq!(same.source, "identity");
        assert_eq!(same.rate_date, "");
        assert!(!same.estimated);
        assert!(same.legs.is_empty());

        let usd = currency(&conn, "USD").id;
        fx_set_manual_rate_on(&conn, usd, "7.1234".into()).unwrap();
        let manual_lookup =
            fx_lookup_rate_on(&conn, "USD".into(), "CNY".into(), "2026-12-12".into()).unwrap();
        assert_eq!(manual_lookup.rate_e8, 712_340_000);
        assert_eq!(manual_lookup.source, "manual");
        assert_eq!(manual_lookup.rate_date, "");
        assert!(!manual_lookup.estimated);
        assert_eq!(manual_lookup.legs.len(), 1);
        assert_eq!(manual_lookup.legs[0].source, "manual");
        let cross =
            fx_lookup_rate_on(&conn, "USD".into(), "JPY".into(), "2026-12-09".into()).unwrap();
        let ratio = cross_ratio(
            cny_per_unit_from_e8(712_340_000).unwrap(),
            cny_per_unit_from_quote(2_419_900_000).unwrap(),
        )
        .unwrap();
        let expected = round_div_half_up(ratio.num * RATE_SCALE, ratio.den).unwrap();
        assert_eq!(cross.rate_e8, expected);
        assert!(cross.rate_e8 > 10_000_000_000);
        assert_eq!(cross.rate_date, "2026-12-10");
        assert_eq!(cross.source, "cross");
        assert!(cross.estimated);
        assert_eq!(cross.legs.len(), 2);
        assert_eq!(cross.legs[0].code, "USD");
        assert_eq!(cross.legs[0].source, "manual");
        assert_eq!(cross.legs[0].rate_date, "");
        assert!(!cross.legs[0].estimated);
        assert_eq!(cross.legs[1].code, "JPY");
        assert_eq!(cross.legs[1].source, "frankfurter");
        assert_eq!(cross.legs[1].rate_date, "2026-12-10");
        assert!(cross.legs[1].estimated);

        assert_eq!(
            fx_code(
                &fx_lookup_rate_on(&conn, "CNY".into(), "USD".into(), "2026-02-30".into())
                    .unwrap_err()
            ),
            "rate_invalid"
        );
        assert_eq!(
            fx_code(
                &fx_lookup_rate_on(&conn, "CNY".into(), "XAU".into(), "2026-12-12".into())
                    .unwrap_err()
            ),
            "currency_not_found"
        );
        assert_eq!(
            fx_code(
                &fx_lookup_rate_on(&conn, "US".into(), "USD".into(), "2026-12-12".into())
                    .unwrap_err()
            ),
            "currency_invalid"
        );
        let cad = currency(&conn, "CAD").id;
        conn.execute(
            "UPDATE currencies SET decimals_unknown = 1 WHERE id = ?1",
            [cad],
        )
        .unwrap();
        assert_eq!(
            fx_code(
                &fx_lookup_rate_on(&conn, "CNY".into(), "CAD".into(), "2026-12-12".into())
                    .unwrap_err()
            ),
            "decimals_unsupported"
        );
        let twd = currency(&conn, "TWD").id;
        CurrencyRepo::new(&conn).soft_delete(twd).unwrap();
        assert_eq!(
            fx_code(
                &fx_lookup_rate_on(&conn, "CNY".into(), "TWD".into(), "2026-12-12".into())
                    .unwrap_err()
            ),
            "currency_not_found"
        );
        assert_eq!(
            fx_code(
                &fx_lookup_rate_on(&conn, "CNY".into(), "GBP".into(), "2026-12-12".into())
                    .unwrap_err()
            ),
            "rate_missing"
        );
    }

    #[test]
    fn fx_merge_catalog_whitelist_and_no_overwrite() {
        let conn = preset_conn();
        conn.execute(
            "UPDATE currencies SET name = '', symbol = '' WHERE code = 'EUR'",
            [],
        )
        .unwrap();
        conn.execute(
            "UPDATE currencies SET name = 'My USD' WHERE code = 'USD'",
            [],
        )
        .unwrap();
        let jpy_id = currency(&conn, "JPY").id;
        CurrencyRepo::new(&conn).soft_delete(jpy_id).unwrap();
        let max_sort_before: i64 = conn
            .query_row("SELECT MAX(sort) FROM currencies", [], |r| r.get(0))
            .unwrap();

        let input = FxCatalogMergeInput {
            entries: vec![
                FxCatalogEntryInput {
                    code: "USD".into(),
                    name: "US Dollar".into(),
                    symbol: "US$".into(),
                },
                FxCatalogEntryInput {
                    code: "EUR".into(),
                    name: "Euro".into(),
                    symbol: "€".into(),
                },
                FxCatalogEntryInput {
                    code: "CHF".into(),
                    name: "Swiss Franc".into(),
                    symbol: "Fr".into(),
                },
                FxCatalogEntryInput {
                    code: "VUV".into(),
                    name: "Vanuatu Vatu".into(),
                    symbol: "VT".into(),
                },
                FxCatalogEntryInput {
                    code: "KWD".into(),
                    name: "Kuwaiti Dinar".into(),
                    symbol: "KD".into(),
                },
                FxCatalogEntryInput {
                    code: "XAU".into(),
                    name: "Gold".into(),
                    symbol: "Au".into(),
                },
                FxCatalogEntryInput {
                    code: "JPY".into(),
                    name: "Japanese Yen".into(),
                    symbol: "¥".into(),
                },
                FxCatalogEntryInput {
                    code: "us".into(),
                    name: "Bad".into(),
                    symbol: "B".into(),
                },
                FxCatalogEntryInput {
                    code: "THB".into(),
                    name: String::new(),
                    symbol: "฿".into(),
                },
                FxCatalogEntryInput {
                    code: "MYR".into(),
                    name: "Ringgit".into(),
                    symbol: "12345".into(),
                },
            ],
        };
        let dto = fx_merge_catalog_on(&conn, input).unwrap();
        assert_eq!(
            dto,
            FxCatalogMergeDto {
                inserted: 2,
                updated: 1,
                skipped: 7,
            }
        );

        let eur = currency(&conn, "EUR");
        assert_eq!(eur.name, "Euro");
        assert_eq!(eur.symbol, "€");
        let usd = currency(&conn, "USD");
        assert_eq!(usd.name, "My USD");
        assert_eq!(usd.symbol, "US$");
        let chf = currency(&conn, "CHF");
        assert_eq!(chf.name, "Swiss Franc");
        assert_eq!(chf.symbol, "Fr");
        assert_eq!(chf.decimals, 2);
        assert!(!chf.enabled);
        assert!(chf.auto);
        assert!(!chf.custom);
        assert!(!chf.decimals_unknown);
        assert_eq!(chf.rate_e8, 0);
        assert_eq!(chf.rate_source, "");
        assert_eq!(chf.sort, max_sort_before + 1);
        let vuv = currency(&conn, "VUV");
        assert_eq!(vuv.decimals, 0);
        assert!(!vuv.enabled);
        assert!(vuv.auto);
        assert_eq!(vuv.sort, max_sort_before + 2);
        assert!(raw_currency(&conn, jpy_id).deleted);
        let jpy_rows: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM currencies WHERE UPPER(code) = 'JPY'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(jpy_rows, 1);
        let active = CurrencyRepo::new(&conn).list_all().unwrap();
        assert!(!active.iter().any(|c| c.code == "KWD" || c.code == "XAU"));

        let again = fx_merge_catalog_on(
            &conn,
            FxCatalogMergeInput {
                entries: vec![
                    FxCatalogEntryInput {
                        code: "CHF".into(),
                        name: "Other".into(),
                        symbol: "Other".into(),
                    },
                    FxCatalogEntryInput {
                        code: "EUR".into(),
                        name: "Other".into(),
                        symbol: "Other".into(),
                    },
                ],
            },
        )
        .unwrap();
        assert_eq!(
            again,
            FxCatalogMergeDto {
                inserted: 0,
                updated: 0,
                skipped: 2,
            }
        );
        assert_eq!(currency(&conn, "CHF").name, "Swiss Franc");
    }

    #[test]
    fn fx_record_sync_result_failure_preserves_last_success() {
        let conn = preset_conn();
        fx_record_sync_result_on(
            &conn,
            true,
            "frankfurter".into(),
            "old error".into(),
            1000,
            "2026-12-15".into(),
        )
        .unwrap();
        let s = fx_get_settings_on(&conn).unwrap();
        assert_eq!(s.last_sync_ms, 1000);
        assert!(s.last_sync_ok);
        assert_eq!(s.last_source, "frankfurter");
        assert_eq!(s.last_rate_date, "2026-12-15");
        assert_eq!(s.last_error, "");

        fx_record_sync_result_on(
            &conn,
            true,
            "ecb".into(),
            String::new(),
            2000,
            String::new(),
        )
        .unwrap();
        let s = fx_get_settings_on(&conn).unwrap();
        assert_eq!(s.last_sync_ms, 2000);
        assert_eq!(s.last_source, "ecb");
        assert_eq!(s.last_rate_date, "2026-12-15");

        fx_record_sync_result_on(
            &conn,
            false,
            "ecb".into(),
            "network down".into(),
            3000,
            "2027-01-01".into(),
        )
        .unwrap();
        let s = fx_get_settings_on(&conn).unwrap();
        assert!(!s.last_sync_ok);
        assert_eq!(s.last_error, "network down");
        assert_eq!(s.last_sync_ms, 2000);
        assert_eq!(s.last_source, "ecb");
        assert_eq!(s.last_rate_date, "2026-12-15");
        assert_eq!(config_value(&conn, "fx_last_sync_ok").as_deref(), Some("0"));
        assert_eq!(
            config_value(&conn, "fx_last_error").as_deref(),
            Some("network down")
        );
        let rate_rows: i64 = conn
            .query_row("SELECT COUNT(*) FROM exchange_rates", [], |r| r.get(0))
            .unwrap();
        assert_eq!(rate_rows, 0);

        let fresh = preset_conn();
        fx_record_sync_result_on(
            &fresh,
            false,
            "ecb".into(),
            "offline".into(),
            5,
            "2026-12-15".into(),
        )
        .unwrap();
        let fs = fx_get_settings_on(&fresh).unwrap();
        assert_eq!(fs.last_sync_ms, 0);
        assert_eq!(fs.last_source, "");
        assert_eq!(fs.last_rate_date, "");
        assert_eq!(fs.last_error, "offline");
    }

    #[test]
    fn fx_bridge_error_prefix_keeps_stable_codes() {
        let conn = preset_conn();
        let err = fx_set_manual_rate_on(&conn, RMB_ID, "7".into()).unwrap_err();
        let bridged = ensure_fx_error_prefix(BridgeError::from(err));
        assert!(
            bridged.message.starts_with("FX_ERR:currency_read_only:"),
            "{}",
            bridged.message
        );
        let err = fx_accept_consent_on(&conn, 2).unwrap_err();
        let bridged = ensure_fx_error_prefix(BridgeError::from(err));
        assert!(
            bridged.message.starts_with("FX_ERR:consent_version:"),
            "{}",
            bridged.message
        );
        let bridged = ensure_fx_error_prefix(BridgeError {
            message: "database error: boom".into(),
        });
        assert!(bridged.message.starts_with("FX_ERR:internal:"));
    }

    #[test]
    fn fx_rejects_fragment_url_and_same_batch_out_of_order_keeps_max_date() {
        let conn = preset_conn();
        let frag_err = fx_set_settings_on(
            &conn,
            FxSettingsInput {
                enabled: false,
                self_host_url: "https://fx.example.com/proxy#frag".into(),
                source_order: vec!["frankfurter".into()],
            },
        )
        .unwrap_err();
        assert_eq!(fx_code(&frag_err), "invalid_url");

        conn.execute(
            "UPDATE currencies SET rate_date = '2026-12-01', auto = 1, use = 1, rate_source = 'frankfurter'
             WHERE code = 'USD'",
            [],
        )
        .unwrap();
        // 同批乱序：先新日期 2026-12-15 (0.14)，后旧日期 2026-12-10 (0.20) → 缓存必须保留 2026-12-15
        let out = fx_store_quotes_on(
            &conn,
            FxStoreQuotesInput {
                base_code: "CNY".into(),
                source: "frankfurter".into(),
                fetched_ms: 1_700_000_000_000,
                quotes: vec![
                    FxQuoteInput {
                        quote_code: "USD".into(),
                        rate_date: "2026-12-15".into(),
                        rate_decimal: "0.14".into(),
                    },
                    FxQuoteInput {
                        quote_code: "USD".into(),
                        rate_date: "2026-12-10".into(),
                        rate_decimal: "0.20".into(),
                    },
                ],
            },
        )
        .unwrap();
        assert_eq!(out.stored, 2);
        let (date, rate_x1000): (String, i64) = conn
            .query_row(
                "SELECT rate_date, rate_x1000 FROM currencies WHERE code = 'USD'",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        assert_eq!(date, "2026-12-15");
        assert!(
            rate_x1000 > 7000,
            "应保留新日期汇率而非旧日期，got {rate_x1000}"
        );
    }
}
