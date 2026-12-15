//! 多币种汇率/换算 bridge 内部实现（ADR-0077）。
//!
//! 稳定错误码统一通过 [`fx_err`] 构造，公开包装经 [`ensure_fx_error_prefix`]
//! 去除 `StorageError` 的 Display 前缀，保证 Dart 侧拿到 `FX_ERR:<code>: `。
//! 换算按 ADR §3.4 的唯一读取优先级执行，交叉汇率经 CNY 有理数合并后一次
//! half-up；本模块不保存任何浮点金额或汇率。

use std::collections::HashMap;

use rstar_core::currency::{
    cny_per_unit_from_e8, cny_per_unit_from_quote, convert_with_ratio, cross_ratio,
    derive_cache_from_quote_per_cny, round_div_half_up, CurrencyError, RateRatio, MAX_RATE_E8,
    RATE_SCALE,
};
use rstar_storage::repo::{Book, BookRepo, Currency, CurrencyRepo, ExchangeRateRepo};
use rstar_storage::seed::RMB_ID;
use rstar_storage::StorageError;
use rusqlite::Connection;

use crate::api::{BridgeError, CurrencyConversionDto, CurrencyConversionInput, FxRateLegDto};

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

/// 读取账本与其审计标记；账本不存在为 `FX_ERR:book_not_found`。
pub(crate) fn load_book(conn: &Connection, book_id: i64) -> Result<(Book, i64), StorageError> {
    let book = BookRepo::new(conn).get(book_id).map_err(|e| match e {
        StorageError::NotFound(..) => fx_err("book_not_found", format!("book id={book_id}")),
        other => other,
    })?;
    let audit = book_currency_audit(conn, book_id)?;
    Ok((book, audit))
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

/// 连接级 [`crate::api::convert_currency_amount`]。
pub(crate) fn convert_currency_amount_on(
    conn: &Connection,
    input: CurrencyConversionInput,
) -> Result<CurrencyConversionDto, StorageError> {
    let (book, audit) = load_book(conn, input.book_id)?;
    // 旧非 RMB 待审计门禁先于 0 金额/identity 短路（ADR §8.4）。
    if book.currency_id != RMB_ID && audit == 1 {
        return Err(fx_err(
            "legacy_audit_pending",
            format!("legacy non-RMB book id={} awaits currency audit", book.id),
        ));
    }
    if !is_valid_local_date(&input.local_date) {
        return Err(fx_err(
            "rate_invalid",
            format!("invalid local_date: {}", input.local_date),
        ));
    }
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

    let selected_is_main =
        input.selected_currency_id == 0 || input.selected_currency_id == book.currency_id;
    let selected_currency = if selected_is_main {
        None
    } else {
        let Some(c) = currencies.get(&input.selected_currency_id) else {
            return Err(fx_err(
                "currency_not_found",
                format!("currency id={}", input.selected_currency_id),
            ));
        };
        if c.decimals_unknown || (c.decimals != 0 && c.decimals != 2) {
            return Err(fx_err(
                "decimals_unsupported",
                format!("currency {} decimals unsupported", c.code),
            ));
        }
        if !c.enabled {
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

    if input.input_cents == 0 || selected_is_main {
        return Ok(CurrencyConversionDto {
            amount_cents: input.input_cents,
            currency_amount_cents: 0,
            currency_id: RMB_ID,
            currency_rate_e8: RMB_RATE_SCALE_FALLBACK,
            currency_rate_date: String::new(),
            currency_rate_source: "identity".to_string(),
            currency_rate_est: false,
            currency_decimals: selected_decimals,
            base_decimals,
            display_currency_code: display.code,
            display_currency_symbol: display.symbol,
            display_currency_decimals: display.decimals,
            display_legacy_audit_read_only: display.legacy_audit_read_only,
            rate_legs: Vec::new(),
        });
    }
    let Some(selected) = selected_currency.as_ref() else {
        return Err(fx_err("internal", "selected currency unresolved"));
    };

    let mut legs: Vec<FxRateLegDto> = Vec::new();
    let selected_resolved = resolve_cny_per_unit(conn, selected, &input.local_date)?;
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
        let resolved = resolve_cny_per_unit(conn, base, &input.local_date)?;
        if let Some(leg) = resolved.leg {
            legs.push(leg);
        }
        resolved.ratio
    };
    let ratio = cross_ratio(from_ratio, to_ratio).map_err(map_currency_err)?;
    let amount =
        convert_with_ratio(input.input_cents, ratio, base_decimals).map_err(map_currency_err)?;
    let rate_e8 = ratio_to_e8(ratio)?;

    let (rate_date, rate_source, rate_est) = match legs.len() {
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
    };

    Ok(CurrencyConversionDto {
        amount_cents: amount,
        currency_amount_cents: input.input_cents,
        currency_id: selected.id,
        currency_rate_e8: rate_e8,
        currency_rate_date: rate_date,
        currency_rate_source: rate_source,
        currency_rate_est: rate_est,
        currency_decimals: selected.decimals,
        base_decimals,
        display_currency_code: display.code,
        display_currency_symbol: display.symbol,
        display_currency_decimals: display.decimals,
        display_legacy_audit_read_only: display.legacy_audit_read_only,
        rate_legs: legs,
    })
}
