//! rule-pack-v2 P2 `select` 原语：`afterIndex`/`afterIndexMissing` → `where` → `anchor` → `offset` → `take`/`occurrence`/`require`（规范 §6.2）。

#![allow(dead_code)]

use std::collections::BTreeMap;

use crate::v2::budget::{Budget, BudgetScope, ReasonCode, MAX_TAKE_ALL};
use crate::v2::ir::{
    V2AfterIndex, V2AfterIndexMissing, V2Anchor, V2AnchorAt, V2AnchorDir, V2OcrAnchorKind,
    V2OnMissing, V2SelectRequire, V2SelectSpec, V2SelectTake, V2When, V2WhenAtom, V2Where,
    V2WhereKind,
};
use crate::v2::kernels;
use crate::v2::transform::trim_ascii;
use crate::v2::value::{resolve_path, StepAbort, V2Record, V2RuntimeCtx, V2Value};

/// `select` 执行结果。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct SelectOutput {
    /// `None` 表示 `onMissing == "keep"`（调用方保留原绑定）。
    pub(crate) value: Option<V2Value>,
    /// 最终命中项在原 `source` 数组中的 0-based 原始下标。
    pub(crate) matched_index: Option<i64>,
    /// 参与诊断的 OCR 行下标。
    pub(crate) participating_lines: Vec<usize>,
}

fn elem_text(val: &V2Value) -> Option<&str> {
    match val {
        V2Value::String(s) => Some(s.as_str()),
        V2Value::Record(r) => match r.as_ref() {
            V2Record::OcrLine { text, .. } => Some(text.as_str()),
            _ => None,
        },
        _ => None,
    }
}

fn is_ocr_line(val: &V2Value) -> bool {
    matches!(val, V2Value::Record(r) if matches!(r.as_ref(), V2Record::OcrLine { .. }))
}

/// §8.3 `find_label_occurrence` 自包含实现（I4 可与 `ocr.rs` 直接对齐）。
pub(crate) fn find_label_occurrence(
    text: &str,
    label: &str,
    case_insensitive: bool,
) -> Option<Option<String>> {
    let t = text.trim();
    if case_insensitive {
        let t_low = t.to_ascii_lowercase();
        let l_low = label.to_ascii_lowercase();
        if !t_low.starts_with(&l_low) {
            return None;
        }
    } else if !t.starts_with(label) {
        return None;
    }
    let rest = &t[label.len()..];
    if rest.is_empty() {
        return Some(None);
    }
    if rest
        .chars()
        .all(|c| matches!(c, ':' | '：' | ' ' | '\u{3000}' | '\t'))
    {
        return Some(None);
    }
    let first = rest.chars().next()?;
    let ok_start = matches!(
        first,
        ':' | '：'
            | ' '
            | '\u{3000}'
            | '\t'
            | '+'
            | '-'
            | '−'
            | '－'
            | '＋'
            | '$'
            | '¥'
            | '￥'
            | '€'
            | '£'
            | '₩'
            | '฿'
            | '₹'
            | '₽'
            | '₺'
    ) || first.is_ascii_digit()
        || (label.ends_with('.') && first.is_ascii_alphanumeric());
    if !ok_start {
        return None;
    }
    let rem = rest
        .trim_start_matches([':', '：', '.', ' ', '\u{3000}', '\t'])
        .trim();
    if rem.is_empty() {
        Some(None)
    } else {
        Some(Some(rem.to_string()))
    }
}

/// v1 §4.3 文本标签匹配（供 a11y/notice `anchor.label` 使用）。
fn find_v1_label(text: &str, label: &str) -> Option<Option<String>> {
    let t = trim_ascii(text);
    if t == label {
        return Some(None);
    }
    let pos = t.find(label)?;
    let rem = t[pos + label.len()..].trim_start_matches(|c: char| {
        matches!(c, ':' | '：' | ' ' | '\t' | '\n' | '\r' | '\x0B' | '\x0C')
    });
    if rem.is_empty() {
        Some(None)
    } else {
        Some(Some(rem.to_string()))
    }
}

enum SelectOutcome {
    Found(Vec<(usize, V2Value)>),
    NotFound,
    Ambiguous(ReasonCode),
}

fn eval_where_kind(
    kind: V2WhereKind,
    elem: &V2Value,
    budget: &mut Budget,
) -> Result<bool, BudgetScope> {
    let Some(s) = elem_text(elem) else {
        budget.charge(1)?;
        return Ok(false);
    };
    Ok(match kind {
        V2WhereKind::DotTwo => kernels::dot_two(s, true, budget)?.is_some(),
        V2WhereKind::BareCents => kernels::bare_cents(s, budget)?.is_some(),
        V2WhereKind::UnionpayMixedNode => {
            budget.charge(1)?;
            kernels::unionpay_mixed_node(s)
        }
    })
}

fn apply_offset(base: usize, len: usize, offset: i32) -> Option<usize> {
    let target = i64::try_from(base).ok()?.checked_add(i64::from(offset))?;
    if target < 0 {
        return None;
    }
    let idx = usize::try_from(target).ok()?;
    (idx < len).then_some(idx)
}

fn finalize_take(
    items: Vec<(usize, V2Value)>,
    spec: &V2SelectSpec,
    ambig_code: ReasonCode,
) -> SelectOutcome {
    if let Some(req) = spec.require {
        match req {
            V2SelectRequire::One => {
                if spec.take.is_none() && spec.occurrence.is_none() {
                    return match items.len() {
                        0 => SelectOutcome::NotFound,
                        1 => SelectOutcome::Found(items),
                        _ => SelectOutcome::Ambiguous(ambig_code),
                    };
                }
            }
            V2SelectRequire::Some => {
                if items.is_empty() {
                    return SelectOutcome::NotFound;
                }
            }
            V2SelectRequire::Exact(n) => {
                if items.len() != n {
                    return if n == 0 && items.is_empty() {
                        SelectOutcome::NotFound
                    } else {
                        SelectOutcome::Ambiguous(ReasonCode::SelectorAmbiguous)
                    };
                }
            }
        }
    }
    if items.is_empty() {
        return SelectOutcome::NotFound;
    }
    if let Some(k) = spec.occurrence {
        if k == 0 {
            return SelectOutcome::NotFound;
        }
        return match items.into_iter().nth(k - 1) {
            Some(it) => SelectOutcome::Found(vec![it]),
            None => SelectOutcome::NotFound,
        };
    }
    match spec.take.unwrap_or(V2SelectTake::First) {
        V2SelectTake::First => SelectOutcome::Found(vec![items[0].clone()]),
        V2SelectTake::Last => SelectOutcome::Found(vec![items[items.len() - 1].clone()]),
        V2SelectTake::All => SelectOutcome::Found(items),
    }
}

fn resolve_missing(spec: &V2SelectSpec, code: ReasonCode) -> Result<SelectOutput, StepAbort> {
    let policy = if spec.required {
        V2OnMissing::Reject
    } else {
        spec.on_missing
    };
    match policy {
        V2OnMissing::Empty => Ok(SelectOutput {
            value: Some(if spec.take == Some(V2SelectTake::All) {
                V2Value::Array(Vec::new())
            } else {
                V2Value::Missing
            }),
            matched_index: None,
            participating_lines: Vec::new(),
        }),
        V2OnMissing::Keep => Ok(SelectOutput {
            value: None,
            matched_index: None,
            participating_lines: Vec::new(),
        }),
        V2OnMissing::Reject => Err(StepAbort::Reason { code, text: None }),
    }
}

/// OCR 几何锚点回调签名（I4 接入 `ocr.rs` 几何函数）。
///
/// 返回 `(matched_index, participating_lines, text)`，其中下标均为原始 `ocr.lines` 0-based 下标：
/// `matched_index` 对齐参考实现取 `ref`，`participating_lines` 包含 `ref` 及全部命中的值行。
pub(crate) type OcrAnchorFn<'a> =
    &'a mut dyn FnMut(
        V2OcrAnchorKind,
        i64,
        Option<&V2When>,
        &mut Budget,
    ) -> Result<Option<(usize, Vec<usize>, String)>, BudgetScope>;

fn anchor_target_value((orig_idx, elem): &(usize, V2Value)) -> (usize, V2Value) {
    match elem {
        V2Value::Record(r) => match r.as_ref() {
            V2Record::OcrLine { text, .. } => (*orig_idx, V2Value::String(text.clone())),
            _ => (*orig_idx, elem.clone()),
        },
        _ => (*orig_idx, elem.clone()),
    }
}

/// 执行 P2 `select` 步骤。
///
/// 严格遵循 §6.2：`afterIndex` → `where` → `anchor` → `take`/`occurrence`/`require` → `offset`，
/// 全程保留原 `source` 数组的 0-based `orig_idx`。
///
/// - **N3 (`sort: "ocrRows"`) 契约**：由 I4 source 层按几何 `OrderedLines.order` 排序后传入，
///   并在需要时把 `matched_index`/`participating_lines` 映射回原始 `ocr.lines` 下标。
/// - **N10 原因码**：`exact:N` 不符固定报 `selector_ambiguous`；`anchor` + `require:"one"` 多命中固定报 `anchor_ambiguous`。
pub(crate) fn exec_select(
    spec: &V2SelectSpec,
    source_items: &[V2Value],
    frame: &BTreeMap<String, V2Value>,
    ctx: &V2RuntimeCtx,
    budget: &mut Budget,
    mut eval_atom: impl FnMut(&V2WhenAtom, &V2Value, &mut Budget) -> Result<bool, BudgetScope>,
    ocr_anchor: Option<OcrAnchorFn<'_>>,
) -> Result<SelectOutput, StepAbort> {
    // 1. afterIndex 截取（保留 orig_idx）
    let min_orig_idx: Option<usize> = match &spec.after_index {
        None => None,
        Some(V2AfterIndex::Lit(n)) => {
            if *n < 0 {
                None
            } else {
                Some(usize::try_from(*n).unwrap_or(usize::MAX))
            }
        }
        Some(V2AfterIndex::Var(path)) => match resolve_path(frame, ctx, path) {
            V2Value::Int(n) => {
                if n < 0 {
                    None
                } else {
                    Some(usize::try_from(n).unwrap_or(usize::MAX))
                }
            }
            V2Value::Missing => match spec.after_index_missing {
                V2AfterIndexMissing::Start => None,
                V2AfterIndexMissing::Reject => {
                    return resolve_missing(spec, ReasonCode::SelectorMissing);
                }
            },
            _ => {
                return resolve_missing(spec, ReasonCode::SelectorMissing);
            }
        },
    };

    let mut filtered: Vec<(usize, V2Value)> = Vec::new();
    for (orig_idx, elem) in source_items.iter().enumerate() {
        if let Some(after) = min_orig_idx {
            if orig_idx <= after {
                continue;
            }
        }
        budget.charge(1).map_err(StepAbort::Budget)?;
        if let Some(where_clause) = &spec.where_clause {
            let matched = match where_clause {
                V2Where::Kind(k) => eval_where_kind(*k, elem, budget).map_err(StepAbort::Budget)?,
                V2Where::Atom(atom) => eval_atom(atom, elem, budget).map_err(StepAbort::Budget)?,
            };
            if !matched {
                continue;
            }
        }
        filtered.push((orig_idx, elem.clone()));
    }

    // 2. anchor 查找与 take/occurrence/require 结算（B1/B2）
    let missing_code = match &spec.anchor {
        Some(_) => ReasonCode::AnchorNotFound,
        None => ReasonCode::SelectorMissing,
    };
    let mut anchor_participating: Vec<usize> = Vec::new();
    let (selected, ambig_code): (SelectOutcome, ReasonCode) = match &spec.anchor {
        None => {
            // B1：先在未平移候选上按 take/occurrence/require 求 base，再对目标叠加 offset 并检查越界。
            let indexed: Vec<(usize, V2Value)> = filtered
                .iter()
                .enumerate()
                .map(|(pos, (_, v))| (pos, v.clone()))
                .collect();
            let outcome = finalize_take(indexed, spec, ReasonCode::SelectorAmbiguous);
            let shifted = match outcome {
                SelectOutcome::Found(picked) => {
                    if let Some(off) = spec.offset {
                        if spec.take == Some(V2SelectTake::All) {
                            let res: Vec<(usize, V2Value)> = picked
                                .into_iter()
                                .filter_map(|(pos, _)| {
                                    apply_offset(pos, filtered.len(), off)
                                        .map(|t| filtered[t].clone())
                                })
                                .collect();
                            if res.is_empty() {
                                SelectOutcome::NotFound
                            } else {
                                SelectOutcome::Found(res)
                            }
                        } else {
                            let (base_pos, _) = &picked[0];
                            match apply_offset(*base_pos, filtered.len(), off) {
                                Some(t) => SelectOutcome::Found(vec![filtered[t].clone()]),
                                None => SelectOutcome::NotFound,
                            }
                        }
                    } else {
                        SelectOutcome::Found(
                            picked
                                .into_iter()
                                .map(|(pos, _)| filtered[pos].clone())
                                .collect(),
                        )
                    }
                }
                other => other,
            };
            (shifted, ReasonCode::SelectorAmbiguous)
        }
        Some(V2Anchor::Index { at }) => {
            let base = match at {
                V2AnchorAt::Index(i) => (*i < filtered.len()).then_some(*i),
                V2AnchorAt::Last => filtered.len().checked_sub(1),
                V2AnchorAt::Var(path) => match resolve_path(frame, ctx, path) {
                    V2Value::Int(n) => usize::try_from(n).ok().filter(|b| *b < filtered.len()),
                    _ => None,
                },
            };
            let candidates = match base
                .and_then(|b| apply_offset(b, filtered.len(), spec.offset.unwrap_or(0)))
            {
                Some(t) => {
                    let item = if spec.take == Some(V2SelectTake::All) {
                        filtered[t].clone()
                    } else {
                        anchor_target_value(&filtered[t])
                    };
                    vec![item]
                }
                None => Vec::new(),
            };
            (
                finalize_take(candidates, spec, ReasonCode::AnchorAmbiguous),
                ReasonCode::AnchorAmbiguous,
            )
        }
        Some(V2Anchor::Label { label, dir, offset }) => {
            // B2：保留全部标签命中位置 (pos, inline_remainder)，先结算 occurrence/require，
            // 再解析目标位置（越界或无后续非空节点 -> NotFound，不静默丢弃前序命中）。
            let eff_off = offset.or(spec.offset).unwrap_or(0);
            let mut occurrences: Vec<(usize, V2Value)> = Vec::new();
            for (pos, (orig_idx, elem)) in filtered.iter().enumerate() {
                budget.charge(1).map_err(StepAbort::Budget)?;
                let Some(text) = elem_text(elem) else {
                    continue;
                };
                let matched = if is_ocr_line(elem) {
                    find_label_occurrence(text, label, label.is_ascii())
                } else {
                    find_v1_label(text, label)
                };
                let Some(inline) = matched else {
                    continue;
                };
                let encoded = match inline {
                    Some(rem) => V2Value::String(rem),
                    None => V2Value::Missing,
                };
                occurrences.push((
                    pos,
                    V2Value::Array(vec![
                        V2Value::Int(i64::try_from(*orig_idx).unwrap_or(0)),
                        encoded,
                    ]),
                ));
            }
            let picked = finalize_take(occurrences, spec, ReasonCode::AnchorAmbiguous);
            let want_scalar_text = spec.take != Some(V2SelectTake::All);
            let resolve_label_target =
                |pos: usize, inline_opt: Option<&str>| -> Option<(usize, V2Value)> {
                    let (orig_idx, _) = &filtered[pos];
                    let pick_item = |t: usize| -> (usize, V2Value) {
                        if want_scalar_text {
                            anchor_target_value(&filtered[t])
                        } else {
                            filtered[t].clone()
                        }
                    };
                    match dir {
                        V2AnchorDir::Next => pos
                            .checked_add(1)
                            .and_then(|b| apply_offset(b, filtered.len(), eff_off))
                            .map(pick_item),
                        V2AnchorDir::Prev => pos
                            .checked_sub(1)
                            .and_then(|b| apply_offset(b, filtered.len(), eff_off))
                            .map(pick_item),
                        V2AnchorDir::NextNonEmpty => {
                            if let Some(rem) = inline_opt {
                                if eff_off == 0 {
                                    Some((*orig_idx, V2Value::String(rem.to_string())))
                                } else {
                                    apply_offset(pos, filtered.len(), eff_off).map(pick_item)
                                }
                            } else {
                                let next_ne = filtered
                                    .iter()
                                    .enumerate()
                                    .skip(pos + 1)
                                    .find(|(_, (_, e))| {
                                        elem_text(e).is_some_and(|s| !s.trim().is_empty())
                                    })
                                    .map(|(idx, _)| idx);
                                next_ne
                                    .and_then(|b| apply_offset(b, filtered.len(), eff_off))
                                    .map(pick_item)
                            }
                        }
                    }
                };
            let resolved = match picked {
                SelectOutcome::Found(items) => {
                    if spec.take == Some(V2SelectTake::All) {
                        if items.len() > MAX_TAKE_ALL {
                            budget.mark_exceeded();
                            return Err(StepAbort::Reason {
                                code: ReasonCode::BudgetExceeded,
                                text: None,
                            });
                        }
                        let mut out = Vec::new();
                        for (pos, meta) in items {
                            let inline_opt = match &meta {
                                V2Value::Array(pair) => match pair.get(1) {
                                    Some(V2Value::String(s)) => Some(s.as_str()),
                                    _ => None,
                                },
                                _ => None,
                            };
                            if let Some(h) = resolve_label_target(pos, inline_opt) {
                                anchor_participating.push(filtered[pos].0);
                                anchor_participating.push(h.0);
                                out.push(h);
                            }
                        }
                        if out.is_empty() {
                            SelectOutcome::NotFound
                        } else {
                            SelectOutcome::Found(out)
                        }
                    } else {
                        let (pos, meta) = &items[0];
                        let inline_opt = match meta {
                            V2Value::Array(pair) => match pair.get(1) {
                                Some(V2Value::String(s)) => Some(s.as_str()),
                                _ => None,
                            },
                            _ => None,
                        };
                        match resolve_label_target(*pos, inline_opt) {
                            Some(h) => {
                                anchor_participating.push(filtered[*pos].0);
                                anchor_participating.push(h.0);
                                SelectOutcome::Found(vec![h])
                            }
                            None => SelectOutcome::NotFound,
                        }
                    }
                }
                other => other,
            };
            (resolved, ReasonCode::AnchorAmbiguous)
        }
        Some(V2Anchor::Ocr {
            ocr,
            reference,
            terminal,
        }) => {
            let ref_idx = match reference {
                crate::v2::ir::V2IndexOrVar::Lit(n) => Some(*n),
                crate::v2::ir::V2IndexOrVar::Var(p) => match resolve_path(frame, ctx, p) {
                    V2Value::Int(n) => Some(n),
                    _ => None,
                },
            };
            let candidates = match (ref_idx, ocr_anchor) {
                (Some(idx), Some(cb)) => {
                    match cb(*ocr, idx, terminal.as_deref(), budget).map_err(StepAbort::Budget)? {
                        Some((matched_orig_idx, parts, text)) => {
                            anchor_participating.extend(parts);
                            vec![(matched_orig_idx, V2Value::String(text))]
                        }
                        None => Vec::new(),
                    }
                }
                _ => Vec::new(),
            };
            (
                finalize_take(candidates, spec, ReasonCode::AnchorAmbiguous),
                ReasonCode::AnchorAmbiguous,
            )
        }
    };
    let _ = ambig_code;

    // 3. 输出收敛
    match selected {
        SelectOutcome::NotFound => resolve_missing(spec, missing_code),
        SelectOutcome::Ambiguous(code) => Err(StepAbort::Reason { code, text: None }),
        SelectOutcome::Found(items) => {
            if spec.take == Some(V2SelectTake::All) {
                if items.len() > MAX_TAKE_ALL {
                    budget.mark_exceeded();
                    return Err(StepAbort::Reason {
                        code: ReasonCode::BudgetExceeded,
                        text: None,
                    });
                }
                let matched_index = items.first().and_then(|(i, _)| i64::try_from(*i).ok());
                let participating_lines: Vec<usize> = if !anchor_participating.is_empty() {
                    anchor_participating
                } else {
                    items.iter().map(|(i, _)| *i).collect()
                };
                let value = V2Value::Array(items.into_iter().map(|(_, v)| v).collect());
                Ok(SelectOutput {
                    value: Some(value),
                    matched_index,
                    participating_lines,
                })
            } else {
                let (orig_idx, val) = items[0].clone();
                let participating_lines = if !anchor_participating.is_empty() {
                    anchor_participating
                } else {
                    vec![orig_idx]
                };
                Ok(SelectOutput {
                    value: Some(val),
                    matched_index: i64::try_from(orig_idx).ok(),
                    participating_lines,
                })
            }
        }
    }
}

/// 测试辅助：构造简单根路径。
#[cfg(test)]
fn root(name: &str) -> crate::v2schema::VarPath {
    crate::v2schema::VarPath {
        root: name.to_string(),
        segments: Vec::new(),
    }
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
mod tests {
    use super::*;
    use crate::v2::ir::{V2SelectSort, V2SourceSpec};

    fn base_select() -> V2SelectSpec {
        V2SelectSpec {
            as_name: "v".into(),
            source: V2SourceSpec::A11yTexts,
            where_clause: None,
            anchor: None,
            offset: None,
            after_index: None,
            after_index_missing: V2AfterIndexMissing::Start,
            matched_index: Some("idx".into()),
            take: None,
            occurrence: None,
            require: None,
            sort: V2SelectSort::Input,
            on_missing: V2OnMissing::Empty,
            required: false,
        }
    }

    #[test]
    fn after_index_where_anchor_preserves_orig_idx_and_missing_policy() {
        let items: Vec<V2Value> = ["头部", "¥1.00", "实付", "23.45", "实付", "88.00"]
            .into_iter()
            .map(|s| V2Value::String(s.into()))
            .collect();
        let frame = BTreeMap::new();
        let ctx = V2RuntimeCtx::default();
        let mut b = Budget::new_event();

        let spec = V2SelectSpec {
            after_index: Some(V2AfterIndex::Lit(1)),
            anchor: Some(V2Anchor::Label {
                label: "实付".into(),
                dir: V2AnchorDir::Next,
                offset: None,
            }),
            ..base_select()
        };
        let out = exec_select(
            &spec,
            &items,
            &frame,
            &ctx,
            &mut b,
            |_, _, _| Ok(true),
            None,
        )
        .unwrap();
        assert_eq!(out.value, Some(V2Value::String("23.45".into())));
        assert_eq!(out.matched_index, Some(3));

        // require: one + 多命中（无显式 take/occurrence）-> anchor_ambiguous
        let amb = V2SelectSpec {
            require: Some(V2SelectRequire::One),
            ..spec.clone()
        };
        assert_eq!(
            exec_select(&amb, &items, &frame, &ctx, &mut b, |_, _, _| Ok(true), None).unwrap_err(),
            StepAbort::Reason {
                code: ReasonCode::AnchorAmbiguous,
                text: None
            }
        );

        // afterIndexMissing: start vs reject
        let start_miss = V2SelectSpec {
            after_index: Some(V2AfterIndex::Var(root("missing_idx"))),
            after_index_missing: V2AfterIndexMissing::Start,
            anchor: Some(V2Anchor::Index {
                at: V2AnchorAt::Index(0),
            }),
            ..base_select()
        };
        assert_eq!(
            exec_select(
                &start_miss,
                &items,
                &frame,
                &ctx,
                &mut b,
                |_, _, _| Ok(true),
                None
            )
            .unwrap()
            .value,
            Some(V2Value::String("头部".into()))
        );
        let rej_miss = V2SelectSpec {
            after_index_missing: V2AfterIndexMissing::Reject,
            ..start_miss
        };
        assert_eq!(
            exec_select(
                &rej_miss,
                &items,
                &frame,
                &ctx,
                &mut b,
                |_, _, _| Ok(true),
                None
            )
            .unwrap()
            .value,
            Some(V2Value::Missing)
        );
    }

    #[test]
    fn offset_without_anchor_and_label_anchor_occurrence_b1_b2() {
        let frame = BTreeMap::new();
        let ctx = V2RuntimeCtx::default();
        let abc: Vec<V2Value> = ["A", "B", "C"]
            .into_iter()
            .map(|s| V2Value::String(s.into()))
            .collect();

        // B1：[A,B,C]、offset=-1、take=first -> b=0, target=-1 -> missing
        let mut b = Budget::new_event();
        let neg_first = V2SelectSpec {
            offset: Some(-1),
            ..base_select()
        };
        assert_eq!(
            exec_select(
                &neg_first,
                &abc,
                &frame,
                &ctx,
                &mut b,
                |_, _, _| Ok(true),
                None
            )
            .unwrap()
            .value,
            Some(V2Value::Missing)
        );
        // B1：[A,B,C]、offset=+1、take=last -> b=2, target=3 -> missing
        let pos_last = V2SelectSpec {
            offset: Some(1),
            take: Some(V2SelectTake::Last),
            ..base_select()
        };
        assert_eq!(
            exec_select(
                &pos_last,
                &abc,
                &frame,
                &ctx,
                &mut b,
                |_, _, _| Ok(true),
                None
            )
            .unwrap()
            .value,
            Some(V2Value::Missing)
        );
        // B1：[A,B,C]、occurrence=2、offset=-1 -> b=1, target=0 -> A
        let occ_off = V2SelectSpec {
            occurrence: Some(2),
            offset: Some(-1),
            ..base_select()
        };
        assert_eq!(
            exec_select(
                &occ_off,
                &abc,
                &frame,
                &ctx,
                &mut b,
                |_, _, _| Ok(true),
                None
            )
            .unwrap()
            .value,
            Some(V2Value::String("A".into()))
        );

        // B2：标签命中 2 次，其中第 1 次在末尾无 next ->
        // require: one 仍判 AnchorAmbiguous；take: first 取第 1 个命中并因越界返回 Missing；occurrence: 2 取第 2 个命中
        let label_items: Vec<V2Value> = ["标签", "值1", "标签"]
            .into_iter()
            .map(|s| V2Value::String(s.into()))
            .collect();
        let lbl_one = V2SelectSpec {
            anchor: Some(V2Anchor::Label {
                label: "标签".into(),
                dir: V2AnchorDir::Next,
                offset: None,
            }),
            require: Some(V2SelectRequire::One),
            ..base_select()
        };
        assert_eq!(
            exec_select(
                &lbl_one,
                &label_items,
                &frame,
                &ctx,
                &mut b,
                |_, _, _| Ok(true),
                None
            )
            .unwrap_err(),
            StepAbort::Reason {
                code: ReasonCode::AnchorAmbiguous,
                text: None
            }
        );
        // 第 1 个命中在 index 0（有值 "值1"），第 2 个命中在 index 2（越界 -> Missing）
        let lbl_occ2 = V2SelectSpec {
            anchor: Some(V2Anchor::Label {
                label: "标签".into(),
                dir: V2AnchorDir::Next,
                offset: None,
            }),
            occurrence: Some(2),
            ..base_select()
        };
        assert_eq!(
            exec_select(
                &lbl_occ2,
                &label_items,
                &frame,
                &ctx,
                &mut b,
                |_, _, _| Ok(true),
                None
            )
            .unwrap()
            .value,
            Some(V2Value::Missing)
        );
    }

    #[test]
    fn stress_1024_a11y_nodes_and_take_all_256_limit() {
        let items: Vec<V2Value> = (0..1024)
            .map(|i| {
                if i % 4 == 0 {
                    V2Value::String(format!("{i}.50"))
                } else {
                    V2Value::String(format!("节点{i}"))
                }
            })
            .collect();
        let frame = BTreeMap::new();
        let ctx = V2RuntimeCtx::default();

        // 1024 节点 + dotTwo 筛选共 256 个命中：恰等于 MAX_TAKE_ALL，在 10k 规则预算内成功
        let mut b = Budget::new_event();
        let spec_256 = V2SelectSpec {
            where_clause: Some(V2Where::Kind(V2WhereKind::DotTwo)),
            take: Some(V2SelectTake::All),
            ..base_select()
        };
        let ok = exec_select(
            &spec_256,
            &items,
            &frame,
            &ctx,
            &mut b,
            |_, _, _| Ok(true),
            None,
        )
        .unwrap();
        match ok.value.unwrap() {
            V2Value::Array(arr) => assert_eq!(arr.len(), MAX_TAKE_ALL),
            other => panic!("expected Array, got {other:?}"),
        }
        assert!(b.rule_used < crate::v2::budget::BUDGET_RULE);

        // 257 个命中 -> budget_exceeded（不截断）
        let mut items_257 = items;
        items_257.push(V2Value::String("9999.99".into()));
        let mut b2 = Budget::new_event();
        let err = exec_select(
            &spec_256,
            &items_257,
            &frame,
            &ctx,
            &mut b2,
            |_, _, _| Ok(true),
            None,
        )
        .unwrap_err();
        assert_eq!(
            err,
            StepAbort::Reason {
                code: ReasonCode::BudgetExceeded,
                text: None
            }
        );
        assert!(b2.exceeded_any);
    }

    #[test]
    fn label_anchor_participating_lines_include_label_and_value_b2() {
        let items = vec![
            V2Value::String("订单标题".into()),
            V2Value::String("商户名称".into()),
            V2Value::String("星巴克".into()),
        ];
        let spec = V2SelectSpec {
            anchor: Some(V2Anchor::Label {
                label: "商户名称".into(),
                dir: V2AnchorDir::NextNonEmpty,
                offset: None,
            }),
            ..base_select()
        };
        let frame = BTreeMap::new();
        let ctx = V2RuntimeCtx::default();
        let mut b = Budget::new_event();
        let out = exec_select(
            &spec,
            &items,
            &frame,
            &ctx,
            &mut b,
            |_, _, _| Ok(true),
            None,
        )
        .unwrap();
        assert_eq!(out.value, Some(V2Value::String("星巴克".into())));
        assert_eq!(out.matched_index, Some(2));
        // 标签行(1)与值行(2)均须计入 participating_lines
        assert_eq!(out.participating_lines, vec![1, 2]);
    }

    #[test]
    fn ocr_anchor_participating_lines_and_matched_index_b2r() {
        let items = vec![
            V2Value::String("标签".into()),
            V2Value::String("右1".into()),
            V2Value::String("右2".into()),
        ];
        let spec = V2SelectSpec {
            anchor: Some(V2Anchor::Ocr {
                ocr: V2OcrAnchorKind::SameRowRight,
                reference: crate::v2::ir::V2IndexOrVar::Lit(0),
                terminal: None,
            }),
            ..base_select()
        };
        let frame = BTreeMap::new();
        let ctx = V2RuntimeCtx::default();
        let mut b = Budget::new_event();
        let mut cb = |_: V2OcrAnchorKind,
                      idx: i64,
                      _: Option<&V2When>,
                      _: &mut Budget|
         -> Result<Option<(usize, Vec<usize>, String)>, BudgetScope> {
            let u = usize::try_from(idx).unwrap();
            Ok(Some((u, vec![u, 1, 2], "右1 右2".into())))
        };
        let out = exec_select(
            &spec,
            &items,
            &frame,
            &ctx,
            &mut b,
            |_, _, _| Ok(true),
            Some(&mut cb),
        )
        .unwrap();
        assert_eq!(out.value, Some(V2Value::String("右1 右2".into())));
        assert_eq!(out.matched_index, Some(0));
        assert_eq!(out.participating_lines, vec![0, 1, 2]);

        // missing ref -> None，不写入 participating_lines
        let spec_missing = V2SelectSpec {
            anchor: Some(V2Anchor::Ocr {
                ocr: V2OcrAnchorKind::NextLineBelow,
                reference: crate::v2::ir::V2IndexOrVar::Var(root("no_such_var")),
                terminal: None,
            }),
            required: false,
            ..base_select()
        };
        let mut b2 = Budget::new_event();
        let mut cb_none = |_: V2OcrAnchorKind,
                           _: i64,
                           _: Option<&V2When>,
                           _: &mut Budget|
         -> Result<Option<(usize, Vec<usize>, String)>, BudgetScope> {
            panic!("should not invoke callback when ref is missing");
        };
        let out_m = exec_select(
            &spec_missing,
            &items,
            &frame,
            &ctx,
            &mut b2,
            |_, _, _| Ok(true),
            Some(&mut cb_none),
        )
        .unwrap();
        assert_eq!(out_m.value, Some(V2Value::Missing));
        assert_eq!(out_m.matched_index, None);
        assert!(out_m.participating_lines.is_empty());
    }

    #[test]
    fn ocr_lines_index_and_label_anchors_return_string_b2() {
        let mk_ocr = |t: &str| {
            V2Value::Record(Box::new(V2Record::OcrLine {
                text: t.into(),
                left: 0,
                top: 0,
                right: 100,
                bottom: 20,
                conf_permille: 900,
            }))
        };
        let items = vec![mk_ocr("交易单号"), mk_ocr("  "), mk_ocr("ORD987654")];
        let frame = BTreeMap::new();
        let ctx = V2RuntimeCtx::default();

        // 无 anchor 保持返回 OcrLine 记录
        let spec_no_anchor = V2SelectSpec {
            anchor: None,
            ..base_select()
        };
        let mut b0 = Budget::new_event();
        let out0 = exec_select(
            &spec_no_anchor,
            &items,
            &frame,
            &ctx,
            &mut b0,
            |_, _, _| Ok(true),
            None,
        )
        .unwrap();
        assert!(matches!(
            out0.value,
            Some(V2Value::Record(r)) if matches!(r.as_ref(), V2Record::OcrLine { .. })
        ));

        // Index anchor 在 ocr.lines 上返回 V2Value::String(text)
        let spec_idx = V2SelectSpec {
            anchor: Some(V2Anchor::Index {
                at: V2AnchorAt::Index(2),
            }),
            ..base_select()
        };
        let mut b1 = Budget::new_event();
        let out1 = exec_select(
            &spec_idx,
            &items,
            &frame,
            &ctx,
            &mut b1,
            |_, _, _| Ok(true),
            None,
        )
        .unwrap();
        assert_eq!(out1.value, Some(V2Value::String("ORD987654".into())));
        assert_eq!(out1.matched_index, Some(2));
        assert_eq!(out1.participating_lines, vec![2]);

        // Label anchor（NextNonEmpty / Next / Prev）在 ocr.lines 上返回 V2Value::String(text)，且参与行含标签与值行
        let spec_lbl = V2SelectSpec {
            anchor: Some(V2Anchor::Label {
                label: "交易单号".into(),
                dir: V2AnchorDir::NextNonEmpty,
                offset: None,
            }),
            ..base_select()
        };
        let mut b2 = Budget::new_event();
        let out2 = exec_select(
            &spec_lbl,
            &items,
            &frame,
            &ctx,
            &mut b2,
            |_, _, _| Ok(true),
            None,
        )
        .unwrap();
        assert_eq!(out2.value, Some(V2Value::String("ORD987654".into())));
        assert_eq!(out2.matched_index, Some(2));
        assert_eq!(out2.participating_lines, vec![0, 2]);

        let spec_prev = V2SelectSpec {
            anchor: Some(V2Anchor::Label {
                label: "ORD987654".into(),
                dir: V2AnchorDir::Prev,
                offset: None,
            }),
            ..base_select()
        };
        let mut b3 = Budget::new_event();
        let out3 = exec_select(
            &spec_prev,
            &items,
            &frame,
            &ctx,
            &mut b3,
            |_, _, _| Ok(true),
            None,
        )
        .unwrap();
        assert_eq!(out3.value, Some(V2Value::String("  ".into())));
        assert_eq!(out3.matched_index, Some(1));
        assert_eq!(out3.participating_lines, vec![2, 1]);
    }
}
