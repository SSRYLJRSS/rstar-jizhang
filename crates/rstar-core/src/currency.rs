//! 多币种换算纯函数（ADR-0076）。
//!
//! 只做精确整数/有理数运算：金额 `i64` 分（统一 ×100 主单位），汇率 `i64` e8
//! （1e8 = 1.0），中间量 `i128` 全 checked，固定 half-up（远离零）只在目标
//! 最小单位上舍入一次；零 IO、零浮点、无 panic 路径。

/// e8 定点标度：1.0 对应 `100_000_000`。
pub const RATE_SCALE: i128 = 100_000_000;

/// 换算输入金额绝对值上限（`1e13` 分 = 1e11 主单位）；越界返回
/// [`CurrencyError::AmountOverflow`]，避免下游乘法溢出与静默截断。
pub const MAX_CONVERT_AMOUNT_CENTS: i64 = 10_000_000_000_000;

/// 汇率 e8 上限（`1e12`）；对应 1 单位源币最多兑换 10000 单位目标币。
pub const MAX_RATE_E8: i64 = 1_000_000_000_000;

/// 旧兼容列 `rate_x1000` 的输入上限（`MAX_RATE_E8 / 100_000`）。
pub const MAX_RATE_X1000: i64 = 10_000_000;

/// 有理数汇率比值：`num / den`，表示 1 单位源币可兑换的目标币主单位数。
///
/// 交叉汇率固定经 CNY 合并为一个比值后再一次性舍入，避免中间取整误差累积。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct RateRatio {
    /// 分子（换算方向：源币 → 目标币）。
    pub num: i128,
    /// 分母（必须为正）。
    pub den: i128,
}

/// 换算引擎错误；调用方按变体映射到 `FX_ERR:<code>` 稳定错误码。
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum CurrencyError {
    /// 目标小数位不在支持的 `{0, 2}` 集合内。
    #[error("unsupported currency decimals: {0}")]
    DecimalsUnsupported(i64),
    /// 缺少可用汇率（不静默 1:1）。
    #[error("rate missing: {0}")]
    RateMissing(String),
    /// 汇率非正、越界或比值非法。
    #[error("rate invalid: {0}")]
    RateInvalid(String),
    /// 金额越界或中间/结果溢出。
    #[error("amount overflow")]
    AmountOverflow,
    /// 汇率十进制字符串格式非法。
    #[error("decimal parse error: {0}")]
    DecimalParse(String),
}

/// 非负整数除法并 half-up（远离零）舍入到 `i64`。
///
/// `den <= 0` 为 `RateInvalid`；`i128::MIN`、中间乘法/加法溢出或结果超 `i64`
/// 均返回 `AmountOverflow`，绝不 panic。
pub fn round_div_half_up(num: i128, den: i128) -> Result<i64, CurrencyError> {
    if den <= 0 {
        return Err(CurrencyError::RateInvalid(
            "denominator must be positive".to_string(),
        ));
    }
    let sign = num.signum();
    let a = num.checked_abs().ok_or(CurrencyError::AmountOverflow)?;
    let den2 = den.checked_mul(2).ok_or(CurrencyError::AmountOverflow)?;
    let n = a
        .checked_mul(2)
        .and_then(|v| v.checked_add(den))
        .ok_or(CurrencyError::AmountOverflow)?;
    let out = (n / den2)
        .checked_mul(sign)
        .ok_or(CurrencyError::AmountOverflow)?;
    i64::try_from(out).map_err(|_| CurrencyError::AmountOverflow)
}

/// 把金额最小单位（×100 主单位）按 e8 汇率换算到目标币种。
///
/// `rate_e8` 方向为「1 单位源币 = rate_e8 / 1e8 单位目标币」；`dst_decimals`
/// 仅支持 0/2 位。正负号按绝对值换算后恢复，`i64::MIN` 判界不 panic。
pub fn convert_with_rate(
    amount_cents: i64,
    rate_e8: i64,
    dst_decimals: i64,
) -> Result<i64, CurrencyError> {
    let abs = checked_amount(amount_cents)?;
    ensure_rate_e8(rate_e8, "rate_e8")?;
    let scale = minor_scale(dst_decimals)?;
    finish_convert(
        abs,
        amount_cents.signum(),
        i128::from(rate_e8),
        RATE_SCALE,
        scale,
    )
}

/// 用精确 [`RateRatio`] 换算到目标币种（交叉汇率不先取整）。
pub fn convert_with_ratio(
    amount_cents: i64,
    ratio: RateRatio,
    dst_decimals: i64,
) -> Result<i64, CurrencyError> {
    let abs = checked_amount(amount_cents)?;
    if ratio.num <= 0 || ratio.den <= 0 {
        return Err(CurrencyError::RateInvalid(
            "ratio must be positive".to_string(),
        ));
    }
    let scale = minor_scale(dst_decimals)?;
    finish_convert(abs, amount_cents.signum(), ratio.num, ratio.den, scale)
}

/// 两个币种的 CNY-per-unit e8 缓存值之间直接换算（经 CNY 合比，方向 from → to）。
pub fn convert_between(
    amount_cents: i64,
    from_cny_per_unit_e8: i64,
    to_cny_per_unit_e8: i64,
    dst_decimals: i64,
) -> Result<i64, CurrencyError> {
    let from = cny_per_unit_from_e8(from_cny_per_unit_e8)?;
    let to = cny_per_unit_from_e8(to_cny_per_unit_e8)?;
    let ratio = cross_ratio(from, to)?;
    convert_with_ratio(amount_cents, ratio, dst_decimals)
}

/// 解析汇率十进制字符串为 e8 定点整数。
///
/// 仅接受 `^[0-9]+(\.[0-9]+)?$`：无符号、指数与空白；小数位最多 8 位生效，
/// 第 9 位起按 half-up 进位到 8 位。格式错为 [`CurrencyError::DecimalParse`]；
/// 结果为 0 或超过 [`MAX_RATE_E8`] 为 [`CurrencyError::RateInvalid`]。
pub fn parse_rate_e8_decimal(raw: &str) -> Result<i64, CurrencyError> {
    let bad = || CurrencyError::DecimalParse(raw.to_string());
    let invalid = || CurrencyError::RateInvalid(raw.to_string());
    if raw.is_empty() {
        return Err(bad());
    }
    let bytes = raw.as_bytes();
    let mut dot_pos = None;
    for (i, &b) in bytes.iter().enumerate() {
        if b == b'.' {
            if dot_pos.is_some() {
                return Err(bad());
            }
            dot_pos = Some(i);
        } else if !b.is_ascii_digit() {
            return Err(bad());
        }
    }
    let (int_part, frac_part): (&[u8], &[u8]) = match dot_pos {
        Some(i) => (&bytes[..i], &bytes[i + 1..]),
        None => (bytes, &[]),
    };
    if int_part.is_empty() || (dot_pos.is_some() && frac_part.is_empty()) {
        return Err(bad());
    }

    let mut int_val: i128 = 0;
    for &b in int_part {
        let d = i128::from(b - b'0');
        int_val = int_val
            .checked_mul(10)
            .and_then(|v| v.checked_add(d))
            .ok_or_else(invalid)?;
        if int_val > i128::from(MAX_RATE_E8) {
            return Err(invalid());
        }
    }

    let mut frac8: i128 = 0;
    let take = frac_part.len().min(8);
    for &b in &frac_part[..take] {
        frac8 = frac8 * 10 + i128::from(b - b'0');
    }
    for _ in take..8 {
        frac8 *= 10;
    }
    if frac_part.len() > 8 && frac_part[8] >= b'5' {
        frac8 += 1;
    }

    let total = int_val
        .checked_mul(RATE_SCALE)
        .and_then(|v| v.checked_add(frac8))
        .ok_or_else(invalid)?;
    if total <= 0 || total > i128::from(MAX_RATE_E8) {
        return Err(invalid());
    }
    i64::try_from(total).map_err(|_| invalid())
}

/// `exchange_rates.rate_e8`（1 CNY = quote 单位）转 CNY-per-unit 有理数（不取整）。
pub fn cny_per_unit_from_quote(quote_per_cny_e8: i64) -> Result<RateRatio, CurrencyError> {
    ensure_rate_e8(quote_per_cny_e8, "quote_per_cny_e8")?;
    Ok(RateRatio {
        num: RATE_SCALE,
        den: i128::from(quote_per_cny_e8),
    })
}

/// CNY-per-unit e8 缓存值转有理数；范围与 e8 汇率一致。
pub fn cny_per_unit_from_e8(cny_per_unit_e8: i64) -> Result<RateRatio, CurrencyError> {
    ensure_rate_e8(cny_per_unit_e8, "cny_per_unit_e8")?;
    Ok(RateRatio {
        num: i128::from(cny_per_unit_e8),
        den: RATE_SCALE,
    })
}

/// 合并两腿为单个方向比值 `from / to`（经 CNY），并用 gcd 约分。
///
/// 任一腿非正为 `RateInvalid`；乘法溢出为 `AmountOverflow`。
pub fn cross_ratio(from: RateRatio, to: RateRatio) -> Result<RateRatio, CurrencyError> {
    if from.num <= 0 || from.den <= 0 || to.num <= 0 || to.den <= 0 {
        return Err(CurrencyError::RateInvalid(
            "ratio must be positive".to_string(),
        ));
    }
    let num = from
        .num
        .checked_mul(to.den)
        .ok_or(CurrencyError::AmountOverflow)?;
    let den = from
        .den
        .checked_mul(to.num)
        .ok_or(CurrencyError::AmountOverflow)?;
    let g = gcd_i128(num, den);
    Ok(RateRatio {
        num: num / g,
        den: den / g,
    })
}

/// 由 `quote_per_cny_e8` 派生 `currencies.rate_e8` 缓存：
/// `round_half_up(1e16, quote_per_cny_e8)`，结果须落在 `1..=MAX_RATE_E8`。
///
/// 在线同步与清除手动汇率共用同一公式，避免两处口径漂移。
pub fn derive_cache_from_quote_per_cny(quote_per_cny_e8: i64) -> Result<i64, CurrencyError> {
    ensure_rate_e8(quote_per_cny_e8, "quote_per_cny_e8")?;
    let value = round_div_half_up(RATE_SCALE * RATE_SCALE, i128::from(quote_per_cny_e8))?;
    if !(1..=MAX_RATE_E8).contains(&value) {
        return Err(CurrencyError::RateInvalid(format!(
            "derived cny_per_unit_e8 out of range: {value}"
        )));
    }
    Ok(value)
}

/// ISO 4217 币种 0/2 位小数白名单（唯一来源，供外部目录同步过滤）。
///
/// 3 位及以上（如 KWD/BHD/OMR）与未知/非货币代码返回 `None`；渲染不读本表，
/// 显示始终以 `currencies.decimals` 为唯一数据源。
pub fn iso_decimals_supported(code: &str) -> Option<i64> {
    match code {
        "BIF" | "CLP" | "DJF" | "GNF" | "ISK" | "JPY" | "KMF" | "KRW" | "PYG" | "RWF" | "UGX"
        | "VND" | "VUV" | "XAF" | "XOF" | "XPF" => Some(0),
        "AED" | "AFN" | "ALL" | "AMD" | "ANG" | "AOA" | "ARS" | "AUD" | "AWG" | "AZN" | "BAM"
        | "BBD" | "BDT" | "BGN" | "BMD" | "BND" | "BOB" | "BOV" | "BRL" | "BSD" | "BTN" | "BWP"
        | "BYN" | "BZD" | "CAD" | "CDF" | "CHE" | "CHF" | "CHW" | "CNY" | "COP" | "COU" | "CRC"
        | "CUP" | "CVE" | "CZK" | "DKK" | "DOP" | "DZD" | "EGP" | "ERN" | "ETB" | "EUR" | "FJD"
        | "FKP" | "GBP" | "GEL" | "GHS" | "GIP" | "GMD" | "GTQ" | "GYD" | "HKD" | "HNL" | "HTG"
        | "HUF" | "IDR" | "ILS" | "INR" | "IRR" | "JMD" | "KES" | "KGS" | "KHR" | "KPW" | "KYD"
        | "KZT" | "LAK" | "LBP" | "LKR" | "LRD" | "LSL" | "MAD" | "MDL" | "MGA" | "MKD" | "MMK"
        | "MNT" | "MOP" | "MRU" | "MUR" | "MVR" | "MWK" | "MXN" | "MXV" | "MYR" | "MZN" | "NAD"
        | "NGN" | "NIO" | "NOK" | "NPR" | "NZD" | "PAB" | "PEN" | "PGK" | "PHP" | "PKR" | "PLN"
        | "QAR" | "RON" | "RSD" | "RUB" | "SAR" | "SBD" | "SCR" | "SDG" | "SEK" | "SGD" | "SHP"
        | "SLE" | "SOS" | "SRD" | "SSP" | "STN" | "SVC" | "SYP" | "SZL" | "THB" | "TJS" | "TMT"
        | "TOP" | "TRY" | "TTD" | "TWD" | "TZS" | "UAH" | "USD" | "USN" | "UYU" | "UZS" | "VED"
        | "VES" | "WST" | "XCD" | "XCG" | "YER" | "ZAR" | "ZMW" | "ZWG" => Some(2),
        _ => None,
    }
}

fn ensure_rate_e8(value: i64, what: &str) -> Result<(), CurrencyError> {
    if (1..=MAX_RATE_E8).contains(&value) {
        Ok(())
    } else {
        Err(CurrencyError::RateInvalid(format!(
            "{what} out of range: {value}"
        )))
    }
}

fn checked_amount(amount_cents: i64) -> Result<i128, CurrencyError> {
    let abs = i128::from(amount_cents)
        .checked_abs()
        .ok_or(CurrencyError::AmountOverflow)?;
    if abs > i128::from(MAX_CONVERT_AMOUNT_CENTS) {
        return Err(CurrencyError::AmountOverflow);
    }
    Ok(abs)
}

fn minor_scale(dst_decimals: i64) -> Result<i128, CurrencyError> {
    match dst_decimals {
        0 => Ok(100),
        2 => Ok(1),
        other => Err(CurrencyError::DecimalsUnsupported(other)),
    }
}

fn finish_convert(
    abs: i128,
    sign: i64,
    num: i128,
    den: i128,
    scale: i128,
) -> Result<i64, CurrencyError> {
    let numerator = abs.checked_mul(num).ok_or(CurrencyError::AmountOverflow)?;
    let denominator = den
        .checked_mul(scale)
        .ok_or(CurrencyError::AmountOverflow)?;
    let q = round_div_half_up(numerator, denominator)?;
    let out = i128::from(q)
        .checked_mul(i128::from(sign))
        .and_then(|v| v.checked_mul(scale))
        .ok_or(CurrencyError::AmountOverflow)?;
    i64::try_from(out).map_err(|_| CurrencyError::AmountOverflow)
}

fn gcd_i128(mut a: i128, mut b: i128) -> i128 {
    while b != 0 {
        let t = a % b;
        a = b;
        b = t;
    }
    a
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used, clippy::expect_used)]

    use super::*;

    fn rate_invalid<T>(r: Result<T, CurrencyError>) -> bool {
        matches!(r, Err(CurrencyError::RateInvalid(_)))
    }

    fn amount_overflow<T>(r: Result<T, CurrencyError>) -> bool {
        matches!(r, Err(CurrencyError::AmountOverflow))
    }

    #[test]
    fn round_div_half_up_basic_and_signs() {
        assert_eq!(round_div_half_up(1, 2).unwrap(), 1);
        assert_eq!(round_div_half_up(-1, 2).unwrap(), -1);
        assert_eq!(round_div_half_up(1, 3).unwrap(), 0);
        assert_eq!(round_div_half_up(2, 3).unwrap(), 1);
        assert_eq!(round_div_half_up(-2, 3).unwrap(), -1);
        assert_eq!(round_div_half_up(3, 3).unwrap(), 1);
        assert_eq!(round_div_half_up(0, 7).unwrap(), 0);
        assert_eq!(round_div_half_up(5, 2).unwrap(), 3);
        assert_eq!(round_div_half_up(-5, 2).unwrap(), -3);
    }

    #[test]
    fn round_div_half_up_rejects_non_positive_den() {
        assert!(rate_invalid(round_div_half_up(1, 0)));
        assert!(rate_invalid(round_div_half_up(1, -2)));
        assert!(rate_invalid(round_div_half_up(0, 0)));
    }

    #[test]
    fn round_div_half_up_handles_i128_extremes() {
        assert!(amount_overflow(round_div_half_up(i128::MIN, 1)));
        assert!(amount_overflow(round_div_half_up(i128::MIN, 2)));
        assert!(amount_overflow(round_div_half_up(i128::MAX, 1)));
        assert!(amount_overflow(round_div_half_up(i128::MAX, i128::MAX)));
        assert_eq!(round_div_half_up(1, i128::MAX / 2).unwrap(), 0);
        assert!(amount_overflow(round_div_half_up(1, i128::MAX)));
        assert!(amount_overflow(round_div_half_up(
            i128::from(i64::MAX) + 1,
            1
        )));
    }

    #[test]
    fn convert_with_rate_two_decimal_vectors() {
        // 1000 JPY = 100000 分，JPY→CNY 0.048 = 4_800_000 e8。
        assert_eq!(convert_with_rate(100_000, 4_800_000, 2).unwrap(), 4_800);
        // 100 USD = 10000 分，USD→CNY 7.1234 = 712_340_000 e8。
        assert_eq!(convert_with_rate(10_000, 712_340_000, 2).unwrap(), 71_234);
        assert_eq!(convert_with_rate(0, 712_340_000, 2).unwrap(), 0);
    }

    #[test]
    fn convert_with_rate_zero_decimal_jpy_vector() {
        // 48.00 CNY = 4800 分，CNY→JPY 24.199 = 2_419_900_000 e8，JPY 0 位。
        let out = convert_with_rate(4_800, 2_419_900_000, 0).unwrap();
        assert_eq!(out, 116_200);
        assert_eq!(out % 100, 0);
        assert_eq!(convert_with_rate(0, 2_419_900_000, 0).unwrap(), 0);
    }

    #[test]
    fn convert_with_rate_half_cent_and_sign() {
        // 0.5 分 → 1 分；负数按绝对值对称 → -1 分。
        assert_eq!(convert_with_rate(1, 50_000_000, 2).unwrap(), 1);
        assert_eq!(convert_with_rate(-1, 50_000_000, 2).unwrap(), -1);
        assert_eq!(convert_with_rate(-10_000, 712_340_000, 2).unwrap(), -71_234);
        assert_eq!(
            convert_with_rate(-4_800, 2_419_900_000, 0).unwrap(),
            -116_200
        );
    }

    #[test]
    fn convert_with_rate_rejects_amount_overflow_and_i64_min() {
        assert!(amount_overflow(convert_with_rate(
            i64::MIN,
            RATE_SCALE as i64,
            2
        )));
        assert!(amount_overflow(convert_with_rate(
            i64::MAX,
            RATE_SCALE as i64,
            2
        )));
        assert!(amount_overflow(convert_with_rate(
            MAX_CONVERT_AMOUNT_CENTS + 1,
            RATE_SCALE as i64,
            2
        )));
        assert!(amount_overflow(convert_with_rate(
            -(MAX_CONVERT_AMOUNT_CENTS + 1),
            RATE_SCALE as i64,
            2
        )));
        assert_eq!(
            convert_with_rate(MAX_CONVERT_AMOUNT_CENTS, RATE_SCALE as i64, 2).unwrap(),
            MAX_CONVERT_AMOUNT_CENTS
        );
    }

    #[test]
    fn convert_with_rate_rejects_invalid_rate_and_decimals() {
        for r in [0_i64, -1, MAX_RATE_E8 + 1, i64::MAX] {
            assert!(rate_invalid(convert_with_rate(100, r, 2)));
        }
        for d in [1_i64, 3, -2, 100] {
            assert_eq!(
                convert_with_rate(100, RATE_SCALE as i64, d),
                Err(CurrencyError::DecimalsUnsupported(d))
            );
        }
    }

    #[test]
    fn convert_with_rate_max_bounds_do_not_panic() {
        // 1e13 分 × 1e12 e8 / 1e8 = 1e17，仍在 i64 内。
        let expected = 100_000_000_000_000_000_i64;
        assert_eq!(
            convert_with_rate(MAX_CONVERT_AMOUNT_CENTS, MAX_RATE_E8, 2).unwrap(),
            expected
        );
        assert_eq!(
            convert_with_rate(MAX_CONVERT_AMOUNT_CENTS, MAX_RATE_E8, 0).unwrap(),
            expected
        );
        // 跨币种比值上限（1e16）下乘积超 i64 → 错误而非 panic。
        let from = cny_per_unit_from_quote(1).unwrap();
        let to = cny_per_unit_from_e8(1).unwrap();
        let ratio = cross_ratio(from, to).unwrap();
        assert_eq!(
            ratio,
            RateRatio {
                num: 10_000_000_000_000_000,
                den: 1
            }
        );
        assert!(amount_overflow(convert_with_ratio(
            MAX_CONVERT_AMOUNT_CENTS,
            ratio,
            2
        )));
        assert!(amount_overflow(convert_with_ratio(
            MAX_CONVERT_AMOUNT_CENTS,
            ratio,
            0
        )));
    }

    #[test]
    fn convert_with_ratio_matches_rate_and_respects_direction() {
        // 100 USD → EUR：USD 7.1234 CNY，EUR 8.2000 CNY，经 CNY 合比。
        let usd = cny_per_unit_from_e8(712_340_000).unwrap();
        let eur = cny_per_unit_from_e8(820_000_000).unwrap();
        let ratio = cross_ratio(usd, eur).unwrap();
        assert_eq!(
            ratio,
            RateRatio {
                num: 35_617,
                den: 41_000
            }
        );
        assert_eq!(convert_with_ratio(10_000, ratio, 2).unwrap(), 8_687);
        assert_eq!(
            convert_between(10_000, 712_340_000, 820_000_000, 2).unwrap(),
            8_687
        );

        // 反向 EUR → USD 不得反接。
        let rev = cross_ratio(eur, usd).unwrap();
        assert_eq!(convert_with_ratio(10_000, rev, 2).unwrap(), 11_511);
        assert_eq!(
            convert_between(10_000, 820_000_000, 712_340_000, 2).unwrap(),
            11_511
        );

        // 与同方向单腿 e8 换算一致。
        assert_eq!(
            convert_with_ratio(10_000, cny_per_unit_from_e8(RATE_SCALE as i64).unwrap(), 2)
                .unwrap(),
            10_000
        );
    }

    #[test]
    fn convert_between_validates_rates_and_zero_amount() {
        assert_eq!(convert_between(0, 712_340_000, 820_000_000, 2).unwrap(), 0);
        assert_eq!(convert_between(0, 712_340_000, 820_000_000, 0).unwrap(), 0);
        for r in [0_i64, -1, MAX_RATE_E8 + 1] {
            assert!(rate_invalid(convert_between(100, r, 820_000_000, 2)));
            assert!(rate_invalid(convert_between(100, 712_340_000, r, 2)));
        }
        assert_eq!(
            convert_between(100, 712_340_000, 712_340_000, 2).unwrap(),
            100
        );
        assert_eq!(
            convert_between(4_850, 712_340_000, 712_340_000, 0).unwrap(),
            4_900
        );
    }

    #[test]
    fn convert_with_ratio_rejects_invalid_ratio_and_overflow() {
        for ratio in [
            RateRatio { num: 0, den: 1 },
            RateRatio { num: -1, den: 1 },
            RateRatio { num: 1, den: 0 },
            RateRatio { num: 1, den: -2 },
        ] {
            assert!(rate_invalid(convert_with_ratio(100, ratio, 2)));
        }
        assert!(amount_overflow(convert_with_ratio(
            100,
            RateRatio {
                num: i128::MAX,
                den: 1
            },
            2
        )));
        assert!(amount_overflow(convert_with_ratio(
            i64::MIN,
            RateRatio { num: 1, den: 1 },
            2
        )));
        assert_eq!(
            convert_with_ratio(100, RateRatio { num: 1, den: 1 }, 1),
            Err(CurrencyError::DecimalsUnsupported(1))
        );
    }

    #[test]
    fn cross_ratio_reduces_and_rejects_invalid() {
        let r = cross_ratio(
            RateRatio {
                num: 71_234,
                den: 100_000,
            },
            RateRatio {
                num: 82_000,
                den: 100_000,
            },
        )
        .unwrap();
        assert_eq!(
            r,
            RateRatio {
                num: 35_617,
                den: 41_000
            }
        );
        let r2 = cross_ratio(RateRatio { num: 6, den: 4 }, RateRatio { num: 8, den: 6 }).unwrap();
        assert_eq!(r2, RateRatio { num: 9, den: 8 });

        assert!(rate_invalid(cross_ratio(
            RateRatio { num: 0, den: 1 },
            RateRatio { num: 1, den: 1 }
        )));
        assert!(rate_invalid(cross_ratio(
            RateRatio { num: 1, den: 1 },
            RateRatio { num: -1, den: 1 }
        )));
        assert!(amount_overflow(cross_ratio(
            RateRatio {
                num: i128::MAX,
                den: 1
            },
            RateRatio { num: 1, den: 2 }
        )));
        assert!(amount_overflow(cross_ratio(
            RateRatio {
                num: 1,
                den: i128::MAX
            },
            RateRatio { num: 2, den: 1 }
        )));
    }

    #[test]
    fn cny_per_unit_helpers_validate_range() {
        assert_eq!(
            cny_per_unit_from_quote(1).unwrap(),
            RateRatio {
                num: RATE_SCALE,
                den: 1
            }
        );
        assert_eq!(
            cny_per_unit_from_quote(MAX_RATE_E8).unwrap(),
            RateRatio {
                num: RATE_SCALE,
                den: i128::from(MAX_RATE_E8)
            }
        );
        assert_eq!(
            cny_per_unit_from_e8(1).unwrap(),
            RateRatio {
                num: 1,
                den: RATE_SCALE
            }
        );
        assert_eq!(
            cny_per_unit_from_e8(MAX_RATE_E8).unwrap(),
            RateRatio {
                num: i128::from(MAX_RATE_E8),
                den: RATE_SCALE
            }
        );
        for v in [0_i64, -1, MAX_RATE_E8 + 1] {
            assert!(rate_invalid(cny_per_unit_from_quote(v)));
            assert!(rate_invalid(cny_per_unit_from_e8(v)));
        }
    }

    #[test]
    fn derive_cache_from_quote_per_cny_formula() {
        assert_eq!(
            derive_cache_from_quote_per_cny(100_000_000).unwrap(),
            100_000_000
        );
        assert_eq!(
            derive_cache_from_quote_per_cny(1_000_000_000_000).unwrap(),
            10_000
        );
        assert_eq!(
            derive_cache_from_quote_per_cny(10_000).unwrap(),
            1_000_000_000_000
        );
        assert_eq!(
            derive_cache_from_quote_per_cny(2_419_900_000).unwrap(),
            4_132_402
        );
        for q in [0_i64, -1, 1, 9_999, MAX_RATE_E8 + 1] {
            assert!(rate_invalid(derive_cache_from_quote_per_cny(q)));
        }
    }

    #[test]
    fn parse_rate_e8_decimal_contract_vectors() {
        assert_eq!(parse_rate_e8_decimal("0.00028").unwrap(), 28_000);
        assert_eq!(parse_rate_e8_decimal("24.199").unwrap(), 2_419_900_000);
        assert!(rate_invalid(parse_rate_e8_decimal("0.000000004")));
        assert_eq!(parse_rate_e8_decimal("0.000000005").unwrap(), 1);
        assert_eq!(parse_rate_e8_decimal("1.000000005").unwrap(), 100_000_001);
        assert!(rate_invalid(parse_rate_e8_decimal("10001")));
        assert_eq!(
            parse_rate_e8_decimal("1e2"),
            Err(CurrencyError::DecimalParse("1e2".to_string()))
        );
        assert_eq!(
            parse_rate_e8_decimal("-1"),
            Err(CurrencyError::DecimalParse("-1".to_string()))
        );
    }

    #[test]
    fn parse_rate_e8_decimal_format_errors() {
        for raw in [
            "",
            ".",
            "1.",
            ".5",
            "+1",
            "1e-2",
            " 1",
            "1 ",
            "1,2",
            "1.2.3",
            "abc",
            "NaN",
            "１２３",
        ] {
            assert!(
                matches!(
                    parse_rate_e8_decimal(raw),
                    Err(CurrencyError::DecimalParse(_))
                ),
                "unexpected result for {raw:?}"
            );
        }
    }

    #[test]
    fn parse_rate_e8_decimal_boundaries_and_rounding() {
        assert_eq!(parse_rate_e8_decimal("10000").unwrap(), MAX_RATE_E8);
        assert_eq!(
            parse_rate_e8_decimal("10000.00000000").unwrap(),
            MAX_RATE_E8
        );
        assert_eq!(
            parse_rate_e8_decimal("10000.000000004").unwrap(),
            MAX_RATE_E8
        );
        assert!(rate_invalid(parse_rate_e8_decimal("10000.000000005")));
        assert_eq!(parse_rate_e8_decimal("00001.5").unwrap(), 150_000_000);
        assert!(rate_invalid(parse_rate_e8_decimal("0")));
        assert!(rate_invalid(parse_rate_e8_decimal("0.0")));
        assert_eq!(parse_rate_e8_decimal("0.123456785").unwrap(), 12_345_679);
        assert_eq!(parse_rate_e8_decimal("0.1234567849").unwrap(), 12_345_678);
        assert_eq!(parse_rate_e8_decimal("0.999999999").unwrap(), 100_000_000);
        assert!(rate_invalid(parse_rate_e8_decimal(
            "999999999999999999999999999999999999999999"
        )));
    }

    #[test]
    fn iso_decimals_supported_whitelist() {
        for code in ["JPY", "KRW", "VND", "CLP", "ISK", "XAF", "XOF", "XPF"] {
            assert_eq!(iso_decimals_supported(code), Some(0), "{code}");
        }
        for code in [
            "USD", "EUR", "CNY", "GBP", "HKD", "TWD", "SGD", "AUD", "CAD", "THB", "MYR", "RUB",
        ] {
            assert_eq!(iso_decimals_supported(code), Some(2), "{code}");
        }
        for code in [
            "KWD", "BHD", "OMR", "JOD", "TND", "LYD", "IQD", "CLF", "UYW", "XXX", "XAU", "XTS", "",
            "usd", "US", "USDD", "USD ",
        ] {
            assert_eq!(iso_decimals_supported(code), None, "{code}");
        }
    }

    #[test]
    fn exact_ratio_recompute_equals_convert_between() {
        let usd = cny_per_unit_from_e8(712_340_000).unwrap();
        let eur = cny_per_unit_from_e8(820_000_000).unwrap();
        let ratio = cross_ratio(usd, eur).unwrap();
        for amount in [1_000_000_000_i64, MAX_CONVERT_AMOUNT_CENTS] {
            let exact = convert_with_ratio(amount, ratio, 2).unwrap();
            let via_between = convert_between(amount, 712_340_000, 820_000_000, 2).unwrap();
            assert_eq!(exact, via_between);
            let reverse = convert_with_ratio(amount, cross_ratio(eur, usd).unwrap(), 2).unwrap();
            assert_eq!(
                reverse,
                convert_between(amount, 820_000_000, 712_340_000, 2).unwrap()
            );
        }
    }

    #[test]
    fn snapshot_e8_usd_eur_precision_and_large_amount_bound() {
        let ratio = cross_ratio(
            cny_per_unit_from_e8(712_340_000).unwrap(),
            cny_per_unit_from_e8(820_000_000).unwrap(),
        )
        .unwrap();
        let snapshot = round_div_half_up(ratio.num * RATE_SCALE, ratio.den).unwrap();
        assert_eq!(snapshot, 86_870_732);

        let exact_small = convert_with_ratio(1_000_000_000, ratio, 2).unwrap();
        let approx_small = convert_with_rate(1_000_000_000, snapshot, 2).unwrap();
        assert_eq!(exact_small, 868_707_317);
        assert_eq!(approx_small, 868_707_320);
        let diff_small = (i128::from(exact_small) - i128::from(approx_small)).abs();
        assert_eq!(diff_small, 3);
        // e8 复算上界：diff <= |amount| * 5e-9 + 1 分（整数化比较）。
        assert!(diff_small * 1_000_000_000 <= 1_000_000_000_i128 * 5 + 1_000_000_000);

        let amount = MAX_CONVERT_AMOUNT_CENTS;
        let exact = convert_with_ratio(amount, ratio, 2).unwrap();
        let approx = convert_with_rate(amount, snapshot, 2).unwrap();
        let diff = (i128::from(exact) - i128::from(approx)).abs();
        assert!(diff > 0);
        assert!(diff * 1_000_000_000 <= i128::from(amount) * 5 + 1_000_000_000);
    }

    #[test]
    fn snapshot_e8_cny_jpy_inverse_precision_and_large_amount_bound() {
        // CNY→JPY 24.199 = 2_419_900_000 e8；JPY→CNY 精确比值 1000/24199。
        let jpy = cny_per_unit_from_quote(2_419_900_000).unwrap();
        let cny = cny_per_unit_from_e8(RATE_SCALE as i64).unwrap();
        let ratio = cross_ratio(jpy, cny).unwrap();
        assert_eq!(
            ratio,
            RateRatio {
                num: 1_000,
                den: 24_199
            }
        );

        let snapshot = round_div_half_up(ratio.num * RATE_SCALE, ratio.den).unwrap();
        assert_eq!(snapshot, 4_132_402);
        assert_eq!(
            snapshot,
            derive_cache_from_quote_per_cny(2_419_900_000).unwrap()
        );

        let exact_small = convert_with_ratio(1_000_000_000, ratio, 2).unwrap();
        let approx_small = convert_with_rate(1_000_000_000, snapshot, 2).unwrap();
        assert_eq!(exact_small, 41_324_022);
        assert_eq!(approx_small, 41_324_020);
        assert_eq!(i128::from(exact_small) - i128::from(approx_small), 2);
        assert!(
            (i128::from(exact_small) - i128::from(approx_small)).abs() * 1_000_000_000
                <= 1_000_000_000_i128 * 5 + 1_000_000_000
        );

        let amount = MAX_CONVERT_AMOUNT_CENTS;
        let exact = convert_with_ratio(amount, ratio, 2).unwrap();
        let approx = convert_with_rate(amount, snapshot, 2).unwrap();
        let diff = (i128::from(exact) - i128::from(approx)).abs();
        assert!(diff * 1_000_000_000 <= i128::from(amount) * 5 + 1_000_000_000);
    }
}
