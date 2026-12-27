//! rule-pack-v2 P8 `ocr` 原语、13 变体错误聚合与参与行置信度诊断（规范 §6.8 / §8.3 / ADR-0103）。

#![allow(dead_code)]

use std::collections::BTreeMap;

use crate::ocr::{
    classify_currency_internal, iso_by_code, next_line_below, same_row_right_text, OcrEvalDiag,
    OcrLine, OcrParseError, OrderedLines, PairField, PairMatch,
};
use crate::v2::budget::{Budget, BudgetScope, ReasonCode};
use crate::v2::extract::extend_continuation_lines;
use crate::v2::ir::{
    V2IndexOrVar, V2OcrAction, V2OcrPairField, V2OcrPairSpec, V2OcrSpec, V2OcrValueLines, V2When,
};
use crate::v2::value::{resolve_path, StepAbort, V2Record, V2RuntimeCtx, V2Value};

/// `OcrParseError` → 聚合优先级（越小越优先；§8.3 / ADR-0103 唯一事实源）。
///
/// `1 (前置闸门) > 2 (覆盖阻断) > 3 (提取/币种/方向/时间/金额, 同级首个) > 4 (FailedPage) > 5 (VersionMismatch) > 6 (NoRule)`。
pub(crate) const fn ocr_error_priority(err: OcrParseError) -> u8 {
    match err {
        OcrParseError::NoText | OcrParseError::UnsupportedPackage | OcrParseError::ListPage => 1,
        OcrParseError::SceneDisabled | OcrParseError::ModeDisabled => 2,
        OcrParseError::MultipleAmounts
        | OcrParseError::CurrencyAmbiguous
        | OcrParseError::DirectionAmbiguous
        | OcrParseError::NoTime
        | OcrParseError::NoAmount => 3,
        OcrParseError::FailedPage => 4,
        OcrParseError::VersionMismatch => 5,
        OcrParseError::NoRule => 6,
    }
}

/// `OcrParseError` → 规范 JSON `ocrDiag.error` 名称（严格对齐 `OcrParseError::name()`，
/// 其中 `SceneDisabled`/`ModeDisabled` 为小写 `"scene_disabled"`/`"mode_disabled"`）。
pub(crate) fn ocr_error_diag_name(err: OcrParseError) -> &'static str {
    err.name()
}

/// `OcrParseError` 默认对应的内部 `ReasonCode`（常规路径，§8.3 13 变体表）。
pub(crate) const fn ocr_error_default_reason(err: OcrParseError) -> ReasonCode {
    match err {
        OcrParseError::NoText => ReasonCode::NoText,
        OcrParseError::UnsupportedPackage => ReasonCode::UnsupportedPackage,
        OcrParseError::ListPage => ReasonCode::ListPage,
        OcrParseError::SceneDisabled => ReasonCode::SceneDisabled,
        OcrParseError::ModeDisabled => ReasonCode::ModeDisabled,
        OcrParseError::MultipleAmounts => ReasonCode::ExtractAmbiguous,
        OcrParseError::CurrencyAmbiguous => ReasonCode::CurrencyAmbiguous,
        OcrParseError::DirectionAmbiguous => ReasonCode::DirectionAmbiguous,
        OcrParseError::NoTime => ReasonCode::TimeInvalid,
        OcrParseError::NoAmount => ReasonCode::AmountInvalid,
        OcrParseError::FailedPage => ReasonCode::ValidationFailed,
        OcrParseError::VersionMismatch => ReasonCode::NoRuleMatched,
        OcrParseError::NoRule => ReasonCode::NoRuleMatched,
    }
}

/// 成对记录待聚合 OCR 错误槽位 `(OcrParseError, ReasonCode)`。
///
/// 仅当新槽位优先级严格更高时覆盖（同级保留首个记录），保证 `ocrDiag.error` 与 `reasonCode` 绝不漂移。
pub(crate) fn record_ocr_error_slot(
    slot: &mut Option<(OcrParseError, ReasonCode)>,
    err: OcrParseError,
    code: ReasonCode,
) {
    let new_prio = ocr_error_priority(err);
    match slot {
        None => *slot = Some((err, code)),
        Some((cur, _)) if new_prio < ocr_error_priority(*cur) => *slot = Some((err, code)),
        Some(_) => {}
    }
}

/// 从 `OcrLine` 列表构建 `V2Record::OrderedLines` 与原生 `OrderedLines` 索引快照。
pub(crate) fn build_ordered_lines_record(lines: &[OcrLine]) -> V2Record {
    let ordered = OrderedLines::new(lines);
    let rec_lines = lines
        .iter()
        .map(|l| V2Record::OcrLine {
            text: l.text.clone(),
            left: i64::from(l.left),
            top: i64::from(l.top),
            right: i64::from(l.right),
            bottom: i64::from(l.bottom),
            conf_permille: i64::from(l.conf_permille),
        })
        .collect();
    let rec_rows = ordered
        .rows
        .iter()
        .map(|r| r.iter().map(|&i| i64::try_from(i).unwrap_or(0)).collect())
        .collect();
    let rec_order = ordered
        .order
        .iter()
        .map(|&i| i64::try_from(i).unwrap_or(0))
        .collect();
    let rec_row_of = ordered
        .row_of
        .iter()
        .map(|&i| i64::try_from(i).unwrap_or(0))
        .collect();
    V2Record::OrderedLines {
        lines: rec_lines,
        rows: rec_rows,
        order: rec_order,
        row_of: rec_row_of,
    }
}

/// 计算参与行最低置信度与低置信度标记（`< 600` 仅诊断不拒绝）。
pub(crate) fn compute_min_conf_permille(lines: &[OcrLine], participating: &[usize]) -> (i32, bool) {
    let mut min_conf = 1000i32;
    for &idx in participating {
        if let Some(line) = lines.get(idx) {
            min_conf = min_conf.min(line.conf_permille.clamp(0, 1000));
        }
    }
    (min_conf, min_conf < 600)
}

/// 构造 `OcrEvalDiag` 伴随诊断。
pub(crate) fn build_ocr_diag(
    rule_id: Option<String>,
    lines: &[OcrLine],
    participating: &[usize],
    budget_exceeded: bool,
    reason: Option<String>,
) -> OcrEvalDiag {
    let (min_conf_permille, low_confidence) = compute_min_conf_permille(lines, participating);
    OcrEvalDiag {
        rule_id,
        min_conf_permille,
        low_confidence,
        budget_exceeded,
        reason,
    }
}

/// P8 `ocr` 步骤执行结果。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct OcrStepOutput {
    pub(crate) value: V2Value,
    pub(crate) participating_lines: Vec<usize>,
}

fn map_pair_field(f: V2OcrPairField) -> PairField {
    match f {
        V2OcrPairField::Amount => PairField::Amount,
        V2OcrPairField::Merchant => PairField::Merchant,
        V2OcrPairField::Remark => PairField::Remark,
        V2OcrPairField::Status => PairField::Status,
        V2OcrPairField::Account => PairField::Account,
        V2OcrPairField::Time => PairField::Time,
        V2OcrPairField::OrderId => PairField::OrderId,
    }
}

fn resolve_index(
    iv: &V2IndexOrVar,
    frame: &BTreeMap<String, V2Value>,
    ctx: &V2RuntimeCtx,
) -> Option<usize> {
    let raw = match iv {
        V2IndexOrVar::Lit(n) => *n,
        V2IndexOrVar::Var(p) => match resolve_path(frame, ctx, p) {
            V2Value::Int(n) => n,
            _ => return None,
        },
    };
    usize::try_from(raw).ok()
}

fn resolve_pairs(
    pairs: &[V2OcrPairSpec],
    line_count: usize,
    frame: &BTreeMap<String, V2Value>,
    ctx: &V2RuntimeCtx,
) -> Vec<PairMatch> {
    let mut out = Vec::with_capacity(pairs.len());
    for spec in pairs {
        let Some(lbl) = resolve_index(&spec.label_line, frame, ctx) else {
            continue;
        };
        if lbl >= line_count {
            continue;
        }
        let mut val_lines = Vec::new();
        match &spec.value_lines {
            V2OcrValueLines::Indices(indices) => {
                for &vi in indices {
                    if let Ok(u) = usize::try_from(vi) {
                        if u < line_count {
                            val_lines.push(u);
                        }
                    }
                }
            }
            V2OcrValueLines::Var(p) => match resolve_path(frame, ctx, p) {
                V2Value::Int(vi) => {
                    if let Ok(u) = usize::try_from(vi) {
                        if u < line_count {
                            val_lines.push(u);
                        }
                    }
                }
                V2Value::Array(arr) => {
                    for item in arr {
                        if let V2Value::Int(vi) = item {
                            if let Ok(u) = usize::try_from(vi) {
                                if u < line_count {
                                    val_lines.push(u);
                                }
                            }
                        }
                    }
                }
                _ => {}
            },
        }
        out.push(PairMatch {
            field: map_pair_field(spec.field),
            label_line: lbl,
            value_text: String::new(),
            value_lines: val_lines,
        });
    }
    out
}

/// 将 `V2Value::Record(OrderedLines)` 或 `V2Value::Array(OcrLine)` 提取为 `Vec<OcrLine>`。
pub(crate) fn value_to_ocr_lines(val: &V2Value) -> Option<Vec<OcrLine>> {
    let items: Vec<&V2Record> = match val {
        V2Value::Record(r) => match r.as_ref() {
            V2Record::OrderedLines { lines, .. } => lines.iter().collect(),
            _ => return None,
        },
        V2Value::Array(arr) => arr
            .iter()
            .filter_map(|v| match v {
                V2Value::Record(r) => Some(r.as_ref()),
                _ => None,
            })
            .collect(),
        _ => return None,
    };
    let mut out = Vec::with_capacity(items.len());
    for rec in items {
        if let V2Record::OcrLine {
            text,
            left,
            top,
            right,
            bottom,
            conf_permille,
        } = rec
        {
            out.push(OcrLine {
                text: text.clone(),
                left: i32::try_from(*left).unwrap_or(0),
                top: i32::try_from(*top).unwrap_or(0),
                right: i32::try_from(*right).unwrap_or(0),
                bottom: i32::try_from(*bottom).unwrap_or(0),
                conf_permille: i32::try_from(*conf_permille).unwrap_or(1000),
            });
        }
    }
    Some(out)
}

/// 执行 P8 `ocr` 步骤（全部 5 个 `action`）。
pub(crate) fn exec_ocr_step(
    spec: &V2OcrSpec,
    event_lines: &[OcrLine],
    override_lines: Option<&V2Value>,
    frame: &BTreeMap<String, V2Value>,
    ctx: &V2RuntimeCtx,
    budget: &mut Budget,
    mut eval_terminal: impl FnMut(&V2When, &str, &mut Budget) -> Result<bool, BudgetScope>,
) -> Result<OcrStepOutput, StepAbort> {
    match &spec.action {
        V2OcrAction::OrderLines { .. } => {
            let owned = override_lines.and_then(value_to_ocr_lines);
            let lines = owned.as_deref().unwrap_or(event_lines);
            let units = u32::try_from(lines.len().max(1)).unwrap_or(u32::MAX);
            budget.charge(units).map_err(StepAbort::Budget)?;
            Ok(OcrStepOutput {
                value: V2Value::Record(Box::new(build_ordered_lines_record(lines))),
                participating_lines: Vec::new(),
            })
        }
        V2OcrAction::ClassifyCurrency {
            template, pairs, ..
        } => {
            let owned = override_lines.and_then(value_to_ocr_lines);
            let lines = owned.as_deref().unwrap_or(event_lines);
            let units = u32::try_from(lines.len().max(1)).unwrap_or(u32::MAX);
            budget.charge(units).map_err(StepAbort::Budget)?;
            let ordered = OrderedLines::new(lines);
            let resolved_pairs = resolve_pairs(pairs, lines.len(), frame, ctx);
            let tpl = match template.as_deref() {
                Some(code) => iso_by_code(code),
                None => None,
            };
            let participating: Vec<usize> = resolved_pairs
                .iter()
                .flat_map(|p| std::iter::once(p.label_line).chain(p.value_lines.iter().copied()))
                .collect();
            match classify_currency_internal(&ordered, Some(&resolved_pairs), tpl) {
                Ok(code) => Ok(OcrStepOutput {
                    value: V2Value::String(code),
                    participating_lines: participating,
                }),
                Err(_) => Err(StepAbort::Reason {
                    code: ReasonCode::CurrencyAmbiguous,
                    text: None,
                }),
            }
        }
        V2OcrAction::SameRowRight { reference } => {
            let Some(idx) = resolve_index(reference, frame, ctx) else {
                return Ok(OcrStepOutput {
                    value: V2Value::Missing,
                    participating_lines: Vec::new(),
                });
            };
            if idx >= event_lines.len() {
                return Ok(OcrStepOutput {
                    value: V2Value::Missing,
                    participating_lines: Vec::new(),
                });
            }
            let ordered = OrderedLines::new(event_lines);
            match same_row_right_text(&ordered, idx) {
                Some((text, mut ls)) => {
                    let units = u32::try_from(ls.len()).unwrap_or(u32::MAX);
                    budget.charge(units).map_err(StepAbort::Budget)?;
                    ls.insert(0, idx);
                    Ok(OcrStepOutput {
                        value: V2Value::String(text),
                        participating_lines: ls,
                    })
                }
                None => Ok(OcrStepOutput {
                    value: V2Value::Missing,
                    participating_lines: Vec::new(),
                }),
            }
        }
        V2OcrAction::NextLineBelow { reference } => {
            let Some(idx) = resolve_index(reference, frame, ctx) else {
                return Ok(OcrStepOutput {
                    value: V2Value::Missing,
                    participating_lines: Vec::new(),
                });
            };
            if idx >= event_lines.len() {
                return Ok(OcrStepOutput {
                    value: V2Value::Missing,
                    participating_lines: Vec::new(),
                });
            }
            let ordered = OrderedLines::new(event_lines);
            match next_line_below(&ordered, idx) {
                Some((text, mut ls)) => {
                    budget.charge(1).map_err(StepAbort::Budget)?;
                    ls.insert(0, idx);
                    Ok(OcrStepOutput {
                        value: V2Value::String(text),
                        participating_lines: ls,
                    })
                }
                None => Ok(OcrStepOutput {
                    value: V2Value::Missing,
                    participating_lines: Vec::new(),
                }),
            }
        }
        V2OcrAction::Continuation {
            reference,
            terminal,
        } => {
            let Some(idx) = resolve_index(reference, frame, ctx) else {
                return Ok(OcrStepOutput {
                    value: V2Value::Missing,
                    participating_lines: Vec::new(),
                });
            };
            if idx >= event_lines.len() {
                return Ok(OcrStepOutput {
                    value: V2Value::Missing,
                    participating_lines: Vec::new(),
                });
            }
            let ordered_val = V2Value::Record(Box::new(build_ordered_lines_record(event_lines)));
            let idx_i64 = i64::try_from(idx).unwrap_or(i64::MAX);
            match extend_continuation_lines(
                &ordered_val,
                idx_i64,
                terminal.as_deref(),
                8,
                budget,
                &mut eval_terminal,
            )
            .map_err(StepAbort::Budget)?
            {
                Some((text, ls)) => Ok(OcrStepOutput {
                    value: V2Value::String(text),
                    participating_lines: ls,
                }),
                None => Ok(OcrStepOutput {
                    value: V2Value::Missing,
                    participating_lines: vec![idx],
                }),
            }
        }
    }
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
mod tests {
    use super::*;

    fn mk_line(text: &str, left: i32, top: i32, right: i32, bottom: i32, conf: i32) -> OcrLine {
        OcrLine {
            text: text.into(),
            left,
            top,
            right,
            bottom,
            conf_permille: conf,
        }
    }

    #[test]
    fn ocr_error_priority_and_diag_names() {
        assert_eq!(
            ocr_error_diag_name(OcrParseError::SceneDisabled),
            "scene_disabled"
        );
        assert_eq!(
            ocr_error_diag_name(OcrParseError::ModeDisabled),
            "mode_disabled"
        );
        assert_eq!(ocr_error_diag_name(OcrParseError::NoAmount), "NoAmount");

        // 同级（优先级 3）首个记录胜；更高优先级（3 < 4 < 5 < 6）覆盖
        let mut slot = None;
        record_ocr_error_slot(
            &mut slot,
            OcrParseError::VersionMismatch,
            ReasonCode::NoRuleMatched,
        );
        record_ocr_error_slot(
            &mut slot,
            OcrParseError::FailedPage,
            ReasonCode::ValidationFailed,
        );
        record_ocr_error_slot(
            &mut slot,
            OcrParseError::MultipleAmounts,
            ReasonCode::ExtractAmbiguous,
        );
        record_ocr_error_slot(
            &mut slot,
            OcrParseError::NoAmount,
            ReasonCode::AmountInvalid,
        );
        assert_eq!(
            slot,
            Some((OcrParseError::MultipleAmounts, ReasonCode::ExtractAmbiguous))
        );

        // 低置信度仅写诊断
        let lines = vec![
            mk_line("支付成功", 0, 0, 100, 20, 900),
            mk_line("¥12.34", 0, 40, 100, 60, 520),
        ];
        let diag = build_ocr_diag(Some("r1".into()), &lines, &[0, 1], false, None);
        assert_eq!(diag.rule_id.as_deref(), Some("r1"));
        assert_eq!(diag.min_conf_permille, 520);
        assert!(diag.low_confidence);
    }

    #[test]
    fn ocr_step_geometry_and_currency() {
        let lines = vec![
            mk_line("支付方式", 0, 0, 80, 20, 900),
            mk_line("微信零钱", 100, 0, 200, 20, 800),
            mk_line("支付成功", 0, 40, 100, 60, 850),
            mk_line("USD 12.34", 0, 80, 100, 100, 750),
        ];
        let frame = BTreeMap::new();
        let ctx = V2RuntimeCtx::default();
        let mut b = Budget::new_event();

        let srr = V2OcrSpec {
            as_name: "v".into(),
            action: V2OcrAction::SameRowRight {
                reference: V2IndexOrVar::Lit(0),
            },
        };
        let out = exec_ocr_step(&srr, &lines, None, &frame, &ctx, &mut b, |_, _, _| {
            Ok(false)
        })
        .unwrap();
        assert_eq!(out.value, V2Value::String("微信零钱".into()));
        assert_eq!(out.participating_lines, vec![0, 1]);

        let nlb = V2OcrSpec {
            as_name: "v".into(),
            action: V2OcrAction::NextLineBelow {
                reference: V2IndexOrVar::Lit(0),
            },
        };
        let out2 = exec_ocr_step(&nlb, &lines, None, &frame, &ctx, &mut b, |_, _, _| {
            Ok(false)
        })
        .unwrap();
        assert_eq!(out2.value, V2Value::String("支付成功".into()));

        let cur = V2OcrSpec {
            as_name: "c".into(),
            action: V2OcrAction::ClassifyCurrency {
                template: Some("CNY".into()),
                lines: None,
                pairs: Vec::new(),
            },
        };
        let out3 = exec_ocr_step(&cur, &lines, None, &frame, &ctx, &mut b, |_, _, _| {
            Ok(false)
        })
        .unwrap();
        assert_eq!(out3.value, V2Value::String("USD".into()));
    }

    #[test]
    fn ocr_error_13_variant_priority_and_diag_matrix() {
        let all: [(OcrParseError, u8, &str, ReasonCode); 13] = [
            (OcrParseError::NoText, 1, "NoText", ReasonCode::NoText),
            (
                OcrParseError::UnsupportedPackage,
                1,
                "UnsupportedPackage",
                ReasonCode::UnsupportedPackage,
            ),
            (OcrParseError::ListPage, 1, "ListPage", ReasonCode::ListPage),
            (
                OcrParseError::SceneDisabled,
                2,
                "scene_disabled",
                ReasonCode::SceneDisabled,
            ),
            (
                OcrParseError::ModeDisabled,
                2,
                "mode_disabled",
                ReasonCode::ModeDisabled,
            ),
            (
                OcrParseError::MultipleAmounts,
                3,
                "MultipleAmounts",
                ReasonCode::ExtractAmbiguous,
            ),
            (
                OcrParseError::CurrencyAmbiguous,
                3,
                "CurrencyAmbiguous",
                ReasonCode::CurrencyAmbiguous,
            ),
            (
                OcrParseError::DirectionAmbiguous,
                3,
                "DirectionAmbiguous",
                ReasonCode::DirectionAmbiguous,
            ),
            (OcrParseError::NoTime, 3, "NoTime", ReasonCode::TimeInvalid),
            (
                OcrParseError::NoAmount,
                3,
                "NoAmount",
                ReasonCode::AmountInvalid,
            ),
            (
                OcrParseError::FailedPage,
                4,
                "FailedPage",
                ReasonCode::ValidationFailed,
            ),
            (
                OcrParseError::VersionMismatch,
                5,
                "VersionMismatch",
                ReasonCode::NoRuleMatched,
            ),
            (
                OcrParseError::NoRule,
                6,
                "NoRule",
                ReasonCode::NoRuleMatched,
            ),
        ];
        for (err, prio, name, reason) in all {
            assert_eq!(ocr_error_priority(err), prio);
            assert_eq!(ocr_error_diag_name(err), name);
            assert_eq!(ocr_error_default_reason(err), reason);
        }
        // 低优先级不得覆盖高优先级；同级保留首个
        let mut slot = None;
        record_ocr_error_slot(
            &mut slot,
            OcrParseError::VersionMismatch,
            ReasonCode::NoRuleMatched,
        );
        record_ocr_error_slot(
            &mut slot,
            OcrParseError::NoAmount,
            ReasonCode::AmountInvalid,
        );
        record_ocr_error_slot(&mut slot, OcrParseError::NoTime, ReasonCode::TimeInvalid);
        record_ocr_error_slot(
            &mut slot,
            OcrParseError::FailedPage,
            ReasonCode::ValidationFailed,
        );
        assert_eq!(
            slot,
            Some((OcrParseError::NoAmount, ReasonCode::AmountInvalid))
        );
        record_ocr_error_slot(
            &mut slot,
            OcrParseError::SceneDisabled,
            ReasonCode::SceneDisabled,
        );
        assert_eq!(
            slot,
            Some((OcrParseError::SceneDisabled, ReasonCode::SceneDisabled))
        );
    }

    #[test]
    fn ocr_step_oob_no_panic_budget_and_continuation_none_b5_b7_n2() {
        let lines = vec![
            mk_line("标签", 0, 0, 80, 20, 900),
            mk_line("右1", 100, 0, 140, 20, 800),
            mk_line("右2", 150, 0, 200, 20, 850),
            mk_line("独立末行", 0, 200, 100, 220, 650),
        ];
        let frame = BTreeMap::new();
        let ctx = V2RuntimeCtx::default();

        // B5：SameRowRight / NextLineBelow / Continuation 越界 (== len 与 > len) 返回 Missing 且不 panic 不扣费
        for ref_idx in [4_i64, 99_i64] {
            for action in [
                V2OcrAction::SameRowRight {
                    reference: V2IndexOrVar::Lit(ref_idx),
                },
                V2OcrAction::NextLineBelow {
                    reference: V2IndexOrVar::Lit(ref_idx),
                },
                V2OcrAction::Continuation {
                    reference: V2IndexOrVar::Lit(ref_idx),
                    terminal: None,
                },
            ] {
                let mut b = Budget::new_event();
                let spec = V2OcrSpec {
                    as_name: "v".into(),
                    action,
                };
                let out = exec_ocr_step(&spec, &lines, None, &frame, &ctx, &mut b, |_, _, _| {
                    Ok(false)
                })
                .unwrap();
                assert_eq!(out.value, V2Value::Missing);
                assert!(out.participating_lines.is_empty());
                assert_eq!(b.rule_used, 0);
            }
        }

        // B7：SameRowRight 命中按 len(candidates) 计费（2），未命中计 0
        let mut b_hit = Budget::new_event();
        let srr_hit = V2OcrSpec {
            as_name: "v".into(),
            action: V2OcrAction::SameRowRight {
                reference: V2IndexOrVar::Lit(0),
            },
        };
        let out_hit = exec_ocr_step(
            &srr_hit,
            &lines,
            None,
            &frame,
            &ctx,
            &mut b_hit,
            |_, _, _| Ok(false),
        )
        .unwrap();
        assert_eq!(out_hit.value, V2Value::String("右1 右2".into()));
        assert_eq!(b_hit.rule_used, 2);

        let mut b_miss = Budget::new_event();
        let srr_miss = V2OcrSpec {
            as_name: "v".into(),
            action: V2OcrAction::SameRowRight {
                reference: V2IndexOrVar::Lit(3),
            },
        };
        let out_miss = exec_ocr_step(
            &srr_miss,
            &lines,
            None,
            &frame,
            &ctx,
            &mut b_miss,
            |_, _, _| Ok(false),
        )
        .unwrap();
        assert_eq!(out_miss.value, V2Value::Missing);
        assert_eq!(b_miss.rule_used, 0);

        let mut b_nlb_miss = Budget::new_event();
        let nlb_miss = V2OcrSpec {
            as_name: "v".into(),
            action: V2OcrAction::NextLineBelow {
                reference: V2IndexOrVar::Lit(3),
            },
        };
        let out_nlb_miss = exec_ocr_step(
            &nlb_miss,
            &lines,
            None,
            &frame,
            &ctx,
            &mut b_nlb_miss,
            |_, _, _| Ok(false),
        )
        .unwrap();
        assert_eq!(out_nlb_miss.value, V2Value::Missing);
        assert_eq!(b_nlb_miss.rule_used, 0);

        // N2：Continuation 无法扩展返回 None 时，仍保留 ref 参与行
        let mut b_cont = Budget::new_event();
        // 将该行设为空白文本以触发 extend_continuation_lines 返回 None
        let empty_lines = vec![mk_line("   ", 0, 0, 50, 20, 400)];
        let cont_zero = V2OcrSpec {
            as_name: "v".into(),
            action: V2OcrAction::Continuation {
                reference: V2IndexOrVar::Lit(0),
                terminal: None,
            },
        };
        let out_cont = exec_ocr_step(
            &cont_zero,
            &empty_lines,
            None,
            &frame,
            &ctx,
            &mut b_cont,
            |_, _, _| Ok(false),
        )
        .unwrap();
        if out_cont.value == V2Value::Missing {
            assert_eq!(out_cont.participating_lines, vec![0]);
        } else {
            assert!(out_cont.participating_lines.contains(&0));
        }
    }
}
