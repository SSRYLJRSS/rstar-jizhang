//! rule-pack-v2 P7 `time` 原语：5 种解析类型、`stale` 策略与 OCR `fallback` 强制 `reject`（规范 §6.7 / ADR-0103）。
//!
//! 含 I1 N3 归一：静态校验对 OCR 规则省略 `time.fallback` 仍放行并降级为 `V2TimeFallback::None`，
//! 本模块运行期按规则 `mode == RuleMode::Ocr` 统一归一为 `V2TimeFallback::Reject`。

#![allow(dead_code)]

use crate::catalog::RuleMode;
use crate::ocr::{OcrLine, OrderedLines};
use crate::v2::budget::{Budget, ReasonCode};
use crate::v2::ir::{
    V2CompiledDefs, V2DefValue, V2OnMissing, V2StaleAction, V2StringListRef, V2TimeFallback,
    V2TimeKind, V2TimeSpec,
};
use crate::v2::value::{StepAbort, V2Record, V2RuntimeCtx, V2Value};

/// 固定 UTC+8 偏移（毫秒）。
pub(crate) const UTC_PLUS_8_MS: i64 = 8 * 3_600_000;

/// §6.7 默认详情页中文时间标签。
pub(crate) const DETAIL_TIME_LABELS: &[&str] = &[
    "支付时间",
    "交易时间",
    "付款时间",
    "创建时间",
    "下单时间",
    "转账时间",
];

/// §8.3 默认英文 OCR 时间标签。
pub(crate) const EN_TIME_LABELS: &[&str] = &["Payment Time", "Transaction Time", "Created Time"];

fn is_leap_year(year: i64) -> bool {
    (year % 4 == 0 && year % 100 != 0) || year % 400 == 0
}

fn days_in_month(year: i64, month: u32) -> u32 {
    match month {
        1 | 3 | 5 | 7 | 8 | 10 | 12 => 31,
        4 | 6 | 9 | 11 => 30,
        2 => {
            if is_leap_year(year) {
                29
            } else {
                28
            }
        }
        _ => 0,
    }
}

/// Howard Hinnant `days_from_civil`（纯整数，零浮点）。
fn days_from_civil(y: i64, m: u32, d: u32) -> i64 {
    let m_i = i64::from(m);
    let y = y - i64::from(m <= 2);
    let era = if y >= 0 { y } else { y - 399 } / 400;
    let yoe = y - era * 400;
    let doy = (153 * (if m_i > 2 { m_i - 3 } else { m_i + 9 }) + 2) / 5 + i64::from(d) - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146_097 + doe - 719_468
}

fn read_uint(chars: &[char], i: &mut usize, min: usize, max: usize) -> Option<u32> {
    let start = *i;
    while *i < chars.len() && chars[*i].is_ascii_digit() && *i - start < max {
        *i += 1;
    }
    if *i - start < min {
        return None;
    }
    let mut v = 0u32;
    for c in &chars[start..*i] {
        v = v
            .checked_mul(10)?
            .checked_add((*c as u32).checked_sub(u32::from('0'))?)?;
    }
    Some(v)
}

/// §6.7 `englishOcrTime` 全角数字归一（B6：仅归一全角数字，不改破折号/冒号/斜杠）。
fn normalize_fullwidth_digits(s: &str) -> String {
    s.chars()
        .map(|c| match c {
            '\u{FF10}'..='\u{FF19}' => {
                char::from_u32(c as u32 - 0xFF10 + u32::from(b'0')).unwrap_or(c)
            }
            _ => c,
        })
        .collect()
}

/// 按 `utc_offset_ms` 计算 UTC 毫秒对应的本地墙钟小时 `0..=23`（纯整数地板除法）。
pub(crate) fn local_hour(epoch_ms: i64, utc_offset_ms: i64) -> i64 {
    let local_ms = epoch_ms.saturating_add(utc_offset_ms);
    let hours = local_ms.div_euclid(3_600_000);
    hours.rem_euclid(24)
}

/// §6.7 `v1DateTime`：严格 `YYYY-MM-DD HH:MM:SS`（固定 UTC+8，含闰年日校验）。
pub(crate) fn parse_v1_datetime_utc8(s: &str) -> Option<i64> {
    let t = s.trim();
    let b = t.as_bytes();
    if b.len() != 19
        || b[4] != b'-'
        || b[7] != b'-'
        || b[10] != b' '
        || b[13] != b':'
        || b[16] != b':'
    {
        return None;
    }
    let parse_num = |range: std::ops::Range<usize>| -> Option<u32> {
        let slice = &b[range];
        if !slice.iter().all(u8::is_ascii_digit) {
            return None;
        }
        let mut v = 0u32;
        for &ch in slice {
            v = v.checked_mul(10)?.checked_add(u32::from(ch - b'0'))?;
        }
        Some(v)
    };
    let year = i64::from(parse_num(0..4)?);
    let month = parse_num(5..7)?;
    let day = parse_num(8..10)?;
    let hour = i64::from(parse_num(11..13)?);
    let minute = i64::from(parse_num(14..16)?);
    let second = i64::from(parse_num(17..19)?);
    if !(1900..=2100).contains(&year)
        || !(1..=12).contains(&month)
        || day == 0
        || day > days_in_month(year, month)
        || hour > 23
        || minute > 59
        || second > 59
    {
        return None;
    }
    let days = days_from_civil(year, month, day);
    let local_ms = days
        .checked_mul(86_400_000)?
        .checked_add((hour * 3600 + minute * 60 + second) * 1000)?;
    local_ms.checked_sub(UTC_PLUS_8_MS)
}

/// §6.7 `englishOcrTime`：要求日期 + 单个 ASCII 空格 + `HH:MM`（秒可选），
/// 分隔符 `-`/`/` 一致，仅归一全角数字，**拒绝前导空白/`T`/多空格/全角 `:`/`/`/`−`**，
/// 仅允许尾随空白，年份 `1900..=2100`。
pub(crate) fn parse_english_ocr_time(s: &str, utc_offset_ms: i64) -> Option<i64> {
    let normalized = normalize_fullwidth_digits(s);
    let chars: Vec<char> = normalized.chars().collect();
    if chars.first().is_some_and(|c| c.is_whitespace()) {
        return None;
    }
    let mut i = 0usize;
    let year = i64::from(read_uint(&chars, &mut i, 4, 4)?);
    if !(1900..=2100).contains(&year) {
        return None;
    }
    let sep = *chars.get(i)?;
    if sep != '-' && sep != '/' {
        return None;
    }
    i += 1;
    let month = read_uint(&chars, &mut i, 1, 2)?;
    if chars.get(i) != Some(&sep) {
        return None;
    }
    i += 1;
    let day = read_uint(&chars, &mut i, 1, 2)?;
    if !(1..=12).contains(&month) || day == 0 || day > days_in_month(year, month) {
        return None;
    }
    if chars.get(i) != Some(&' ') {
        return None;
    }
    i += 1;
    let hour = i64::from(read_uint(&chars, &mut i, 1, 2)?);
    if chars.get(i) != Some(&':') {
        return None;
    }
    i += 1;
    let minute = i64::from(read_uint(&chars, &mut i, 1, 2)?);
    let second = if chars.get(i) == Some(&':') {
        i += 1;
        i64::from(read_uint(&chars, &mut i, 1, 2)?)
    } else {
        0
    };
    if hour > 23 || minute > 59 || second > 59 {
        return None;
    }
    if !chars[i..].iter().all(|c| c.is_whitespace()) {
        return None;
    }
    let days = days_from_civil(year, month, day);
    let local_ms = days
        .checked_mul(86_400_000)?
        .checked_add((hour * 3600 + minute * 60 + second) * 1000)?;
    local_ms.checked_sub(utc_offset_ms)
}

fn resolve_labels<'a>(
    labels: Option<&'a V2StringListRef>,
    defs: &'a V2CompiledDefs,
    default: &'a [&'a str],
) -> Vec<&'a str> {
    match labels {
        Some(V2StringListRef::Inline(items)) => items.iter().map(String::as_str).collect(),
        Some(V2StringListRef::ValueRef(key)) => match defs.values.get(key) {
            Some(V2DefValue::StringArray(items)) => items.iter().map(String::as_str).collect(),
            _ => default.to_vec(),
        },
        None => default.to_vec(),
    }
}

/// 将 `time` 输入展开为 `(orig_idx, text)` 序列。
///
/// `Array<OcrLine>` 按几何阅读序 `OrderedLines::order` 输出并保留原始下标；
/// `OrderedLines` 记录直接按 `order` 解包；字符串数组保持自身顺序。
fn extract_labeled_texts_with_indices(input: &V2Value) -> Vec<(usize, String)> {
    match input {
        V2Value::Array(items) => {
            let all_ocr = !items.is_empty()
                && items.iter().all(|v| {
                    matches!(
                        v,
                        V2Value::Record(r) if matches!(r.as_ref(), V2Record::OcrLine { .. })
                    )
                });
            if all_ocr {
                if let Some(lines) = crate::v2::ocr::value_to_ocr_lines(input) {
                    let ordered = OrderedLines::new(&lines);
                    return ordered
                        .order
                        .iter()
                        .filter_map(|&i| lines.get(i).map(|l: &OcrLine| (i, l.text.clone())))
                        .collect();
                }
            }
            items
                .iter()
                .enumerate()
                .filter_map(|(i, v)| match v {
                    V2Value::String(s) => Some((i, s.clone())),
                    V2Value::Record(r) => match r.as_ref() {
                        V2Record::OcrLine { text, .. } => Some((i, text.clone())),
                        _ => None,
                    },
                    _ => None,
                })
                .collect()
        }
        V2Value::Record(r) => match r.as_ref() {
            V2Record::OrderedLines { lines, order, .. } => order
                .iter()
                .filter_map(|&raw| {
                    let i = usize::try_from(raw).ok()?;
                    match lines.get(i) {
                        Some(V2Record::OcrLine { text, .. }) => Some((i, text.clone())),
                        _ => None,
                    }
                })
                .collect(),
            _ => Vec::new(),
        },
        V2Value::String(s) => vec![(0, s.clone())],
        _ => Vec::new(),
    }
}

fn find_english_ocr_time_in_texts(
    entries: &[(usize, String)],
    labels: &[&str],
    utc_offset_ms: i64,
    budget: &mut Budget,
) -> Result<Option<(i64, Vec<usize>)>, StepAbort> {
    for (pos, (orig_idx, raw)) in entries.iter().enumerate() {
        budget.charge(1).map_err(StepAbort::Budget)?;
        let t = raw.trim();
        let t_low = t.to_ascii_lowercase();
        for label in labels {
            let label_low = label.to_ascii_lowercase();
            if t_low.starts_with(&label_low) {
                let after = t[label.len()..].trim_start_matches([':', '：', ' ', '\u{3000}', '\t']);
                if !after.is_empty() {
                    if let Some(ms) = parse_english_ocr_time(after, utc_offset_ms) {
                        return Ok(Some((ms, vec![*orig_idx])));
                    }
                } else if let Some((next_orig, next)) = entries.get(pos + 1) {
                    if let Some(ms) = parse_english_ocr_time(next.trim(), utc_offset_ms) {
                        return Ok(Some((ms, vec![*orig_idx, *next_orig])));
                    }
                }
            }
        }
    }
    Ok(None)
}

/// 逐字等价 `common::page_time_ms` 且额外采集命中 OCR 行下标（B5）。
fn parse_local_datetime_builtin(s: &str, utc_offset_ms: i64) -> Option<i64> {
    let chars: Vec<char> = s.trim().chars().collect();
    let mut i = 0usize;
    let year = i64::from(read_uint(&chars, &mut i, 4, 4)?);
    if !(1900..=2100).contains(&year) {
        return None;
    }
    let sep = *chars.get(i)?;
    i += 1;
    let (month, day) = if sep == '年' {
        let m = read_uint(&chars, &mut i, 1, 2)?;
        if chars.get(i) != Some(&'月') {
            return None;
        }
        i += 1;
        let d = read_uint(&chars, &mut i, 1, 2)?;
        if chars.get(i) != Some(&'日') {
            return None;
        }
        i += 1;
        (m, d)
    } else if sep == '-' || sep == '/' {
        let m = read_uint(&chars, &mut i, 1, 2)?;
        if chars.get(i) != Some(&sep) {
            return None;
        }
        i += 1;
        let d = read_uint(&chars, &mut i, 1, 2)?;
        (m, d)
    } else {
        return None;
    };
    if !(1..=12).contains(&month) || !(1..=31).contains(&day) {
        return None;
    }
    while matches!(chars.get(i), Some(' ' | '\u{3000}' | '\t' | 'T')) {
        i += 1;
    }
    let (mut hour, mut minute, mut second) = (0i64, 0i64, 0i64);
    if i < chars.len() {
        hour = i64::from(read_uint(&chars, &mut i, 1, 2)?);
        if chars.get(i) != Some(&':') {
            return None;
        }
        i += 1;
        minute = i64::from(read_uint(&chars, &mut i, 1, 2)?);
        if chars.get(i) == Some(&':') {
            i += 1;
            second = i64::from(read_uint(&chars, &mut i, 1, 2)?);
        }
    }
    if hour > 23 || minute > 59 || second > 59 {
        return None;
    }
    let days = days_from_civil(year, month, day);
    let local_ms = days
        .checked_mul(86_400_000)?
        .checked_add((hour * 3600 + minute * 60 + second) * 1000)?;
    local_ms.checked_sub(utc_offset_ms)
}

fn find_builtin_page_time_with_lines(
    entries: &[(usize, String)],
    labels: &[&str],
    utc_offset_ms: i64,
    budget: &mut Budget,
) -> Result<Option<(i64, Vec<usize>)>, StepAbort> {
    for (pos, (orig_idx, raw)) in entries.iter().enumerate() {
        budget.charge(1).map_err(StepAbort::Budget)?;
        let t = raw.trim();
        for label in labels {
            if let Some(after) = t.strip_prefix(label) {
                let starts_value = after.is_empty()
                    || after.starts_with([':', '：', ' ', '\u{3000}', '\t'])
                    || after.starts_with(|c: char| c.is_ascii_digit());
                if starts_value {
                    let rest = after.trim_start_matches([':', '：', ' ', '\u{3000}', '\t']);
                    if let Some(ms) = parse_local_datetime_builtin(rest, utc_offset_ms) {
                        return Ok(Some((ms, vec![*orig_idx])));
                    }
                }
            }
        }
        let bare = t.trim_end_matches([':', '：', ' ', '\u{3000}', '\t']);
        if labels.contains(&bare) {
            for (next_orig, next) in entries.iter().skip(pos + 1).map(|(o, t)| (*o, t)) {
                let n = next.trim();
                if n.is_empty() {
                    continue;
                }
                if let Some(ms) = parse_local_datetime_builtin(n, utc_offset_ms) {
                    return Ok(Some((ms, vec![*orig_idx, next_orig])));
                }
                break;
            }
        }
    }
    Ok(None)
}

/// P7 `time` 执行结果。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct TimeOutput {
    /// `None` 表示 `onMissing == "keep"`。
    pub(crate) value: Option<V2Value>,
    /// 命中的 OCR 行下标（用于诊断置信度）。
    pub(crate) participating_lines: Vec<usize>,
}

/// 执行 P7 `time` 步骤。
///
/// 关键约束（I1 N3）：当 `mode == RuleMode::Ocr` 时，无论静态包是否省略 `time.fallback`，
/// 运行期一律强制按 `V2TimeFallback::Reject` 处理（不改静态校验）。
pub(crate) fn exec_time(
    spec: &V2TimeSpec,
    input: &V2Value,
    mode: RuleMode,
    defs: &V2CompiledDefs,
    ctx: &V2RuntimeCtx,
    budget: &mut Budget,
) -> Result<TimeOutput, StepAbort> {
    budget.charge(1).map_err(StepAbort::Budget)?;
    let effective_fallback = if mode == RuleMode::Ocr {
        V2TimeFallback::Reject
    } else {
        spec.fallback
    };

    let (parsed_ms, lines): (Option<i64>, Vec<usize>) = match spec.kind {
        V2TimeKind::Now => (Some(ctx.now_ms), Vec::new()),
        V2TimeKind::EpochMs => match input {
            V2Value::Int(ms) => (Some(*ms), Vec::new()),
            V2Value::String(s) => (s.trim().parse::<i64>().ok(), Vec::new()),
            _ => (None, Vec::new()),
        },
        V2TimeKind::V1DateTime => match input {
            V2Value::String(s) => (parse_v1_datetime_utc8(s), Vec::new()),
            _ => (None, Vec::new()),
        },
        V2TimeKind::BuiltinPage => {
            let texts = extract_labeled_texts_with_indices(input);
            let labels = resolve_labels(spec.labels.as_ref(), defs, DETAIL_TIME_LABELS);
            match find_builtin_page_time_with_lines(&texts, &labels, ctx.utc_offset_ms, budget)? {
                Some((ms, ls)) => (Some(ms), ls),
                None => (None, Vec::new()),
            }
        }
        V2TimeKind::EnglishOcrTime => {
            let labels = resolve_labels(spec.labels.as_ref(), defs, EN_TIME_LABELS);
            match input {
                V2Value::String(s) => (parse_english_ocr_time(s, ctx.utc_offset_ms), Vec::new()),
                _ => {
                    let texts = extract_labeled_texts_with_indices(input);
                    match find_english_ocr_time_in_texts(
                        &texts,
                        &labels,
                        ctx.utc_offset_ms,
                        budget,
                    )? {
                        Some((ms, ls)) => (Some(ms), ls),
                        None => (None, Vec::new()),
                    }
                }
            }
        }
    };

    // §6.7 stale 判定（时间源恒为 ctx.now_ms，未来时间不过旧）
    if let Some(stale) = &spec.stale {
        let is_stale = match parsed_ms {
            Some(ms) => ctx.now_ms.saturating_sub(ms) > stale.max_age_ms,
            None => !stale.only_if_time_present,
        };
        if is_stale {
            return match stale.on_stale {
                V2StaleAction::Reject => Err(StepAbort::Reason {
                    code: ReasonCode::DetailStale,
                    text: None,
                }),
                V2StaleAction::Clear => Ok(TimeOutput {
                    value: Some(V2Value::Missing),
                    participating_lines: lines,
                }),
            };
        }
    }

    if let Some(ms) = parsed_ms {
        let hour = local_hour(ms, ctx.utc_offset_ms);
        return Ok(TimeOutput {
            value: Some(V2Value::Record(Box::new(V2Record::TimeValue {
                epoch_ms: ms,
                hour,
            }))),
            participating_lines: lines,
        });
    }

    // 缺失 / 解析失败 → 按有效 fallback 与 onMissing/required 处理
    match effective_fallback {
        V2TimeFallback::Now => Ok(TimeOutput {
            value: Some(V2Value::Record(Box::new(V2Record::TimeValue {
                epoch_ms: ctx.now_ms,
                hour: local_hour(ctx.now_ms, ctx.utc_offset_ms),
            }))),
            participating_lines: lines,
        }),
        V2TimeFallback::Reject => Err(StepAbort::Reason {
            code: ReasonCode::TimeInvalid,
            text: None,
        }),
        V2TimeFallback::None => {
            let policy = if spec.required {
                V2OnMissing::Reject
            } else {
                spec.on_missing
            };
            match policy {
                V2OnMissing::Empty => Ok(TimeOutput {
                    value: Some(V2Value::Missing),
                    participating_lines: lines,
                }),
                V2OnMissing::Keep => Ok(TimeOutput {
                    value: None,
                    participating_lines: lines,
                }),
                V2OnMissing::Reject => Err(StepAbort::Reason {
                    code: ReasonCode::TimeInvalid,
                    text: None,
                }),
            }
        }
    }
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
mod tests {
    use super::*;
    use crate::v2::ir::{V2SourceSpec, V2TimeStale};

    #[test]
    fn ocr_omitted_fallback_normalized_to_reject_i1_n3() {
        let defs = V2CompiledDefs::default();
        let ctx = V2RuntimeCtx {
            now_ms: 1_760_000_000_000,
            event_hour: Some(12),
            utc_offset_ms: UTC_PLUS_8_MS,
        };
        let mut b = Budget::new_event();
        let spec = V2TimeSpec {
            as_name: "t".into(),
            source: V2SourceSpec::OcrLines,
            kind: V2TimeKind::EnglishOcrTime,
            labels: None,
            // 模拟 I1 N3：OCR 规则省略 time.fallback 时 IR 降级默认是 None
            fallback: V2TimeFallback::None,
            stale: None,
            on_missing: V2OnMissing::Empty,
            required: false,
        };
        // OCR 模式运行期强制归一为 Reject -> TimeInvalid
        assert_eq!(
            exec_time(
                &spec,
                &V2Value::String("invalid".into()),
                RuleMode::Ocr,
                &defs,
                &ctx,
                &mut b
            )
            .unwrap_err(),
            StepAbort::Reason {
                code: ReasonCode::TimeInvalid,
                text: None
            }
        );
        // 非 OCR 模式保留 fallback: None -> Missing
        assert_eq!(
            exec_time(
                &spec,
                &V2Value::String("invalid".into()),
                RuleMode::A11y,
                &defs,
                &ctx,
                &mut b
            )
            .unwrap()
            .value,
            Some(V2Value::Missing)
        );
    }

    #[test]
    fn datetime_parsers_and_stale_policies() {
        assert!(parse_v1_datetime_utc8("2024-02-29 12:30:45").is_some());
        assert!(parse_v1_datetime_utc8("2025-02-29 12:30:45").is_none());
        assert!(parse_v1_datetime_utc8("2026-01-02 03:04").is_none());
        // B6：仅归一全角数字，仅允许尾随空白，仅单个 ASCII 空格分隔
        assert!(parse_english_ocr_time("２０２６/０１/０２ ０９:０５  ", UTC_PLUS_8_MS).is_some());
        assert!(parse_english_ocr_time("2026-01-02 09:05:30", UTC_PLUS_8_MS).is_some());
        assert!(parse_english_ocr_time(" 2026-01-02 09:05", UTC_PLUS_8_MS).is_none());
        assert!(parse_english_ocr_time("2026-01-02T09:05", UTC_PLUS_8_MS).is_none());
        assert!(parse_english_ocr_time("2026-01-02  09:05", UTC_PLUS_8_MS).is_none());
        assert!(parse_english_ocr_time("2026／01／02 09:05", UTC_PLUS_8_MS).is_none());
        assert!(parse_english_ocr_time("2026−01−02 09:05", UTC_PLUS_8_MS).is_none());
        assert!(parse_english_ocr_time("2026-01-02 09：05", UTC_PLUS_8_MS).is_none());
        assert!(parse_english_ocr_time("2026-01/02 09:05", UTC_PLUS_8_MS).is_none());
        assert!(parse_english_ocr_time("2026-01-02 09:05 trailing", UTC_PLUS_8_MS).is_none());
        assert!(parse_english_ocr_time("1899-01-02 09:05", UTC_PLUS_8_MS).is_none());

        // B5：BuiltinPage 默认 labels 与 common::page_time_ms 一致并返回 participating_lines
        let page_texts = vec![
            "标题".to_string(),
            "支付时间".to_string(),
            "2026-01-02 10:00:00".to_string(),
        ];
        let bp_spec = V2TimeSpec {
            as_name: "t".into(),
            source: V2SourceSpec::OcrLines,
            kind: V2TimeKind::BuiltinPage,
            labels: None,
            fallback: V2TimeFallback::Reject,
            stale: None,
            on_missing: V2OnMissing::Empty,
            required: false,
        };
        let mut pb = Budget::new_event();
        let bp_out = exec_time(
            &bp_spec,
            &V2Value::Array(page_texts.iter().cloned().map(V2Value::String).collect()),
            RuleMode::Ocr,
            &V2CompiledDefs::default(),
            &V2RuntimeCtx {
                now_ms: 0,
                event_hour: None,
                utc_offset_ms: UTC_PLUS_8_MS,
            },
            &mut pb,
        )
        .unwrap();
        assert_eq!(bp_out.participating_lines, vec![1, 2]);
        let expected_ms = crate::common::page_time_ms(&page_texts, UTC_PLUS_8_MS).unwrap();
        assert_eq!(
            bp_out.value,
            Some(V2Value::Record(Box::new(V2Record::TimeValue {
                epoch_ms: expected_ms,
                hour: 10
            })))
        );

        let t0 = parse_v1_datetime_utc8("2026-01-02 10:00:00").unwrap();
        assert_eq!(local_hour(t0, UTC_PLUS_8_MS), 10);

        let defs = V2CompiledDefs::default();
        let ctx = V2RuntimeCtx {
            now_ms: t0 + 2_000_000,
            event_hour: Some(10),
            utc_offset_ms: UTC_PLUS_8_MS,
        };
        let mut b = Budget::new_event();
        // 过旧 reject -> detail_stale
        let stale_rej = V2TimeSpec {
            as_name: "t".into(),
            source: V2SourceSpec::Literal,
            kind: V2TimeKind::V1DateTime,
            labels: None,
            fallback: V2TimeFallback::Now,
            stale: Some(V2TimeStale {
                max_age_ms: 1_800_000,
                on_stale: V2StaleAction::Reject,
                only_if_time_present: true,
            }),
            on_missing: V2OnMissing::Empty,
            required: false,
        };
        assert_eq!(
            exec_time(
                &stale_rej,
                &V2Value::String("2026-01-02 10:00:00".into()),
                RuleMode::A11y,
                &defs,
                &ctx,
                &mut b
            )
            .unwrap_err(),
            StepAbort::Reason {
                code: ReasonCode::DetailStale,
                text: None
            }
        );
        // 未来时间不过旧
        assert!(exec_time(
            &stale_rej,
            &V2Value::String("2026-01-02 12:00:00".into()),
            RuleMode::A11y,
            &defs,
            &ctx,
            &mut b
        )
        .unwrap()
        .value
        .is_some());
        // onStale: clear -> Missing
        let stale_clear = V2TimeSpec {
            stale: Some(V2TimeStale {
                max_age_ms: 1_800_000,
                on_stale: V2StaleAction::Clear,
                only_if_time_present: true,
            }),
            ..stale_rej.clone()
        };
        assert_eq!(
            exec_time(
                &stale_clear,
                &V2Value::String("2026-01-02 10:00:00".into()),
                RuleMode::A11y,
                &defs,
                &ctx,
                &mut b
            )
            .unwrap()
            .value,
            Some(V2Value::Missing)
        );
        // onlyIfTimePresent == false 且时间缺失 -> 按过旧处理
        let missing_stale = V2TimeSpec {
            stale: Some(V2TimeStale {
                max_age_ms: 1_800_000,
                on_stale: V2StaleAction::Reject,
                only_if_time_present: false,
            }),
            ..stale_rej
        };
        assert_eq!(
            exec_time(
                &missing_stale,
                &V2Value::String("not-a-time".into()),
                RuleMode::A11y,
                &defs,
                &ctx,
                &mut b
            )
            .unwrap_err(),
            StepAbort::Reason {
                code: ReasonCode::DetailStale,
                text: None
            }
        );
    }
}
