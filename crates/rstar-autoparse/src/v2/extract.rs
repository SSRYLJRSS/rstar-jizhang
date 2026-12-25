//! rule-pack-v2 P4 `extract` 原语：全部 21 个 `kind`（含 `standaloneAmount`，ADR-0103）与 `onMultiple` 归约（规范 §6.4 / §8.3）。

#![allow(dead_code)]

use std::collections::BTreeMap;

use crate::ocr::OcrParseError;
use crate::v2::budget::{Budget, BudgetScope, ReasonCode};
use crate::v2::ir::{
    V2CategoryHour, V2CompiledDefs, V2DefValue, V2ExtractKind, V2ExtractSpec, V2IndexOrVar,
    V2OcrPairSpec, V2OcrValueLines, V2OnMissing, V2OnMultiple, V2StringListRef, V2When,
};
use crate::v2::kernels::{self, BuiltinMoneyParams, SignKind, UnionpayState};
use crate::v2::select::find_label_occurrence;
use crate::v2::transform::apply_trim;
use crate::v2::value::{
    check_scalar_len, resolve_path, StepAbort, V2Record, V2RuntimeCtx, V2Value,
};

/// §8.3 冻结 `STANDALONE_AMOUNT_CONTEXT_ANCHORS`（23 项）。
pub(crate) const STANDALONE_AMOUNT_CONTEXT_ANCHORS: &[&str] = &[
    "账单详情",
    "商家转账",
    "支付时间",
    "交易时间",
    "付款时间",
    "下单时间",
    "转账时间",
    "付款方式",
    "支付方式",
    "收款方式",
    "商品说明",
    "当前状态",
    "商户名称",
    "商户全称",
    "付款商家",
    "收款方",
    "转账金额",
    "交易单号",
    "交易订单号",
    "商户单号",
    "付款单号",
    "订单编号",
    "付款备注",
];

/// §8.1 冻结 `NON_CURRENCY_LABELS`（47 项，用于 `build_generic_excluded`）。
pub(crate) const NON_CURRENCY_LABELS: &[&str] = &[
    "商户全称",
    "商户名称",
    "商户",
    "付款商家",
    "付款备注",
    "备注",
    "说明",
    "交易说明",
    "商品",
    "商品名称",
    "商品说明",
    "收款方",
    "付款方",
    "收款人",
    "付款人",
    "对方账号",
    "对方",
    "支付方式",
    "付款方式",
    "收款方式",
    "账户",
    "交易时间",
    "支付时间",
    "付款时间",
    "创建时间",
    "下单时间",
    "转账时间",
    "交易单号",
    "交易订单号",
    "商户单号",
    "付款单号",
    "订单编号",
    "Merchant",
    "Remark",
    "Note",
    "Memo",
    "Description",
    "Payee",
    "Payer",
    "Payment Method",
    "Transaction No.",
    "Transaction No",
    "Transaction ID",
    "Order Number",
    "Payment Time",
    "Transaction Time",
    "Created Time",
];

/// §6.4 `extract.onMultiple` 归约。
pub(crate) fn reduce_multiple<T: Eq>(
    items: Vec<T>,
    mode: V2OnMultiple,
) -> Result<Option<T>, ReasonCode> {
    if items.is_empty() {
        return Ok(None);
    }
    match mode {
        V2OnMultiple::First => Ok(items.into_iter().next()),
        V2OnMultiple::Last => Ok(items.into_iter().last()),
        V2OnMultiple::AllSame => {
            let mut it = items.into_iter();
            let Some(first) = it.next() else {
                return Ok(None);
            };
            if it.all(|x| x == first) {
                Ok(Some(first))
            } else {
                Err(ReasonCode::ExtractAmbiguous)
            }
        }
        V2OnMultiple::Reject => {
            if items.len() == 1 {
                Ok(items.into_iter().next())
            } else {
                Err(ReasonCode::ExtractAmbiguous)
            }
        }
    }
}

/// P4 `extract` 执行结果。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct ExtractOutput {
    /// `None` 表示 `onMissing == "keep"`。
    pub(crate) value: Option<V2Value>,
    /// 命中的 OCR 行下标（参与诊断 `minConfPermille`）。
    pub(crate) participating_lines: Vec<usize>,
    /// 伴随 OCR 待聚合错误（如 `standaloneAmount` 0 命中记 `(NoAmount, AmountInvalid)`，
    /// 即使 `required == false` 绑为 `Missing` 仍写入待聚合槽位）。
    pub(crate) ocr_slot: Option<(OcrParseError, ReasonCode)>,
}

fn check_str_out(s: String) -> Result<V2Value, StepAbort> {
    check_scalar_len(&s).map_err(|code| StepAbort::Reason { code, text: None })?;
    Ok(V2Value::String(s))
}

fn resolve_str_list<'a>(r: &'a V2StringListRef, defs: &'a V2CompiledDefs) -> Vec<&'a str> {
    match r {
        V2StringListRef::Inline(items) => items.iter().map(String::as_str).collect(),
        V2StringListRef::ValueRef(key) => match defs.values.get(key) {
            Some(V2DefValue::StringArray(items)) => items.iter().map(String::as_str).collect(),
            _ => Vec::new(),
        },
    }
}

fn resolve_index_opt(
    iv: &V2IndexOrVar,
    frame: &BTreeMap<String, V2Value>,
    ctx: &V2RuntimeCtx,
) -> Option<i64> {
    match iv {
        V2IndexOrVar::Lit(n) => Some(*n),
        V2IndexOrVar::Var(p) => match resolve_path(frame, ctx, p) {
            V2Value::Int(n) => Some(n),
            _ => None,
        },
    }
}

fn collect_strings(input: &V2Value) -> Vec<String> {
    match input {
        V2Value::Array(items) => items
            .iter()
            .filter_map(|v| match v {
                V2Value::String(s) => Some(s.clone()),
                V2Value::Record(r) => match r.as_ref() {
                    V2Record::OcrLine { text, .. } => Some(text.clone()),
                    _ => None,
                },
                _ => None,
            })
            .collect(),
        V2Value::String(s) => vec![s.clone()],
        _ => Vec::new(),
    }
}

// ---------------------------------------------------------------------------
// 自包含 OCR 几何与独立金额行辅助（I4 可直接复用到 ocr.rs 暴露核）
// ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
struct GeoLine {
    text: String,
    left: i64,
    top: i64,
    right: i64,
    bottom: i64,
}

#[derive(Debug, Clone)]
struct GeoOrdered {
    lines: Vec<GeoLine>,
    rows: Vec<Vec<usize>>,
    row_of: Vec<usize>,
    order: Vec<usize>,
}

fn geo_height(l: &GeoLine) -> i64 {
    (l.bottom - l.top).max(1)
}

fn geo_same_row(a: &GeoLine, b: &GeoLine) -> bool {
    let min_h = geo_height(a).min(geo_height(b));
    let overlap = a.bottom.min(b.bottom) - a.top.max(b.top);
    let center_diff = ((a.top + a.bottom) - (b.top + b.bottom)).abs() / 2;
    overlap.saturating_mul(2) >= min_h || center_diff <= min_h
}

fn geo_x_overlap(a: &GeoLine, b: &GeoLine) -> i64 {
    a.right.min(b.right) - a.left.max(b.left)
}

impl GeoOrdered {
    fn from_lines(lines: Vec<GeoLine>) -> Self {
        let n = lines.len();
        let mut by_y: Vec<usize> = (0..n).collect();
        by_y.sort_by_key(|&i| (lines[i].top, lines[i].bottom, lines[i].left, i));
        let mut rows: Vec<Vec<usize>> = Vec::new();
        for idx in by_y {
            let mut placed = false;
            for row in &mut rows {
                if row.iter().any(|&r| geo_same_row(&lines[r], &lines[idx])) {
                    row.push(idx);
                    placed = true;
                    break;
                }
            }
            if !placed {
                rows.push(vec![idx]);
            }
        }
        rows.sort_by_key(|row| {
            row.iter()
                .map(|&i| (lines[i].top, lines[i].bottom, lines[i].left, i))
                .min()
        });
        for row in &mut rows {
            row.sort_by_key(|&i| (lines[i].left, lines[i].top, i));
        }
        let mut row_of = vec![0usize; n];
        let mut order = Vec::with_capacity(n);
        for (r, row) in rows.iter().enumerate() {
            for &i in row {
                row_of[i] = r;
                order.push(i);
            }
        }
        Self {
            lines,
            rows,
            row_of,
            order,
        }
    }

    fn from_value(val: &V2Value) -> Option<Self> {
        match val {
            V2Value::Record(r) => match r.as_ref() {
                V2Record::OrderedLines {
                    lines,
                    rows,
                    order,
                    row_of,
                } => {
                    let g_lines: Vec<GeoLine> = lines
                        .iter()
                        .filter_map(|lr| match lr {
                            V2Record::OcrLine {
                                text,
                                left,
                                top,
                                right,
                                bottom,
                                ..
                            } => Some(GeoLine {
                                text: text.clone(),
                                left: *left,
                                top: *top,
                                right: *right,
                                bottom: *bottom,
                            }),
                            _ => None,
                        })
                        .collect();
                    let g_rows: Vec<Vec<usize>> = rows
                        .iter()
                        .map(|r| r.iter().filter_map(|&x| usize::try_from(x).ok()).collect())
                        .collect();
                    let g_order: Vec<usize> = order
                        .iter()
                        .filter_map(|&x| usize::try_from(x).ok())
                        .collect();
                    let g_row_of: Vec<usize> = row_of
                        .iter()
                        .filter_map(|&x| usize::try_from(x).ok())
                        .collect();
                    Some(Self {
                        lines: g_lines,
                        rows: g_rows,
                        row_of: g_row_of,
                        order: g_order,
                    })
                }
                _ => None,
            },
            V2Value::Array(items) => {
                let g_lines: Vec<GeoLine> = items
                    .iter()
                    .filter_map(|v| match v {
                        V2Value::Record(r) => match r.as_ref() {
                            V2Record::OcrLine {
                                text,
                                left,
                                top,
                                right,
                                bottom,
                                ..
                            } => Some(GeoLine {
                                text: text.clone(),
                                left: *left,
                                top: *top,
                                right: *right,
                                bottom: *bottom,
                            }),
                            _ => None,
                        },
                        _ => None,
                    })
                    .collect();
                Some(Self::from_lines(g_lines))
            }
            _ => None,
        }
    }

    fn same_row_right_text(&self, label_idx: usize) -> Option<(String, Vec<usize>)> {
        let label = self.lines.get(label_idx)?;
        let lh = geo_height(label);
        let row_idx = *self.row_of.get(label_idx)?;
        let row = self.rows.get(row_idx)?;
        let mut right: Vec<usize> = row
            .iter()
            .copied()
            .filter(|&o| {
                o != label_idx
                    && !self.lines[o].text.trim().is_empty()
                    && self.lines[o].left >= label.right - lh
            })
            .collect();
        if right.is_empty() {
            return None;
        }
        right.sort_by_key(|&o| (self.lines[o].left, o));
        let text = right
            .iter()
            .map(|&o| self.lines[o].text.trim())
            .collect::<Vec<_>>()
            .join(" ");
        Some((text, right))
    }

    fn next_line_below(&self, label_idx: usize) -> Option<(String, Vec<usize>)> {
        let label = self.lines.get(label_idx)?;
        let lh = geo_height(label);
        let label_w = (label.right - label.left).max(1);
        let label_row = *self.row_of.get(label_idx)?;
        for row in self.rows.iter().skip(label_row + 1) {
            let row_top = row.iter().map(|&i| self.lines[i].top).min().unwrap_or(0);
            if row_top < label.top + lh / 2 {
                continue;
            }
            let mut best: Option<(i64, usize)> = None;
            for &ci in row {
                let cand = &self.lines[ci];
                if cand.text.trim().is_empty() {
                    continue;
                }
                let cand_w = (cand.right - cand.left).max(1);
                let overlap = geo_x_overlap(label, cand);
                let center_diff = ((cand.left + cand.right) - (label.left + label.right)).abs();
                let degenerate = label.left == 0 && label.right == 0;
                if degenerate || overlap > 0 || center_diff <= (label_w + cand_w).max(lh * 3) {
                    let score = (-overlap).min(center_diff);
                    if best.is_none_or(|(bs, _)| score < bs) {
                        best = Some((score, ci));
                    }
                }
            }
            if let Some((_, ci)) = best {
                return Some((self.lines[ci].text.trim().to_string(), vec![ci]));
            }
        }
        None
    }
}

fn normalize_fullwidth_ascii(input: &str) -> String {
    input
        .chars()
        .map(|c| match c {
            '\u{FF10}'..='\u{FF19}' => {
                char::from_u32(c as u32 - 0xFF10 + u32::from(b'0')).unwrap_or(c)
            }
            '\u{FF0E}' => '.',
            '\u{FF0C}' => ',',
            '\u{FF0B}' => '+',
            '\u{FF0D}' | '−' | '—' | '–' => '-',
            '\u{FF1A}' => ':',
            '\u{FF05}' => '%',
            _ => c,
        })
        .collect()
}

fn is_standalone_symbol(c: char) -> bool {
    matches!(
        c,
        '¥' | '￥' | '$' | '€' | '£' | '₩' | '฿' | '₹' | '₽' | '₺'
    )
}

/// 无记账版 `ocrSignedAmount` 内部辅助（供 `standaloneAmount` 避免重复记账，B7）。
fn ocr_signed_amount_raw(text: &str) -> Option<(i64, SignKind)> {
    let normalized = normalize_fullwidth_ascii(text);
    let mut saw_plus = false;
    let mut saw_minus = false;
    let mut runs: Vec<String> = Vec::new();
    let mut cur = String::new();
    let mut started = false;
    for ch in normalized.chars() {
        if ch.is_ascii_digit() || ch == '.' || ch == ',' {
            started = true;
            cur.push(ch);
        } else {
            if ch == '+' {
                saw_plus = true;
            } else if ch == '-' {
                saw_minus = true;
            }
            if started && !cur.is_empty() {
                runs.push(std::mem::take(&mut cur));
                started = false;
            }
        }
    }
    if !cur.is_empty() {
        runs.push(cur);
    }
    if saw_plus && saw_minus {
        return None;
    }
    let sign = if saw_plus {
        SignKind::Plus
    } else if saw_minus {
        SignKind::Minus
    } else {
        SignKind::None
    };
    if runs.len() != 1 {
        return None;
    }
    let cleaned: String = runs
        .into_iter()
        .next()?
        .chars()
        .filter(|c| *c != ',')
        .collect();
    if cleaned.is_empty() || cleaned == "." {
        return None;
    }
    let (int_part, frac_part) = match cleaned.split_once('.') {
        Some((i, f)) => {
            if f.contains('.') {
                return None;
            }
            (i, f)
        }
        None => (cleaned.as_str(), ""),
    };
    if (int_part.is_empty() || !int_part.bytes().all(|b| b.is_ascii_digit()))
        && !(int_part.is_empty() && !frac_part.is_empty())
    {
        return None;
    }
    if (int_part.is_empty() && frac_part.is_empty())
        || !frac_part.bytes().all(|b| b.is_ascii_digit())
    {
        return None;
    }
    let yuan: i64 = if int_part.is_empty() {
        0
    } else {
        int_part.parse::<i64>().ok()?
    };
    let mut chars = frac_part.chars();
    let d1 = i64::from(chars.next().and_then(|c| c.to_digit(10)).unwrap_or(0));
    let d2 = i64::from(chars.next().and_then(|c| c.to_digit(10)).unwrap_or(0));
    let d3 = i64::from(chars.next().and_then(|c| c.to_digit(10)).unwrap_or(0));
    let mut cents = d1 * 10 + d2;
    if d3 >= 5 {
        cents += 1;
    }
    let total = yuan.checked_mul(100)?.checked_add(cents)?;
    (total > 0).then_some((total, sign))
}

/// §8.3 `extract_standalone_amount` 自包含无记账实现（预算由调用方按冻结公式统一记账，B7）。
fn extract_standalone_amount_raw(text: &str) -> Option<(i64, SignKind)> {
    let normalized = normalize_fullwidth_ascii(text);
    let mut s = normalized.trim();
    if s.is_empty() {
        return None;
    }
    let mut has_sign = false;
    let mut saw_symbol = false;
    loop {
        s = s.trim_start();
        if !has_sign {
            if let Some(rest) = s.strip_prefix('-') {
                has_sign = true;
                s = rest;
                continue;
            }
            if let Some(rest) = s.strip_prefix('+') {
                has_sign = true;
                s = rest;
                continue;
            }
        }
        if !saw_symbol {
            if let Some(first) = s.chars().next() {
                if is_standalone_symbol(first) {
                    saw_symbol = true;
                    s = &s[first.len_utf8()..];
                    continue;
                }
            }
        }
        break;
    }
    let mut body = s.trim_end();
    if let Some(rest) = body.strip_suffix('元') {
        body = rest.trim_end();
    } else if !saw_symbol {
        if let Some(last) = body.chars().last() {
            if is_standalone_symbol(last) {
                body = &body[..body.len() - last.len_utf8()];
                body = body.trim_end();
            }
        }
    }
    let body = body.trim();
    let (int_part, frac_part) = body.split_once('.')?;
    if int_part.is_empty()
        || frac_part.chars().count() != 2
        || !frac_part.bytes().all(|b| b.is_ascii_digit())
    {
        return None;
    }
    if int_part.contains(',') {
        let mut groups = int_part.split(',');
        let first = groups.next()?;
        if first.is_empty() || first.len() > 3 || !first.bytes().all(|b| b.is_ascii_digit()) {
            return None;
        }
        for group in groups {
            if group.len() != 3 || !group.bytes().all(|b| b.is_ascii_digit()) {
                return None;
            }
        }
    } else if !int_part.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    ocr_signed_amount_raw(&normalized)
}

fn build_generic_excluded(ordered: &GeoOrdered) -> Vec<bool> {
    let n = ordered.lines.len();
    let mut excluded = vec![false; n];
    for label in NON_CURRENCY_LABELS {
        let ci = label.is_ascii();
        for &idx in &ordered.order {
            if idx >= n || excluded[idx] {
                continue;
            }
            let Some(occurrence) = find_label_occurrence(&ordered.lines[idx].text, label, ci)
            else {
                continue;
            };
            excluded[idx] = true;
            if occurrence.is_none() {
                if let Some((_, lines)) = ordered.same_row_right_text(idx) {
                    for l in lines {
                        if l < n {
                            excluded[l] = true;
                        }
                    }
                } else if let Some((_, lines)) = ordered.next_line_below(idx) {
                    for l in lines {
                        if l < n {
                            excluded[l] = true;
                        }
                    }
                }
            }
        }
    }
    excluded
}

/// B7：按 plan §6.1 冻结公式记账 `excludePairs` 扫描行数（每个 `labelLine` 与 `valueLines` 元素计 1）。
/// `build_generic_excluded` 属引擎固定前置排除集合，不列入 §6.1 `standaloneAmount` 规则级公式。
fn apply_exclude_pairs(
    excluded: &mut [bool],
    pairs: &[V2OcrPairSpec],
    frame: &BTreeMap<String, V2Value>,
    ctx: &V2RuntimeCtx,
    budget: &mut Budget,
) -> Result<(), BudgetScope> {
    let n = excluded.len();
    for pair in pairs {
        if let Some(lbl) = resolve_index_opt(&pair.label_line, frame, ctx) {
            budget.charge(1)?;
            if let Ok(idx) = usize::try_from(lbl) {
                if idx < n {
                    excluded[idx] = true;
                }
            }
        }
        match &pair.value_lines {
            V2OcrValueLines::Indices(indices) => {
                for &vi in indices {
                    budget.charge(1)?;
                    if let Ok(idx) = usize::try_from(vi) {
                        if idx < n {
                            excluded[idx] = true;
                        }
                    }
                }
            }
            V2OcrValueLines::Var(path) => match resolve_path(frame, ctx, path) {
                V2Value::Int(vi) => {
                    budget.charge(1)?;
                    if let Ok(idx) = usize::try_from(vi) {
                        if idx < n {
                            excluded[idx] = true;
                        }
                    }
                }
                V2Value::Array(arr) => {
                    for item in arr {
                        budget.charge(1)?;
                        if let V2Value::Int(vi) = item {
                            if let Ok(idx) = usize::try_from(vi) {
                                if idx < n {
                                    excluded[idx] = true;
                                }
                            }
                        }
                    }
                }
                _ => {}
            },
        }
    }
    Ok(())
}

/// §8.3 `has_standalone_amount_context` 逐字实现：
/// 遍历**全部 `ordered.lines`（含被排除行）**，大小写敏感 `line.text.contains(anchor)` 短路返回。
/// 预算记账严格等于实际检查行数（`anchors.is_empty()` 时检查 0 行）。
fn has_standalone_amount_context(
    ordered: &GeoOrdered,
    anchors: &[&str],
    budget: &mut Budget,
) -> Result<bool, BudgetScope> {
    if anchors.is_empty() {
        return Ok(false);
    }
    for line in &ordered.lines {
        budget.charge(1)?;
        if anchors.iter().any(|a| line.text.contains(a)) {
            return Ok(true);
        }
    }
    Ok(false)
}

/// §8.3 `extend_continuation` 自包含实现（`maxLines = 1..=8`）。
pub(crate) fn extend_continuation_lines(
    ordered_val: &V2Value,
    last_idx_i64: i64,
    terminal: Option<&V2When>,
    max_lines: usize,
    budget: &mut Budget,
    mut eval_terminal: impl FnMut(&V2When, &str, &mut Budget) -> Result<bool, BudgetScope>,
) -> Result<Option<(String, Vec<usize>)>, BudgetScope> {
    let Some(ordered) = GeoOrdered::from_value(ordered_val) else {
        return Ok(None);
    };
    let Ok(last_idx) = usize::try_from(last_idx_i64) else {
        return Ok(None);
    };
    let Some(last_line) = ordered.lines.get(last_idx) else {
        return Ok(None);
    };
    let lh = geo_height(last_line);
    let last_row = *ordered.row_of.get(last_idx).unwrap_or(&0);
    let Some(pos) = ordered.order.iter().position(|&i| i == last_idx) else {
        return Ok(None);
    };
    let cap = max_lines.clamp(1, 8);
    let mut out = last_line.text.trim().to_string();
    let mut used_lines = vec![last_idx];
    let mut count = 1usize;

    for &next_idx in ordered.order.iter().skip(pos + 1) {
        if ordered.row_of.get(next_idx).copied().unwrap_or(0) <= last_row {
            continue;
        }
        if count >= cap {
            break;
        }
        budget.charge(1)?;
        let next = &ordered.lines[next_idx];
        let trimmed = normalize_fullwidth_ascii(next.text.trim());
        if let Some(term) = terminal {
            if eval_terminal(term, &next.text, budget)? {
                break;
            }
        } else if trimmed.is_empty()
            || !trimmed
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || c.is_whitespace() || c == '-')
        {
            break;
        }
        if next.top < last_line.bottom - lh
            || next.top > last_line.bottom + lh * 3
            || (geo_x_overlap(last_line, next) <= 0
                && (next.left + next.right - last_line.left - last_line.right).abs()
                    > (last_line.right - last_line.left).max(lh * 3))
        {
            break;
        }
        if terminal.is_some() {
            out.push(' ');
            out.push_str(&trimmed);
        } else {
            out.push_str(&trimmed);
        }
        used_lines.push(next_idx);
        count += 1;
    }
    Ok(Some((out, used_lines)))
}

fn scan_ints(
    s: &str,
    min: Option<i64>,
    max: Option<i64>,
    ex_min: Option<i64>,
    ex_max: Option<i64>,
) -> Vec<i64> {
    let mut out = Vec::new();
    let bytes = s.as_bytes();
    let mut i = 0usize;
    while i < bytes.len() {
        let neg = bytes[i] == b'-' && i + 1 < bytes.len() && bytes[i + 1].is_ascii_digit();
        if neg || bytes[i].is_ascii_digit() {
            let start = i;
            if neg {
                i += 1;
            }
            while i < bytes.len() && bytes[i].is_ascii_digit() {
                i += 1;
            }
            if let Ok(v) = s[start..i].parse::<i64>() {
                let ok_min = min.is_none_or(|m| v >= m);
                let ok_max = max.is_none_or(|m| v <= m);
                let ok_ex_min = ex_min.is_none_or(|m| v > m);
                let ok_ex_max = ex_max.is_none_or(|m| v < m);
                if ok_min && ok_max && ok_ex_min && ok_ex_max {
                    out.push(v);
                }
            }
        } else {
            i += 1;
        }
    }
    out
}

fn scan_digits(s: &str, min_len: Option<i64>, max_len: Option<i64>) -> Vec<String> {
    let mut out = Vec::new();
    let bytes = s.as_bytes();
    let mut i = 0usize;
    while i < bytes.len() {
        if bytes[i].is_ascii_digit() {
            let start = i;
            while i < bytes.len() && bytes[i].is_ascii_digit() {
                i += 1;
            }
            let len = i64::try_from(i - start).unwrap_or(i64::MAX);
            if min_len.is_none_or(|m| len >= m) && max_len.is_none_or(|m| len <= m) {
                out.push(s[start..i].to_string());
            }
        } else {
            i += 1;
        }
    }
    out
}

fn scan_between(
    s: &str,
    starts_after: Option<&str>,
    ends_before: Option<&str>,
    trim: crate::v2::ir::V2TrimMode,
) -> Vec<String> {
    let mut out = Vec::new();
    let mut pos = 0usize;
    while pos <= s.len() {
        let content_start = match starts_after {
            Some(sa) if !sa.is_empty() => {
                let Some(rel) = s[pos..].find(sa) else {
                    break;
                };
                pos + rel + sa.len()
            }
            _ => pos,
        };
        let (piece, next_pos) = match ends_before {
            Some(eb) if !eb.is_empty() => {
                let Some(rel) = s[content_start..].find(eb) else {
                    break;
                };
                (
                    &s[content_start..content_start + rel],
                    content_start + rel + eb.len(),
                )
            }
            _ => (&s[content_start..], s.len() + 1),
        };
        let trimmed = apply_trim(piece, trim).to_string();
        if !trimmed.is_empty() {
            out.push(trimmed);
        }
        if starts_after.is_none_or(str::is_empty) && ends_before.is_none_or(str::is_empty) {
            break;
        }
        pos = next_pos;
    }
    out
}

fn handle_missing(spec: &V2ExtractSpec) -> Result<ExtractOutput, StepAbort> {
    let policy = if spec.required {
        V2OnMissing::Reject
    } else {
        spec.on_missing
    };
    match policy {
        V2OnMissing::Empty => Ok(ExtractOutput {
            value: Some(V2Value::Missing),
            participating_lines: Vec::new(),
            ocr_slot: None,
        }),
        V2OnMissing::Keep => Ok(ExtractOutput {
            value: None,
            participating_lines: Vec::new(),
            ocr_slot: None,
        }),
        V2OnMissing::Reject => Err(StepAbort::Reason {
            code: ReasonCode::ExtractMissing,
            text: None,
        }),
    }
}

/// 执行 P4 `extract` 步骤（全部 21 个 `kind`，含 `standaloneAmount`）。
pub(crate) fn exec_extract(
    spec: &V2ExtractSpec,
    input: &V2Value,
    defs: &V2CompiledDefs,
    frame: &BTreeMap<String, V2Value>,
    ctx: &V2RuntimeCtx,
    budget: &mut Budget,
    mut eval_terminal: impl FnMut(&V2When, &str, &mut Budget) -> Result<bool, BudgetScope>,
) -> Result<ExtractOutput, StepAbort> {
    match &spec.kind {
        V2ExtractKind::Int {
            min,
            max,
            exclude_min,
            exclude_max,
        } => {
            budget.charge(1).map_err(StepAbort::Budget)?;
            let V2Value::String(s) = input else {
                return handle_missing(spec);
            };
            let found = scan_ints(s, *min, *max, *exclude_min, *exclude_max);
            match reduce_multiple(found, spec.on_multiple) {
                Ok(Some(v)) => Ok(ExtractOutput {
                    value: Some(V2Value::Int(v)),
                    participating_lines: Vec::new(),
                    ocr_slot: None,
                }),
                Ok(None) => handle_missing(spec),
                Err(code) => Err(StepAbort::Reason { code, text: None }),
            }
        }
        V2ExtractKind::Decimal => {
            budget.charge(1).map_err(StepAbort::Budget)?;
            let V2Value::String(s) = input else {
                return handle_missing(spec);
            };
            match crate::v1rules::parse_v1_amount(s) {
                Some(cents) => Ok(ExtractOutput {
                    value: Some(V2Value::AmountCents(cents)),
                    participating_lines: Vec::new(),
                    ocr_slot: None,
                }),
                None => handle_missing(spec),
            }
        }
        V2ExtractKind::Digits { min_len, max_len } => {
            budget.charge(1).map_err(StepAbort::Budget)?;
            let V2Value::String(s) = input else {
                return handle_missing(spec);
            };
            let found = scan_digits(s, *min_len, *max_len);
            match reduce_multiple(found, spec.on_multiple) {
                Ok(Some(v)) => Ok(ExtractOutput {
                    value: Some(check_str_out(v)?),
                    participating_lines: Vec::new(),
                    ocr_slot: None,
                }),
                Ok(None) => handle_missing(spec),
                Err(code) => Err(StepAbort::Reason { code, text: None }),
            }
        }
        V2ExtractKind::Between {
            starts_after,
            ends_before,
            trim,
        } => {
            budget.charge(1).map_err(StepAbort::Budget)?;
            let V2Value::String(s) = input else {
                return handle_missing(spec);
            };
            let found = scan_between(s, starts_after.as_deref(), ends_before.as_deref(), *trim);
            match reduce_multiple(found, spec.on_multiple) {
                Ok(Some(v)) => Ok(ExtractOutput {
                    value: Some(check_str_out(v)?),
                    participating_lines: Vec::new(),
                    ocr_slot: None,
                }),
                Ok(None) => handle_missing(spec),
                Err(code) => Err(StepAbort::Reason { code, text: None }),
            }
        }
        V2ExtractKind::OrderId => {
            budget.charge(1).map_err(StepAbort::Budget)?;
            let V2Value::String(s) = input else {
                return handle_missing(spec);
            };
            match crate::v1rules::sanitize_v1_order_id(s) {
                Some(id) => Ok(ExtractOutput {
                    value: Some(check_str_out(id)?),
                    participating_lines: Vec::new(),
                    ocr_slot: None,
                }),
                None => handle_missing(spec),
            }
        }
        V2ExtractKind::OcrOrderId { labels } => match input {
            V2Value::String(s) => {
                match kernels::ocr_order_id_str(s, budget).map_err(StepAbort::Budget)? {
                    Some(id) => Ok(ExtractOutput {
                        value: Some(check_str_out(id)?),
                        participating_lines: Vec::new(),
                        ocr_slot: None,
                    }),
                    None => handle_missing(spec),
                }
            }
            V2Value::Array(_) => {
                let Some(ordered) = GeoOrdered::from_value(input) else {
                    return handle_missing(spec);
                };
                let label_list: Vec<&str> = match labels {
                    Some(lr) => resolve_str_list(lr, defs),
                    None => vec![
                        "交易单号",
                        "交易订单号",
                        "交易号",
                        "商户单号",
                        "订单编号",
                        "付款单号",
                        "Transaction No.",
                        "Transaction No",
                        "Transaction ID",
                        "Order Number",
                    ],
                };
                for label in label_list {
                    let ci = label.is_ascii();
                    for &idx in &ordered.order {
                        budget.charge(1).map_err(StepAbort::Budget)?;
                        let Some(occ) = find_label_occurrence(&ordered.lines[idx].text, label, ci)
                        else {
                            continue;
                        };
                        let cand = match occ {
                            Some(rem) => Some((rem, vec![idx])),
                            None => ordered
                                .same_row_right_text(idx)
                                .or_else(|| ordered.next_line_below(idx)),
                        };
                        if let Some((text, val_lines)) = cand {
                            if let Some(id) = kernels::ocr_order_id_str(&text, budget)
                                .map_err(StepAbort::Budget)?
                            {
                                let mut used = vec![idx];
                                used.extend(val_lines);
                                return Ok(ExtractOutput {
                                    value: Some(check_str_out(id)?),
                                    participating_lines: used,
                                    ocr_slot: None,
                                });
                            }
                        }
                    }
                }
                handle_missing(spec)
            }
            _ => handle_missing(spec),
        },
        V2ExtractKind::OcrContinuation {
            reference,
            terminal,
            max_lines,
        } => {
            let Some(ref_idx) = resolve_index_opt(reference, frame, ctx) else {
                return handle_missing(spec);
            };
            match extend_continuation_lines(
                input,
                ref_idx,
                terminal.as_deref(),
                *max_lines,
                budget,
                &mut eval_terminal,
            )
            .map_err(StepAbort::Budget)?
            {
                Some((out, lines)) => Ok(ExtractOutput {
                    value: Some(check_str_out(out)?),
                    participating_lines: lines,
                    ocr_slot: None,
                }),
                None => handle_missing(spec),
            }
        }
        V2ExtractKind::BareCents => {
            let V2Value::String(s) = input else {
                return handle_missing(spec);
            };
            match kernels::bare_cents(s, budget).map_err(StepAbort::Budget)? {
                Some(c) => Ok(ExtractOutput {
                    value: Some(V2Value::AmountCents(c)),
                    participating_lines: Vec::new(),
                    ocr_slot: None,
                }),
                None => handle_missing(spec),
            }
        }
        V2ExtractKind::DotTwo { signed } => {
            let V2Value::String(s) = input else {
                return handle_missing(spec);
            };
            match kernels::dot_two(s, *signed, budget).map_err(StepAbort::Budget)? {
                Some(c) => Ok(ExtractOutput {
                    value: Some(V2Value::AmountCents(c)),
                    participating_lines: Vec::new(),
                    ocr_slot: None,
                }),
                None => handle_missing(spec),
            }
        }
        V2ExtractKind::BuiltinMoney {
            priority_labels,
            amount_labels,
            order_hints,
            pay_context,
            max_abs_cents,
        } => {
            let texts = collect_strings(input);
            let p_l = priority_labels.as_ref().map(|r| resolve_str_list(r, defs));
            let a_l = amount_labels.as_ref().map(|r| resolve_str_list(r, defs));
            let o_h = order_hints.as_ref().map(|r| resolve_str_list(r, defs));
            let p_c = pay_context.as_ref().map(|r| resolve_str_list(r, defs));
            let params = BuiltinMoneyParams {
                priority_labels: p_l.as_deref().unwrap_or(kernels::PRIORITY_LABELS),
                amount_labels: a_l.as_deref().unwrap_or(kernels::AMOUNT_LABELS),
                order_hints: o_h.as_deref().unwrap_or(kernels::ORDER_HINTS),
                pay_context: p_c.as_deref().unwrap_or(kernels::PAY_CONTEXT),
                max_abs_cents: max_abs_cents.unwrap_or(kernels::DEFAULT_MAX_ABS_CENTS),
            };
            match kernels::builtin_money(&texts, &params, budget).map_err(StepAbort::Budget)? {
                Some(c) => Ok(ExtractOutput {
                    value: Some(V2Value::AmountCents(c)),
                    participating_lines: Vec::new(),
                    ocr_slot: None,
                }),
                None => handle_missing(spec),
            }
        }
        V2ExtractKind::NotificationAmount => {
            let texts = collect_strings(input);
            match kernels::notification_amount(&texts, budget).map_err(StepAbort::Budget)? {
                Some(c) => Ok(ExtractOutput {
                    value: Some(V2Value::AmountCents(c)),
                    participating_lines: Vec::new(),
                    ocr_slot: None,
                }),
                None => handle_missing(spec),
            }
        }
        V2ExtractKind::ExtractNumber => {
            let V2Value::String(s) = input else {
                return handle_missing(spec);
            };
            match kernels::extract_number(s, budget).map_err(StepAbort::Budget)? {
                Some(n) => Ok(ExtractOutput {
                    value: Some(check_str_out(n)?),
                    participating_lines: Vec::new(),
                    ocr_slot: None,
                }),
                None => handle_missing(spec),
            }
        }
        V2ExtractKind::ToCents => {
            let V2Value::String(s) = input else {
                return handle_missing(spec);
            };
            match kernels::to_cents(s, budget).map_err(StepAbort::Budget)? {
                Some(c) => Ok(ExtractOutput {
                    value: Some(V2Value::AmountCents(c)),
                    participating_lines: Vec::new(),
                    ocr_slot: None,
                }),
                None => handle_missing(spec),
            }
        }
        V2ExtractKind::OcrSignedAmount => {
            let V2Value::String(s) = input else {
                return handle_missing(spec);
            };
            match kernels::ocr_signed_amount(s, budget).map_err(StepAbort::Budget)? {
                Some((cents, sign)) => Ok(ExtractOutput {
                    value: Some(V2Value::Record(Box::new(V2Record::OcrSignedAmount {
                        cents,
                        sign: sign.as_str().to_string(),
                    }))),
                    participating_lines: Vec::new(),
                    ocr_slot: None,
                }),
                None => handle_missing(spec),
            }
        }
        // N5：`StandaloneAmount` 在 `required == true` 且 0 命中/缺上下文时返回
        // `Err(StepAbort::Reason { code: ReasonCode::AmountInvalid, text: None })`，
        // 由 I4 按 step `kind == StandaloneAmount` 重建 `(OcrParseError::NoAmount, ReasonCode::AmountInvalid)` 槽位。
        // N9：`ocrOrderId` 严格按 §6.4.1 不自动调用续行（续行由规则显式组合 `ocrContinuation`）。
        V2ExtractKind::StandaloneAmount {
            exclude_pairs,
            context_anchors,
        } => {
            let Some(ordered) = GeoOrdered::from_value(input) else {
                // N5：非法输入与 0 命中统一遵循 onMissing/required 口径，且写入 (NoAmount, AmountInvalid) 槽位
                return if spec.required {
                    Err(StepAbort::Reason {
                        code: ReasonCode::AmountInvalid,
                        text: None,
                    })
                } else {
                    let out_val = match spec.on_missing {
                        V2OnMissing::Keep => None,
                        _ => Some(V2Value::Missing),
                    };
                    Ok(ExtractOutput {
                        value: out_val,
                        participating_lines: Vec::new(),
                        ocr_slot: Some((OcrParseError::NoAmount, ReasonCode::AmountInvalid)),
                    })
                };
            };
            let anchors: Vec<&str> = match context_anchors {
                None => STANDALONE_AMOUNT_CONTEXT_ANCHORS.to_vec(),
                Some(r) => resolve_str_list(r, defs),
            };
            // B7：build_generic_excluded 属固定前置排除集合，不计入 §6.1 规则级公式；
            // 公式严格 = excludePairs 扫描行数 + ordered.order.len() + context 锚点扫描行数（命中短路）。
            let mut excluded = build_generic_excluded(&ordered);
            apply_exclude_pairs(&mut excluded, exclude_pairs, frame, ctx, budget)
                .map_err(StepAbort::Budget)?;

            let mut hits: Vec<(usize, i64, SignKind)> = Vec::new();
            for &idx in &ordered.order {
                budget.charge(1).map_err(StepAbort::Budget)?;
                if excluded.get(idx).copied().unwrap_or(false) {
                    continue;
                }
                if let Some((cents, sign)) = extract_standalone_amount_raw(&ordered.lines[idx].text)
                {
                    hits.push((idx, cents, sign));
                }
            }
            // 对齐 ocr.rs:3415-3425：>1 命中先判 MultipleAmounts，再检查 0 命中与上下文锚点
            if hits.len() > 1 {
                return Err(StepAbort::Reason {
                    code: ReasonCode::ExtractAmbiguous,
                    text: None,
                });
            }
            let has_ctx = has_standalone_amount_context(&ordered, &anchors, budget)
                .map_err(StepAbort::Budget)?;

            if !has_ctx || hits.is_empty() {
                return if spec.required {
                    Err(StepAbort::Reason {
                        code: ReasonCode::AmountInvalid,
                        text: None,
                    })
                } else {
                    let out_val = match spec.on_missing {
                        V2OnMissing::Keep => None,
                        _ => Some(V2Value::Missing),
                    };
                    Ok(ExtractOutput {
                        value: out_val,
                        participating_lines: Vec::new(),
                        ocr_slot: Some((OcrParseError::NoAmount, ReasonCode::AmountInvalid)),
                    })
                };
            }
            let (idx, cents, sign) = hits[0];
            Ok(ExtractOutput {
                value: Some(V2Value::Record(Box::new(V2Record::OcrSignedAmount {
                    cents,
                    sign: sign.as_str().to_string(),
                }))),
                participating_lines: vec![idx],
                ocr_slot: None,
            })
        }
        V2ExtractKind::GroupTotal { marker } => {
            let V2Value::String(s) = input else {
                return handle_missing(spec);
            };
            match kernels::group_total(s, marker, budget).map_err(StepAbort::Budget)? {
                Some((count, amount_cents)) => Ok(ExtractOutput {
                    value: Some(V2Value::Record(Box::new(V2Record::GroupTotal {
                        count,
                        amount_cents,
                    }))),
                    participating_lines: Vec::new(),
                    ocr_slot: None,
                }),
                None => handle_missing(spec),
            }
        }
        V2ExtractKind::MerchantGuess { account_name } => {
            let texts = collect_strings(input);
            let acct = account_name
                .as_ref()
                .and_then(|p| match resolve_path(frame, ctx, p) {
                    V2Value::String(s) => Some(s),
                    _ => None,
                });
            match kernels::merchant_guess(&texts, acct.as_deref(), budget)
                .map_err(StepAbort::Budget)?
            {
                Some(m) => Ok(ExtractOutput {
                    value: Some(check_str_out(m)?),
                    participating_lines: Vec::new(),
                    ocr_slot: None,
                }),
                None => handle_missing(spec),
            }
        }
        V2ExtractKind::PacketSender => {
            let texts = collect_strings(input);
            match kernels::packet_sender(&texts, budget).map_err(StepAbort::Budget)? {
                Some(s) => Ok(ExtractOutput {
                    value: Some(check_str_out(s)?),
                    participating_lines: Vec::new(),
                    ocr_slot: None,
                }),
                None => handle_missing(spec),
            }
        }
        V2ExtractKind::UnionpaySplitNode { state } => {
            let V2Value::String(node) = input else {
                return handle_missing(spec);
            };
            let prev = state
                .as_ref()
                .and_then(|p| match resolve_path(frame, ctx, p) {
                    V2Value::Record(r) => match r.as_ref() {
                        V2Record::UnionpayState {
                            kind,
                            account,
                            account2,
                            remark,
                            shop,
                            amount,
                            found,
                        } => Some(UnionpayState {
                            kind: kind.clone(),
                            account: account.clone(),
                            account2: account2.clone(),
                            remark: remark.clone(),
                            shop: shop.clone(),
                            amount: *amount,
                            found: *found,
                        }),
                        _ => None,
                    },
                    _ => None,
                });
            let next =
                kernels::unionpay_split_node(node, prev, budget).map_err(StepAbort::Budget)?;
            Ok(ExtractOutput {
                value: Some(V2Value::Record(Box::new(V2Record::UnionpayState {
                    kind: next.kind,
                    account: next.account,
                    account2: next.account2,
                    remark: next.remark,
                    shop: next.shop,
                    amount: next.amount,
                    found: next.found,
                }))),
                participating_lines: Vec::new(),
                ocr_slot: None,
            })
        }
        V2ExtractKind::PddSplitPay { label_index } => {
            let texts = collect_strings(input);
            let idx = resolve_index_opt(label_index, frame, ctx);
            let st = kernels::pdd_split_pay(&texts, idx, budget).map_err(StepAbort::Budget)?;
            Ok(ExtractOutput {
                value: Some(V2Value::Record(Box::new(V2Record::PddSplitPay {
                    multi: st.multi,
                    account: st.account,
                }))),
                participating_lines: Vec::new(),
                ocr_slot: None,
            })
        }
        V2ExtractKind::CategoryFor {
            kind,
            hour,
            incoming,
        } => {
            let V2Value::String(text) = input else {
                return handle_missing(spec);
            };
            let h = match hour {
                None | Some(V2CategoryHour::EventHour) => ctx.event_hour,
                Some(V2CategoryHour::Var(p)) => match resolve_path(frame, ctx, p) {
                    V2Value::Int(v) => Some(v),
                    _ => None,
                },
            };
            match kernels::category_for_v2(text, kind, h, *incoming, defs, budget)
                .map_err(StepAbort::Budget)?
            {
                Some(cat) => Ok(ExtractOutput {
                    value: Some(check_str_out(cat)?),
                    participating_lines: Vec::new(),
                    ocr_slot: None,
                }),
                None => handle_missing(spec),
            }
        }
    }
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
mod tests {
    use super::*;
    use crate::v2::ir::{V2OcrPairField, V2SourceSpec};

    fn ocr_line(text: &str, top: i64) -> V2Value {
        V2Value::Record(Box::new(V2Record::OcrLine {
            text: text.into(),
            left: 0,
            top,
            right: 200,
            bottom: top + 20,
            conf_permille: 850,
        }))
    }

    fn sa_spec(
        exclude_pairs: Vec<V2OcrPairSpec>,
        context_anchors: Option<V2StringListRef>,
        required: bool,
    ) -> V2ExtractSpec {
        V2ExtractSpec {
            as_name: "amt".into(),
            source: V2SourceSpec::OcrLines,
            kind: V2ExtractKind::StandaloneAmount {
                exclude_pairs,
                context_anchors,
            },
            on_multiple: V2OnMultiple::Reject,
            on_missing: V2OnMissing::Empty,
            required,
        }
    }

    #[test]
    fn standalone_amount_unique_multi_missing_exclude_and_context() {
        let defs = V2CompiledDefs::default();
        let frame = BTreeMap::new();
        let ctx = V2RuntimeCtx::default();

        // 唯一命中（且参与行记录下标）
        let lines = V2Value::Array(vec![ocr_line("账单详情", 0), ocr_line("-¥42.50", 40)]);
        let mut b = Budget::new_event();
        let out = exec_extract(
            &sa_spec(Vec::new(), None, false),
            &lines,
            &defs,
            &frame,
            &ctx,
            &mut b,
            |_, _, _| Ok(false),
        )
        .unwrap();
        assert_eq!(
            out.value,
            Some(V2Value::Record(Box::new(V2Record::OcrSignedAmount {
                cents: 4250,
                sign: "minus".into(),
            })))
        );
        assert_eq!(out.participating_lines, vec![1]);
        assert_eq!(out.ocr_slot, None);

        // excludePairs 排除另一行（且越界索引安全忽略），保留唯一金额
        let two = V2Value::Array(vec![
            ocr_line("账单详情", 0),
            ocr_line("¥10.00", 40),
            ocr_line("¥20.00", 80),
        ]);
        let pair = V2OcrPairSpec {
            field: V2OcrPairField::Remark,
            label_line: V2IndexOrVar::Lit(99), // 越界忽略
            value_lines: V2OcrValueLines::Indices(vec![1, 999]),
        };
        let ok = exec_extract(
            &sa_spec(vec![pair], None, false),
            &two,
            &defs,
            &frame,
            &ctx,
            &mut b,
            |_, _, _| Ok(false),
        )
        .unwrap();
        assert_eq!(ok.participating_lines, vec![2]);

        // 多命中 -> ExtractAmbiguous
        assert_eq!(
            exec_extract(
                &sa_spec(Vec::new(), None, false),
                &two,
                &defs,
                &frame,
                &ctx,
                &mut b,
                |_, _, _| Ok(false),
            )
            .unwrap_err(),
            StepAbort::Reason {
                code: ReasonCode::ExtractAmbiguous,
                text: None
            }
        );

        // 显式 contextAnchors: [] -> 缺上下文固定 (NoAmount, AmountInvalid)
        let miss = exec_extract(
            &sa_spec(Vec::new(), Some(V2StringListRef::Inline(Vec::new())), false),
            &lines,
            &defs,
            &frame,
            &ctx,
            &mut b,
            |_, _, _| Ok(false),
        )
        .unwrap();
        assert_eq!(miss.value, Some(V2Value::Missing));
        assert_eq!(
            miss.ocr_slot,
            Some((OcrParseError::NoAmount, ReasonCode::AmountInvalid))
        );

        // required: true 且 0 命中 -> AmountInvalid（非 extract_missing）
        assert_eq!(
            exec_extract(
                &sa_spec(Vec::new(), Some(V2StringListRef::Inline(Vec::new())), true),
                &lines,
                &defs,
                &frame,
                &ctx,
                &mut b,
                |_, _, _| Ok(false),
            )
            .unwrap_err(),
            StepAbort::Reason {
                code: ReasonCode::AmountInvalid,
                text: None
            }
        );

        // 被排除行仍可命中 contextAnchors（逐字对标 ocr.rs:3215-3221）
        let excl_anchor = V2OcrPairSpec {
            field: V2OcrPairField::Status,
            label_line: V2IndexOrVar::Lit(0),
            value_lines: V2OcrValueLines::Indices(Vec::new()),
        };
        let hit_ctx = exec_extract(
            &sa_spec(
                vec![excl_anchor],
                Some(V2StringListRef::Inline(vec!["账单详情".into()])),
                false,
            ),
            &lines,
            &defs,
            &frame,
            &ctx,
            &mut b,
            |_, _, _| Ok(false),
        )
        .unwrap();
        assert_eq!(hit_ctx.participating_lines, vec![1]);
    }

    #[test]
    fn stress_256_ocr_lines_standalone_amount_exact_budget_and_overflow_n4() {
        let mut arr = Vec::with_capacity(256);
        arr.push(ocr_line("账单详情", 0));
        arr.push(ocr_line("¥128.88", 30));
        for i in 2..256 {
            arr.push(ocr_line(&format!("普通行 {i}"), i64::from(i) * 30));
        }
        let input = V2Value::Array(arr);
        let defs = V2CompiledDefs::default();
        let frame = BTreeMap::new();
        let ctx = V2RuntimeCtx::default();

        // B7 精确公式：excludePairs 扫描行数(3: label=99 + values=[10,20]) + order.len()(256) + context 短路(1) = 260
        let pair = V2OcrPairSpec {
            field: V2OcrPairField::Remark,
            label_line: V2IndexOrVar::Lit(99),
            value_lines: V2OcrValueLines::Indices(vec![10, 20]),
        };
        let mut b = Budget::new_event();
        let out = exec_extract(
            &sa_spec(vec![pair.clone()], None, false),
            &input,
            &defs,
            &frame,
            &ctx,
            &mut b,
            |_, _, _| Ok(false),
        )
        .unwrap();
        assert_eq!(out.participating_lines, vec![1]);
        assert_eq!(b.rule_used, 3 + 256 + 1);

        // 10k 边界：预扣 9740 后恰达 10000 通过；预扣 9741 后超限报 BudgetScope::Rule
        let mut b_ok = Budget::new_event();
        b_ok.charge(9740).unwrap();
        assert!(exec_extract(
            &sa_spec(vec![pair.clone()], None, false),
            &input,
            &defs,
            &frame,
            &ctx,
            &mut b_ok,
            |_, _, _| Ok(false),
        )
        .is_ok());
        assert_eq!(b_ok.rule_used, 10_000);

        let mut b_over = Budget::new_event();
        b_over.charge(9741).unwrap();
        assert_eq!(
            exec_extract(
                &sa_spec(vec![pair], None, false),
                &input,
                &defs,
                &frame,
                &ctx,
                &mut b_over,
                |_, _, _| Ok(false),
            )
            .unwrap_err(),
            StepAbort::Budget(BudgetScope::Rule)
        );
    }

    #[test]
    fn reduce_multiple_and_basic_kinds() {
        assert_eq!(
            reduce_multiple(vec![10, 10], V2OnMultiple::AllSame),
            Ok(Some(10))
        );
        assert_eq!(
            reduce_multiple(vec![10, 20], V2OnMultiple::AllSame),
            Err(ReasonCode::ExtractAmbiguous)
        );
        assert_eq!(
            reduce_multiple(vec![10, 20], V2OnMultiple::First),
            Ok(Some(10))
        );
        assert_eq!(
            reduce_multiple(vec![10, 20], V2OnMultiple::Last),
            Ok(Some(20))
        );
        assert_eq!(
            reduce_multiple(vec![10, 20], V2OnMultiple::Reject),
            Err(ReasonCode::ExtractAmbiguous)
        );
        assert_eq!(
            reduce_multiple::<i64>(vec![], V2OnMultiple::Reject),
            Ok(None)
        );

        let defs = V2CompiledDefs::default();
        let frame = BTreeMap::new();
        let ctx = V2RuntimeCtx::default();
        let mut b = Budget::new_event();
        let int_spec = V2ExtractSpec {
            as_name: "n".into(),
            source: V2SourceSpec::Literal,
            kind: V2ExtractKind::Int {
                min: Some(1),
                max: Some(100),
                exclude_min: None,
                exclude_max: None,
            },
            on_multiple: V2OnMultiple::First,
            on_missing: V2OnMissing::Empty,
            required: false,
        };
        assert_eq!(
            exec_extract(
                &int_spec,
                &V2Value::String("共 200 项，实收 42 个".into()),
                &defs,
                &frame,
                &ctx,
                &mut b,
                |_, _, _| Ok(false),
            )
            .unwrap()
            .value,
            Some(V2Value::Int(42))
        );
    }
}
