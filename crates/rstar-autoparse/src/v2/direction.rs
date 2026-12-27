//! rule-pack-v2 P6 `direction` 原语：5 种策略（`sign`/`tokenScan`/`fixed`/`page`/`ocr`）（规范 §6.6 / §8.2）。

#![allow(dead_code)]

use crate::v2::budget::{Budget, ReasonCode};
use crate::v2::ir::{
    V2CompiledDefs, V2DefValue, V2DirectionConflict, V2DirectionOnMissing, V2DirectionSpec,
    V2DirectionStrategy, V2DirectionTarget, V2StringListRef, V2TokenListRef,
};
use crate::v2::transform::trim_ascii;
use crate::v2::value::{StepAbort, V2Value};
use crate::PageKind;

/// §8.2 冻结英文整行否定守卫词表（19 词）。
pub(crate) const NEGATION_TOKENS: &[&str] = &[
    "not",
    "no",
    "never",
    "unpaid",
    "unreceived",
    "failed",
    "fail",
    "failure",
    "pending",
    "waiting",
    "cancelled",
    "canceled",
    "refunded",
    "refund",
    "declined",
    "expired",
    "closed",
    "void",
    "voided",
];

/// §8.2 冻结泛化支出锚点。
pub(crate) const GENERIC_EXPENSE_ANCHORS: &[&str] = &["交易成功"];

fn resolve_str_list(r: Option<&V2StringListRef>, defs: &V2CompiledDefs) -> Vec<String> {
    match r {
        Some(V2StringListRef::Inline(items)) => items.clone(),
        Some(V2StringListRef::ValueRef(key)) => match defs.values.get(key) {
            Some(V2DefValue::StringArray(items)) => items.clone(),
            _ => Vec::new(),
        },
        None => Vec::new(),
    }
}

fn resolve_token_list(r: Option<&V2TokenListRef>, defs: &V2CompiledDefs) -> Vec<String> {
    match r {
        Some(V2TokenListRef::Inline(items)) => items.clone(),
        Some(V2TokenListRef::TableRef(key)) => defs
            .tables
            .get(key)
            .map(|t| t.entries.iter().map(|(k, _)| k.clone()).collect())
            .unwrap_or_default(),
        None => Vec::new(),
    }
}

fn handle_missing(
    spec: &V2DirectionSpec,
    code: ReasonCode,
) -> Result<V2DirectionTarget, StepAbort> {
    match spec.on_missing {
        V2DirectionOnMissing::Default => spec
            .default_target
            .ok_or(StepAbort::Reason { code, text: None }),
        V2DirectionOnMissing::Reject => Err(StepAbort::Reason { code, text: None }),
    }
}

fn tokenize_ascii_lower(text: &str) -> Vec<String> {
    let mut tokens = Vec::new();
    let mut cur = String::new();
    for ch in text.chars() {
        if ch.is_ascii_alphanumeric() {
            cur.push(ch.to_ascii_lowercase());
        } else if !cur.is_empty() {
            tokens.push(std::mem::take(&mut cur));
        }
    }
    if !cur.is_empty() {
        tokens.push(cur);
    }
    tokens
}

fn ocr_line_matches(text: &str, phrase: &str, english: bool) -> bool {
    if !english {
        return text.contains(phrase);
    }
    let hay = tokenize_ascii_lower(text);
    if hay.iter().any(|t| NEGATION_TOKENS.iter().any(|n| t == n)) {
        return false;
    }
    let ndl = tokenize_ascii_lower(phrase);
    !ndl.is_empty() && hay.len() >= ndl.len() && hay.windows(ndl.len()).any(|w| w == ndl)
}

/// §8.2 `resolve_direction_rule` 自包含冻结实现（供 I4/I5 与 P6 `direction(strategy:"ocr")` 调用）。
///
/// B4：支持 `excluded` 与可选 `order`（几何遍历序），跳过被排除行且 `lines_hit` 返回原始行下标。
pub(crate) fn resolve_direction_ocr(
    texts: &[String],
    excluded: &[bool],
    order: Option<&[usize]>,
    expense_anchors: &[&str],
    income_anchors: &[&str],
    english: bool,
    explicit_sign: Option<&str>,
    budget: &mut Budget,
) -> Result<(V2DirectionTarget, Vec<usize>), StepAbort> {
    let mut expense_strong = false;
    let mut expense_generic = false;
    let mut income = false;
    let mut lines_hit = Vec::new();

    let default_order: Vec<usize>;
    let iter_order: &[usize] = match order {
        Some(o) => o,
        None => {
            default_order = (0..texts.len()).collect();
            &default_order
        }
    };

    for &idx in iter_order {
        if excluded.get(idx).copied().unwrap_or(false) {
            continue;
        }
        let Some(text) = texts.get(idx) else {
            continue;
        };
        budget.charge(1).map_err(StepAbort::Budget)?;
        let mut hit = false;
        for anchor in expense_anchors {
            if ocr_line_matches(text, anchor, english) {
                if GENERIC_EXPENSE_ANCHORS.contains(anchor) {
                    expense_generic = true;
                } else {
                    expense_strong = true;
                }
                hit = true;
            }
        }
        for anchor in income_anchors {
            if ocr_line_matches(text, anchor, english) {
                income = true;
                hit = true;
            }
        }
        if hit {
            lines_hit.push(idx);
        }
    }

    let dir = match explicit_sign {
        Some("minus") => {
            if english && income {
                return Err(StepAbort::Reason {
                    code: ReasonCode::DirectionAmbiguous,
                    text: None,
                });
            }
            V2DirectionTarget::Expense
        }
        Some("plus") => {
            if english && expense_strong {
                return Err(StepAbort::Reason {
                    code: ReasonCode::DirectionAmbiguous,
                    text: None,
                });
            }
            V2DirectionTarget::Income
        }
        _ => {
            if expense_strong && income {
                return Err(StepAbort::Reason {
                    code: ReasonCode::DirectionAmbiguous,
                    text: None,
                });
            }
            if expense_strong {
                V2DirectionTarget::Expense
            } else if income {
                V2DirectionTarget::Income
            } else if expense_generic {
                V2DirectionTarget::Expense
            } else {
                return Err(StepAbort::Reason {
                    code: ReasonCode::DirectionAmbiguous,
                    text: None,
                });
            }
        }
    };
    Ok((dir, lines_hit))
}

/// OCR 方向上下文（`strategy == "ocr"` 时由调用方提供锚点、行文本、排除表与几何序）。
#[derive(Debug, Clone, Default)]
pub(crate) struct OcrDirectionCtx<'a> {
    pub(crate) ordered_texts: &'a [String],
    pub(crate) excluded: &'a [bool],
    pub(crate) order: Option<&'a [usize]>,
    pub(crate) expense_anchors: &'a [&'a str],
    pub(crate) income_anchors: &'a [&'a str],
    pub(crate) english: bool,
}

/// P6 `direction` 执行结果。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct DirectionOutput {
    pub(crate) target: V2DirectionTarget,
    pub(crate) participating_lines: Vec<usize>,
}

/// 执行 P6 `direction` 步骤（全部 5 种策略）。
pub(crate) fn exec_direction(
    spec: &V2DirectionSpec,
    source_val: Option<&V2Value>,
    page_kind: PageKind,
    defs: &V2CompiledDefs,
    ocr_ctx: Option<&OcrDirectionCtx<'_>>,
    budget: &mut Budget,
) -> Result<DirectionOutput, StepAbort> {
    match spec.strategy {
        V2DirectionStrategy::Fixed => {
            budget.charge(1).map_err(StepAbort::Budget)?;
            let target = spec.target.ok_or(StepAbort::Reason {
                code: ReasonCode::DirectionMissing,
                text: None,
            })?;
            Ok(DirectionOutput {
                target,
                participating_lines: Vec::new(),
            })
        }
        V2DirectionStrategy::Page => {
            budget.charge(1).map_err(StepAbort::Budget)?;
            let target = match page_kind {
                PageKind::PaySuccess => V2DirectionTarget::Expense,
                PageKind::ReceiveSuccess => V2DirectionTarget::Income,
                PageKind::TransferSuccess => V2DirectionTarget::Transfer,
                PageKind::BillDetail | PageKind::Unknown => {
                    return handle_missing(spec, ReasonCode::DirectionMissing).map(|t| {
                        DirectionOutput {
                            target: t,
                            participating_lines: Vec::new(),
                        }
                    });
                }
            };
            Ok(DirectionOutput {
                target,
                participating_lines: Vec::new(),
            })
        }
        V2DirectionStrategy::Sign => {
            budget.charge(1).map_err(StepAbort::Budget)?;
            let first = match source_val {
                Some(V2Value::String(s)) => s.chars().find(|c| !c.is_whitespace()),
                _ => None,
            };
            let target = match first {
                Some('-' | '−' | '－') => V2DirectionTarget::Expense,
                Some('+' | '＋') => V2DirectionTarget::Income,
                _ => handle_missing(spec, ReasonCode::DirectionMissing)?,
            };
            Ok(DirectionOutput {
                target,
                participating_lines: Vec::new(),
            })
        }
        V2DirectionStrategy::TokenScan => {
            let Some(V2Value::Array(items)) = source_val else {
                let target = handle_missing(spec, ReasonCode::DirectionMissing)?;
                return Ok(DirectionOutput {
                    target,
                    participating_lines: Vec::new(),
                });
            };
            let tokens = spec.tokens.as_ref();
            let exp_toks = resolve_token_list(tokens.and_then(|t| t.expense.as_ref()), defs);
            let inc_toks = resolve_token_list(tokens.and_then(|t| t.income.as_ref()), defs);
            let trf_toks = resolve_token_list(tokens.and_then(|t| t.transfer.as_ref()), defs);
            let skip_labels = resolve_str_list(spec.skip_labels.as_ref(), defs);
            let skip_nodes = resolve_str_list(spec.skip_nodes.as_ref(), defs);

            let mut hits: Vec<V2DirectionTarget> = Vec::new();
            let mut skip_next_non_empty = false;
            for item in items {
                budget.charge(1).map_err(StepAbort::Budget)?;
                let V2Value::String(raw) = item else {
                    continue;
                };
                if skip_next_non_empty {
                    if !trim_ascii(raw).is_empty() {
                        skip_next_non_empty = false;
                    }
                    continue;
                }
                if skip_nodes.iter().any(|k| raw.contains(k.as_str())) {
                    continue;
                }
                let trimmed = trim_ascii(raw);
                if skip_labels.iter().any(|l| l == trimmed) {
                    if spec.skip_values_of_labels {
                        skip_next_non_empty = true;
                    }
                    continue;
                }
                for (toks, dir) in [
                    (&exp_toks, V2DirectionTarget::Expense),
                    (&inc_toks, V2DirectionTarget::Income),
                    (&trf_toks, V2DirectionTarget::Transfer),
                ] {
                    if toks.iter().any(|k| raw.contains(k.as_str())) {
                        hits.push(dir);
                    }
                }
            }
            let mut distinct = Vec::new();
            for &d in &hits {
                if !distinct.contains(&d) {
                    distinct.push(d);
                }
            }
            let target = match distinct.as_slice() {
                [] => handle_missing(spec, ReasonCode::DirectionMissing)?,
                [only] => *only,
                _ => match spec.conflict {
                    V2DirectionConflict::Reject => {
                        return Err(StepAbort::Reason {
                            code: ReasonCode::DirectionConflict,
                            text: None,
                        });
                    }
                    V2DirectionConflict::First => hits[0],
                    V2DirectionConflict::Last => hits[hits.len() - 1],
                },
            };
            Ok(DirectionOutput {
                target,
                participating_lines: Vec::new(),
            })
        }
        V2DirectionStrategy::Ocr => {
            let sign_str = match source_val {
                Some(V2Value::String(s)) => Some(s.as_str()),
                _ => None,
            };
            if let Some(ctx) = ocr_ctx {
                let (target, participating_lines) = resolve_direction_ocr(
                    ctx.ordered_texts,
                    ctx.excluded,
                    ctx.order,
                    ctx.expense_anchors,
                    ctx.income_anchors,
                    ctx.english,
                    sign_str,
                    budget,
                )?;
                return Ok(DirectionOutput {
                    target,
                    participating_lines,
                });
            }
            budget.charge(1).map_err(StepAbort::Budget)?;
            // 无几何上下文时仅依据显式符号判定（供单步独立求值）。
            let target = match sign_str {
                Some("minus") => V2DirectionTarget::Expense,
                Some("plus") => V2DirectionTarget::Income,
                _ => {
                    return Err(StepAbort::Reason {
                        code: ReasonCode::DirectionAmbiguous,
                        text: None,
                    });
                }
            };
            Ok(DirectionOutput {
                target,
                participating_lines: Vec::new(),
            })
        }
    }
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
mod tests {
    use super::*;
    use crate::v2::ir::V2DirectionTokens;

    fn base_spec(strategy: V2DirectionStrategy) -> V2DirectionSpec {
        V2DirectionSpec {
            as_name: "dir".into(),
            strategy,
            target: None,
            source: None,
            tokens: None,
            skip_labels: None,
            skip_values_of_labels: true,
            skip_nodes: None,
            conflict: V2DirectionConflict::Reject,
            on_missing: V2DirectionOnMissing::Reject,
            default_target: None,
        }
    }

    #[test]
    fn sign_fixed_page_and_token_scan() {
        let defs = V2CompiledDefs::default();
        let mut b = Budget::new_event();

        let sign_spec = base_spec(V2DirectionStrategy::Sign);
        assert_eq!(
            exec_direction(
                &sign_spec,
                Some(&V2Value::String(" －12.00".into())),
                PageKind::Unknown,
                &defs,
                None,
                &mut b
            )
            .unwrap()
            .target,
            V2DirectionTarget::Expense
        );
        assert_eq!(
            exec_direction(
                &sign_spec,
                Some(&V2Value::String("+5.00".into())),
                PageKind::Unknown,
                &defs,
                None,
                &mut b
            )
            .unwrap()
            .target,
            V2DirectionTarget::Income
        );

        let fixed = V2DirectionSpec {
            target: Some(V2DirectionTarget::Transfer),
            ..base_spec(V2DirectionStrategy::Fixed)
        };
        assert_eq!(
            exec_direction(&fixed, None, PageKind::Unknown, &defs, None, &mut b)
                .unwrap()
                .target,
            V2DirectionTarget::Transfer
        );

        let page = base_spec(V2DirectionStrategy::Page);
        assert_eq!(
            exec_direction(&page, None, PageKind::ReceiveSuccess, &defs, None, &mut b)
                .unwrap()
                .target,
            V2DirectionTarget::Income
        );

        // tokenScan: skipLabels 跳过标签与其后首个非空值节点
        let scan = V2DirectionSpec {
            tokens: Some(V2DirectionTokens {
                expense: Some(V2TokenListRef::Inline(vec!["付款".into()])),
                income: Some(V2TokenListRef::Inline(vec!["收款".into()])),
                transfer: None,
            }),
            skip_labels: Some(V2StringListRef::Inline(vec!["收款方".into()])),
            skip_values_of_labels: true,
            ..base_spec(V2DirectionStrategy::TokenScan)
        };
        let nodes = V2Value::Array(vec![
            V2Value::String("收款方".into()),
            V2Value::String("收款小店".into()),
            V2Value::String("付款成功".into()),
        ]);
        assert_eq!(
            exec_direction(&scan, Some(&nodes), PageKind::Unknown, &defs, None, &mut b)
                .unwrap()
                .target,
            V2DirectionTarget::Expense
        );

        // tokenScan conflict: reject vs first vs last
        let dual = V2Value::Array(vec![
            V2Value::String("付款".into()),
            V2Value::String("收款".into()),
        ]);
        assert_eq!(
            exec_direction(&scan, Some(&dual), PageKind::Unknown, &defs, None, &mut b).unwrap_err(),
            StepAbort::Reason {
                code: ReasonCode::DirectionConflict,
                text: None
            }
        );
        let scan_first = V2DirectionSpec {
            conflict: V2DirectionConflict::First,
            ..scan.clone()
        };
        assert_eq!(
            exec_direction(
                &scan_first,
                Some(&dual),
                PageKind::Unknown,
                &defs,
                None,
                &mut b
            )
            .unwrap()
            .target,
            V2DirectionTarget::Expense
        );
        let scan_last = V2DirectionSpec {
            conflict: V2DirectionConflict::Last,
            ..scan
        };
        assert_eq!(
            exec_direction(
                &scan_last,
                Some(&dual),
                PageKind::Unknown,
                &defs,
                None,
                &mut b
            )
            .unwrap()
            .target,
            V2DirectionTarget::Income
        );
    }

    #[test]
    fn ocr_direction_negation_guard_excluded_and_table_driven_n7() {
        let mut b = Budget::new_event();
        let texts = vec!["Payment Failed".to_string(), "Payment Received".to_string()];
        let err = resolve_direction_ocr(
            &texts,
            &[],
            None,
            &["Payment Successful"],
            &["Payment Received"],
            true,
            Some("minus"),
            &mut b,
        )
        .unwrap_err();
        assert_eq!(
            err,
            StepAbort::Reason {
                code: ReasonCode::DirectionAmbiguous,
                text: None
            }
        );
        // 英文显式 plus + expense_strong 歧义
        let exp_texts = vec!["Payment Successful".to_string()];
        assert_eq!(
            resolve_direction_ocr(
                &exp_texts,
                &[],
                None,
                &["Payment Successful"],
                &["Payment Received"],
                true,
                Some("plus"),
                &mut b,
            )
            .unwrap_err(),
            StepAbort::Reason {
                code: ReasonCode::DirectionAmbiguous,
                text: None
            }
        );
        // B4：excluded 行不参与方向判定，order 下标原样返回
        let zh_texts = vec![
            "交易成功".to_string(), // 被排除备注行
            "已到账".to_string(),   // 原始 index 1
        ];
        let excluded = [true, false];
        let order = [1usize, 0usize];
        let (dir, lines) = resolve_direction_ocr(
            &zh_texts,
            &excluded,
            Some(&order),
            &["交易成功", "支付成功"],
            &["已到账", "收款成功"],
            false,
            None,
            &mut b,
        )
        .unwrap();
        assert_eq!(dir, V2DirectionTarget::Income);
        assert_eq!(lines, vec![1]);
        // 中文 strong expense 优先于 generic，None 冲突 -> Ambiguous
        let zh_strong = vec!["支付成功".to_string(), "交易成功".to_string()];
        let (d2, l2) = resolve_direction_ocr(
            &zh_strong,
            &[],
            None,
            &["支付成功", "交易成功"],
            &["已到账"],
            false,
            None,
            &mut b,
        )
        .unwrap();
        assert_eq!(d2, V2DirectionTarget::Expense);
        assert_eq!(l2, vec![0, 1]);
        let zh_conflict = vec!["支付成功".to_string(), "已到账".to_string()];
        assert_eq!(
            resolve_direction_ocr(
                &zh_conflict,
                &[],
                None,
                &["支付成功"],
                &["已到账"],
                false,
                None,
                &mut b,
            )
            .unwrap_err(),
            StepAbort::Reason {
                code: ReasonCode::DirectionAmbiguous,
                text: None
            }
        );
        // 否定守卫：Payment Failed 不命中英文正向锚点
        let guarded = vec![
            "Payment Failed".to_string(),
            "Payment Successful".to_string(),
        ];
        let (dir, lines) = resolve_direction_ocr(
            &guarded,
            &[],
            None,
            &["Payment Successful"],
            &["Payment Received"],
            true,
            None,
            &mut b,
        )
        .unwrap();
        assert_eq!(dir, V2DirectionTarget::Expense);
        assert_eq!(lines, vec![1]);
    }
}
