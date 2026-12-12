//! 金额元 → 分。
//!
//! 金额一律以 `i64` 分输出。xls 数值单元格在解析边界是 `f64`，这里先把它
//! 渲染成固定 6 位小数的十进制文本，再用整数运算取分；不做 `value * 100.0`
//! 之类的浮点算术，也不把浮点金额带出本模块。文本金额直接按十进制解析。

use crate::xxjz_import::xls_read::Cell;

/// 金额上限：1e15 分（10 万亿元），远高于记账场景，同时避免合计溢出。
pub const MAX_AMOUNT_CENTS: i64 = 1_000_000_000_000_000;

/// 与“最近整数分”的允许偏差，单位是百万分之一元（1 分 = 10_000 个）。
///
/// 10 个百万分之一元 = 0.001 分：接受 `8.459999`（差 1 个）与 BIFF 浮点
/// 尾数（如 `8.460000000000001`），拒绝 `8.4604`（差 400 个）。
const CENT_TOLERANCE_MICRO: u128 = 10;

/// 1 分对应的百万分之一元数量。
const MICRO_PER_CENT: i128 = 10_000;

/// 数值单元格最多渲染到 6 位小数；上限内不会产生超长字符串。
const MAX_YUAN: f64 = 10_000_000_000_000.0;

/// 解析金额单元格。
///
/// `allow_zero` 为假时要求金额为正（主金额）；为真时允许 0（优惠）。
/// 空单元格在 `allow_zero` 时按 0 处理，否则报错。
pub fn parse_amount_cell(cell: &Cell, allow_zero: bool, what: &str) -> Result<i64, String> {
    match cell {
        Cell::Empty => {
            if allow_zero {
                Ok(0)
            } else {
                Err(format!("{what}不能为空"))
            }
        }
        Cell::Number(value) => {
            number_to_cents(*value, allow_zero).map_err(|reason| format!("{what}: {reason}"))
        }
        Cell::Text(text) => {
            let text = text.trim();
            if text.is_empty() {
                if allow_zero {
                    Ok(0)
                } else {
                    Err(format!("{what}不能为空"))
                }
            } else {
                parse_text_cents(text, allow_zero)
                    .map_err(|reason| format!("{what}「{text}」: {reason}"))
            }
        }
    }
}

/// 容错解析金额单元格：先去掉货币符号、千分位与空白，再走严格十进制。
///
/// 只用于导入外部表格；内部运算仍用 [`parse_amount_cell`] 的严格口径。
pub fn parse_amount_cell_lenient(cell: &Cell, allow_zero: bool, what: &str) -> Result<i64, String> {
    match cell {
        Cell::Text(text) => {
            let cleaned: String = text
                .trim()
                .chars()
                .filter(|ch| {
                    !ch.is_whitespace() && !matches!(ch, ',' | '，' | '¥' | '￥' | '$' | '€' | '£')
                })
                .collect();
            let cleaned = cleaned.strip_suffix('元').unwrap_or(&cleaned);
            parse_amount_cell(&Cell::Text(cleaned.to_string()), allow_zero, what)
        }
        other => parse_amount_cell(other, allow_zero, what),
    }
}

/// 严格十进制文本 → 分：只接受数字与至多一个小数点、至多两位小数。
pub fn parse_text_cents(text: &str, allow_zero: bool) -> Result<i64, String> {
    let text = text.trim();
    if text.is_empty() {
        return if allow_zero {
            Ok(0)
        } else {
            Err("不能为空".to_string())
        };
    }
    if text.starts_with('-') {
        return Err("不能为负数".to_string());
    }
    if text.starts_with('+') {
        return Err("不接受正号".to_string());
    }
    if text.ends_with('.') {
        return Err("小数点后缺少数字".to_string());
    }
    let (int_str, frac_str) = match text.split_once('.') {
        Some((int_part, frac_part)) => (int_part, frac_part),
        None => (text, ""),
    };
    if frac_str.len() > 2 {
        return Err("最多两位小数".to_string());
    }
    if !int_str.bytes().all(|b| b.is_ascii_digit()) || !frac_str.bytes().all(|b| b.is_ascii_digit())
    {
        return Err("只能包含数字和一个小数点".to_string());
    }
    if int_str.is_empty() && frac_str.is_empty() {
        return Err("不是有效金额".to_string());
    }
    let int_part: i128 = if int_str.is_empty() {
        0
    } else {
        int_str.parse().map_err(|_| "金额超出上限".to_string())?
    };
    let frac_part: i128 = match frac_str.len() {
        0 => 0,
        1 => frac_str
            .parse::<i128>()
            .map_err(|_| "金额超出上限".to_string())?
            .checked_mul(10)
            .ok_or_else(|| "金额超出上限".to_string())?,
        2 => frac_str
            .parse::<i128>()
            .map_err(|_| "金额超出上限".to_string())?,
        _ => return Err("最多两位小数".to_string()),
    };
    let cents = int_part
        .checked_mul(100)
        .and_then(|n| n.checked_add(frac_part))
        .ok_or_else(|| "金额超出上限".to_string())?;
    if cents == 0 && !allow_zero {
        return Err("必须为正数".to_string());
    }
    if cents > i128::from(MAX_AMOUNT_CENTS) {
        return Err("金额超出上限".to_string());
    }
    Ok(cents as i64)
}

fn number_to_cents(value: f64, allow_zero: bool) -> Result<i64, String> {
    if !value.is_finite() {
        return Err("不是有限数值".to_string());
    }
    if value < 0.0 {
        return Err("不能为负数".to_string());
    }
    if value == 0.0 && !allow_zero {
        return Err("必须为正数".to_string());
    }
    if value > MAX_YUAN {
        return Err("金额超出上限".to_string());
    }
    let text = format!("{value:.6}");
    fixed6_yuan_to_cents(&text, allow_zero)
}

/// 解析恰好 6 位小数的元文本；四舍五入到分，并校验偏差不超过容差。
fn fixed6_yuan_to_cents(text: &str, allow_zero: bool) -> Result<i64, String> {
    let (int_str, frac_str) = text
        .split_once('.')
        .ok_or_else(|| "内部金额格式错误".to_string())?;
    if frac_str.len() != 6 {
        return Err("内部金额格式错误".to_string());
    }
    let mut micro: i128 = 0;
    for byte in int_str.bytes().chain(frac_str.bytes()) {
        if !byte.is_ascii_digit() {
            return Err("内部金额格式错误".to_string());
        }
        let digit = i128::from(byte - b'0');
        micro = micro
            .checked_mul(10)
            .and_then(|n| n.checked_add(digit))
            .ok_or_else(|| "金额超出上限".to_string())?;
    }
    let cents = (micro + MICRO_PER_CENT / 2) / MICRO_PER_CENT;
    let diff = micro - cents * MICRO_PER_CENT;
    if diff.unsigned_abs() > CENT_TOLERANCE_MICRO {
        return Err(format!(
            "超过两位小数（与分相差 {} 个百万分之一元）",
            diff.unsigned_abs()
        ));
    }
    if cents == 0 && !allow_zero {
        return Err("必须为正数".to_string());
    }
    if cents > i128::from(MAX_AMOUNT_CENTS) {
        return Err("金额超出上限".to_string());
    }
    Ok(cents as i64)
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]

    use super::*;

    fn text(value: &str) -> Cell {
        Cell::Text(value.to_string())
    }

    #[test]
    fn rounds_numeric_yuan_to_cents_without_float_arithmetic() {
        assert_eq!(
            parse_amount_cell(&Cell::Number(8.46), false, "金额").unwrap(),
            846
        );
        assert_eq!(
            parse_amount_cell(&Cell::Number(8.459999), false, "金额").unwrap(),
            846
        );
        // BIFF 浮点尾数：比 8.46 高一个 ULP，仍应还原为 846 分。
        let one_ulp_high = f64::from_bits(8.46f64.to_bits() + 1);
        assert_eq!(
            parse_amount_cell(&Cell::Number(one_ulp_high), false, "金额").unwrap(),
            846
        );
        assert_eq!(
            parse_amount_cell(&Cell::Number(0.01), false, "金额").unwrap(),
            1
        );
        assert!(parse_amount_cell(&Cell::Number(8.4604), false, "金额").is_err());
        assert!(parse_amount_cell(&Cell::Number(0.0004), false, "金额").is_err());
        assert!(parse_amount_cell(&Cell::Number(0.0), false, "金额").is_err());
        assert!(parse_amount_cell(&Cell::Number(-1.0), false, "金额").is_err());
        assert!(parse_amount_cell(&Cell::Number(f64::NAN), false, "金额").is_err());
    }

    #[test]
    fn parses_text_amounts_strictly() {
        assert_eq!(
            parse_amount_cell(&text("8.46"), false, "金额").unwrap(),
            846
        );
        assert_eq!(
            parse_amount_cell(&text(" 8.4 "), false, "金额").unwrap(),
            840
        );
        assert_eq!(parse_amount_cell(&text(".50"), false, "金额").unwrap(), 50);
        assert!(parse_amount_cell(&text("8.459"), false, "金额").is_err());
        assert!(parse_amount_cell(&text("3."), false, "金额").is_err());
        assert!(parse_amount_cell(&text("-1"), false, "金额").is_err());
        assert!(parse_amount_cell(&text("+1"), false, "金额").is_err());
        assert!(parse_amount_cell(&text("1,000"), false, "金额").is_err());
        assert!(parse_amount_cell(&text("8.46元"), false, "金额").is_err());
        assert!(parse_amount_cell(&text("0"), false, "金额").is_err());
        assert_eq!(parse_amount_cell(&Cell::Empty, true, "优惠").unwrap(), 0);
        assert_eq!(parse_amount_cell(&text("0"), true, "优惠").unwrap(), 0);
    }

    #[test]
    fn lenient_amount_accepts_currency_symbols_and_thousands() {
        assert_eq!(
            parse_amount_cell_lenient(&text("¥1,234.56"), false, "金额").unwrap(),
            123_456
        );
        assert_eq!(
            parse_amount_cell_lenient(&text("￥ 8.46 元"), false, "金额").unwrap(),
            846
        );
        assert_eq!(
            parse_amount_cell_lenient(&text("1，000"), false, "金额").unwrap(),
            100_000
        );
        assert_eq!(
            parse_amount_cell_lenient(&Cell::Number(8.46), false, "金额").unwrap(),
            846
        );
        assert!(parse_amount_cell_lenient(&text("¥"), false, "金额").is_err());
        assert!(parse_amount_cell_lenient(&text("-1.00"), false, "金额").is_err());
    }
}
