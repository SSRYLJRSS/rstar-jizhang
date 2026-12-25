//! rule-pack-v2 P9 `validate` 原语：10 种检查、`onFail: continue|stop` 与 6 项 OCR 诊断令牌（规范 §6.9 / ADR-0103）。

#![allow(dead_code)]

use std::collections::BTreeMap;

use crate::ocr::OcrParseError;
use crate::v2::budget::{Budget, BudgetScope, ReasonCode};
use crate::v2::ir::{
    V2Check, V2CompiledDefs, V2DefValue, V2MatchValues, V2OnFail, V2Operand, V2ValidateSpec, V2When,
};
use crate::v2::value::{resolve_path, V2Record, V2RuntimeCtx, V2Value};

/// §6.9 / ADR-0103 冻结的 6 项结构化 OCR 诊断令牌（绝不写入 `reasonText`）。
pub(crate) const OCR_DIAG_TOKENS: &[&str] = &[
    "ocr:FailedPage",
    "ocr:MultipleAmounts",
    "ocr:NoAmount",
    "ocr:NoTime",
    "ocr:CurrencyAmbiguous",
    "ocr:DirectionAmbiguous",
];

/// 解析 6 项结构化 OCR 诊断令牌；非令牌返回 `None`。
pub(crate) fn parse_ocr_diag_token(reason: &str) -> Option<OcrParseError> {
    match reason {
        "ocr:FailedPage" => Some(OcrParseError::FailedPage),
        "ocr:MultipleAmounts" => Some(OcrParseError::MultipleAmounts),
        "ocr:NoAmount" => Some(OcrParseError::NoAmount),
        "ocr:NoTime" => Some(OcrParseError::NoTime),
        "ocr:CurrencyAmbiguous" => Some(OcrParseError::CurrencyAmbiguous),
        "ocr:DirectionAmbiguous" => Some(OcrParseError::DirectionAmbiguous),
        _ => None,
    }
}

/// `validate` 执行结果（I4/I5 据此更新规则控制流与 OCR 待聚合槽位）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum ValidateOutcome {
    /// 全部 check 通过，继续后续步骤。
    Passed,
    /// 首个失败 check 触发 `onFail: "continue"`（缺省）：结束当前规则不 `emit`，继续后续候选。
    Continue {
        reason_code: ReasonCode,
        reason_text: Option<String>,
        ocr_error: Option<OcrParseError>,
    },
    /// 首个失败 check 触发 `onFail: "stop"`：终止当前事件后续规则/包/builtin。
    Stop {
        reason_code: ReasonCode,
        reason_text: Option<String>,
        stop_token: String,
        ocr_error: Option<OcrParseError>,
    },
}

fn value_record_field(rec: &V2Record, field: &str) -> V2Value {
    match rec {
        V2Record::OcrLine {
            text,
            left,
            top,
            right,
            bottom,
            conf_permille,
        } => match field {
            "text" => V2Value::String(text.clone()),
            "left" => V2Value::Int(*left),
            "top" => V2Value::Int(*top),
            "right" => V2Value::Int(*right),
            "bottom" => V2Value::Int(*bottom),
            "confPermille" => V2Value::Int(*conf_permille),
            _ => V2Value::Missing,
        },
        V2Record::OcrSignedAmount { cents, sign } => match field {
            "cents" => V2Value::AmountCents(*cents),
            "sign" => V2Value::String(sign.clone()),
            _ => V2Value::Missing,
        },
        V2Record::GroupTotal {
            count,
            amount_cents,
        } => match field {
            "count" => V2Value::Int(*count),
            "amountCents" => V2Value::AmountCents(*amount_cents),
            _ => V2Value::Missing,
        },
        V2Record::TimeValue { epoch_ms, hour } => match field {
            "epochMs" => V2Value::Int(*epoch_ms),
            "hour" => V2Value::Int(*hour),
            _ => V2Value::Missing,
        },
        V2Record::UnionpayState {
            kind,
            account,
            account2,
            remark,
            shop,
            amount,
            found,
        } => match field {
            "kind" => V2Value::String(kind.clone()),
            "account" => account.clone().map_or(V2Value::Missing, V2Value::String),
            "account2" => account2.clone().map_or(V2Value::Missing, V2Value::String),
            "remark" => remark.clone().map_or(V2Value::Missing, V2Value::String),
            "shop" => shop.clone().map_or(V2Value::Missing, V2Value::String),
            "amount" => amount.map_or(V2Value::Missing, V2Value::AmountCents),
            "found" => V2Value::Bool(*found),
            _ => V2Value::Missing,
        },
        V2Record::PddSplitPay { multi, account } => match field {
            "multi" => V2Value::Bool(*multi),
            "account" => account.clone().map_or(V2Value::Missing, V2Value::String),
            _ => V2Value::Missing,
        },
        V2Record::OrderedLines { .. } => V2Value::Missing,
    }
}

/// 规范化等值比较（`Int` 与 `AmountCents` 按 `i64` 分值比较；任一 `Missing` 为 `false`）。
fn values_equal(a: &V2Value, b: &V2Value) -> bool {
    match (a, b) {
        (V2Value::Missing, _) | (_, V2Value::Missing) => false,
        (V2Value::Int(x), V2Value::AmountCents(y)) | (V2Value::AmountCents(x), V2Value::Int(y)) => {
            x == y
        }
        _ => a == b,
    }
}

fn operand_value(op: &V2Operand, frame: &BTreeMap<String, V2Value>, ctx: &V2RuntimeCtx) -> V2Value {
    match op {
        V2Operand::Path(p) => resolve_path(frame, ctx, p),
        V2Operand::IntLit(n) => V2Value::Int(*n),
        V2Operand::StrLit(s) => V2Value::String(s.clone()),
        V2Operand::BoolLit(b) => V2Value::Bool(*b),
    }
}

fn as_i64(val: &V2Value) -> Option<i64> {
    match val {
        V2Value::Int(n) | V2Value::AmountCents(n) => Some(*n),
        _ => None,
    }
}

fn check_match(
    val: &V2Value,
    values: &V2MatchValues,
    defs: &V2CompiledDefs,
    budget: &mut Budget,
) -> Result<bool, BudgetScope> {
    match values {
        V2MatchValues::Strings(items) => {
            budget.charge(u32::try_from(items.len().max(1)).unwrap_or(u32::MAX))?;
            Ok(match val {
                V2Value::String(s) => items.iter().any(|x| x == s),
                _ => false,
            })
        }
        V2MatchValues::Ints(items) => {
            budget.charge(u32::try_from(items.len().max(1)).unwrap_or(u32::MAX))?;
            Ok(match as_i64(val) {
                Some(n) => items.contains(&n),
                None => false,
            })
        }
        V2MatchValues::ValueRef(key) => {
            let Some(def) = defs.values.get(key) else {
                budget.charge(1)?;
                return Ok(false);
            };
            match def {
                V2DefValue::StringArray(items) => {
                    budget.charge(u32::try_from(items.len().max(1)).unwrap_or(u32::MAX))?;
                    Ok(match val {
                        V2Value::String(s) => items.iter().any(|x| x == s),
                        _ => false,
                    })
                }
                V2DefValue::IntArray(items) => {
                    budget.charge(u32::try_from(items.len().max(1)).unwrap_or(u32::MAX))?;
                    Ok(match as_i64(val) {
                        Some(n) => items.contains(&n),
                        None => false,
                    })
                }
                V2DefValue::String(_) | V2DefValue::Int(_) => {
                    budget.charge(1)?;
                    Ok(false)
                }
            }
        }
    }
}

fn eval_check(
    chk: &V2Check,
    defs: &V2CompiledDefs,
    frame: &BTreeMap<String, V2Value>,
    ctx: &V2RuntimeCtx,
    budget: &mut Budget,
    eval_cond: &mut impl FnMut(&V2When, &mut Budget) -> Result<bool, BudgetScope>,
) -> Result<bool, BudgetScope> {
    budget.charge(1)?;
    match chk {
        V2Check::Required { reference } => {
            let val = resolve_path(frame, ctx, reference);
            Ok(match val {
                V2Value::Missing => false,
                V2Value::String(s) => !s.is_empty(),
                _ => true,
            })
        }
        V2Check::Equals { left, right } => {
            let lv = resolve_path(frame, ctx, left);
            let rv = operand_value(right, frame, ctx);
            Ok(values_equal(&lv, &rv))
        }
        V2Check::AllSame {
            reference,
            field,
            require_non_empty,
        } => {
            let val = resolve_path(frame, ctx, reference);
            let items = match val {
                V2Value::Missing => return Ok(!*require_non_empty),
                V2Value::Array(arr) => arr,
                _ => return Ok(false),
            };
            if items.is_empty() {
                return Ok(!*require_non_empty);
            }
            budget.charge(u32::try_from(items.len()).unwrap_or(u32::MAX))?;
            let project = |v: &V2Value| -> V2Value {
                match (v, field.as_deref()) {
                    (V2Value::Record(r), Some(f)) => value_record_field(r, f),
                    (_, Some(_)) => V2Value::Missing,
                    (_, None) => v.clone(),
                }
            };
            let first = project(&items[0]);
            if matches!(first, V2Value::Missing) && *require_non_empty {
                return Ok(false);
            }
            Ok(items.iter().skip(1).all(|item| {
                let cur = project(item);
                values_equal(&first, &cur)
            }))
        }
        V2Check::Unique { reference } => {
            let val = resolve_path(frame, ctx, reference);
            let items = match val {
                V2Value::Missing => return Ok(true),
                V2Value::Array(arr) => arr,
                _ => return Ok(false),
            };
            if items.len() <= 1 {
                return Ok(true);
            }
            budget.charge(u32::try_from(items.len()).unwrap_or(u32::MAX))?;
            for i in 0..items.len() {
                for j in (i + 1)..items.len() {
                    if values_equal(&items[i], &items[j]) {
                        return Ok(false);
                    }
                }
            }
            Ok(true)
        }
        V2Check::CountEq { reference, value } => {
            let val = resolve_path(frame, ctx, reference);
            let len = match val {
                V2Value::Array(arr) => i64::try_from(arr.len()).unwrap_or(i64::MAX),
                V2Value::Missing => 0,
                _ => return Ok(false),
            };
            Ok(len == *value)
        }
        V2Check::Min { reference, value } => {
            let val = resolve_path(frame, ctx, reference);
            Ok(as_i64(&val).is_some_and(|n| n >= *value))
        }
        V2Check::Max { reference, value } => {
            let val = resolve_path(frame, ctx, reference);
            Ok(as_i64(&val).is_some_and(|n| n <= *value))
        }
        V2Check::Present { cond } => eval_cond(cond, budget),
        V2Check::Absent { cond } => Ok(!eval_cond(cond, budget)?),
        V2Check::Match { reference, values } => {
            let val = resolve_path(frame, ctx, reference);
            check_match(&val, values, defs, budget)
        }
    }
}

/// 执行 P9 `validate` 步骤。
///
/// 首个失败 check 立即短路当前规则（不继续检查后续项、不 `emit`）；
/// 命中 6 项 `ocr:<Variant>` 令牌时 `reason_text` 恒为 `None`（ADR-0103）。
pub(crate) fn exec_validate(
    spec: &V2ValidateSpec,
    defs: &V2CompiledDefs,
    frame: &BTreeMap<String, V2Value>,
    ctx: &V2RuntimeCtx,
    budget: &mut Budget,
    mut eval_cond: impl FnMut(&V2When, &mut Budget) -> Result<bool, BudgetScope>,
) -> Result<ValidateOutcome, BudgetScope> {
    for chk in &spec.checks {
        let ok = eval_check(chk, defs, frame, ctx, budget, &mut eval_cond)?;
        if !ok {
            let raw_reason = spec.reason.as_deref().filter(|s| !s.is_empty());
            let ocr_error = raw_reason.and_then(parse_ocr_diag_token);
            let reason_text = if ocr_error.is_some() {
                None
            } else {
                raw_reason.map(str::to_string)
            };
            return Ok(match spec.on_fail {
                V2OnFail::Continue => ValidateOutcome::Continue {
                    reason_code: ReasonCode::ValidationFailed,
                    reason_text,
                    ocr_error,
                },
                V2OnFail::Stop => ValidateOutcome::Stop {
                    reason_code: ReasonCode::StoppedByRule,
                    reason_text,
                    stop_token: raw_reason.unwrap_or("stopped_by_rule").to_string(),
                    ocr_error,
                },
            });
        }
    }
    Ok(ValidateOutcome::Passed)
}

/// 测试辅助：构造简单根路径。
#[cfg(test)]
fn root_path(name: &str) -> crate::v2schema::VarPath {
    crate::v2schema::VarPath {
        root: name.to_string(),
        segments: Vec::new(),
    }
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
mod tests {
    use super::*;
    use crate::v2::ir::V2MatchValues;

    #[test]
    fn ocr_diag_tokens_and_reason_text_exclusion() {
        assert_eq!(OCR_DIAG_TOKENS.len(), 6);
        let expected = [
            ("ocr:FailedPage", OcrParseError::FailedPage),
            ("ocr:MultipleAmounts", OcrParseError::MultipleAmounts),
            ("ocr:NoAmount", OcrParseError::NoAmount),
            ("ocr:NoTime", OcrParseError::NoTime),
            ("ocr:CurrencyAmbiguous", OcrParseError::CurrencyAmbiguous),
            ("ocr:DirectionAmbiguous", OcrParseError::DirectionAmbiguous),
        ];
        let defs = V2CompiledDefs::default();
        let frame = BTreeMap::new();
        let ctx = V2RuntimeCtx::default();
        for (tok, err) in expected {
            assert_eq!(parse_ocr_diag_token(tok), Some(err));
            let mut b = Budget::new_event();
            let cont = V2ValidateSpec {
                checks: vec![V2Check::Required {
                    reference: root_path("missing"),
                }],
                on_fail: V2OnFail::Continue,
                reason: Some(tok.to_string()),
            };
            assert_eq!(
                exec_validate(&cont, &defs, &frame, &ctx, &mut b, |_, _| Ok(false)).unwrap(),
                ValidateOutcome::Continue {
                    reason_code: ReasonCode::ValidationFailed,
                    reason_text: None,
                    ocr_error: Some(err),
                }
            );
            let stop = V2ValidateSpec {
                checks: cont.checks,
                on_fail: V2OnFail::Stop,
                reason: Some(tok.to_string()),
            };
            assert_eq!(
                exec_validate(&stop, &defs, &frame, &ctx, &mut b, |_, _| Ok(false)).unwrap(),
                ValidateOutcome::Stop {
                    reason_code: ReasonCode::StoppedByRule,
                    reason_text: None,
                    stop_token: tok.to_string(),
                    ocr_error: Some(err),
                }
            );
        }
        // 非令牌自定义文本正常写入 reason_text
        assert_eq!(parse_ocr_diag_token("ocr:Unknown"), None);
        let mut b = Budget::new_event();
        let custom = V2ValidateSpec {
            checks: vec![V2Check::Required {
                reference: root_path("missing"),
            }],
            on_fail: V2OnFail::Stop,
            reason: Some("自定义拦截".to_string()),
        };
        assert_eq!(
            exec_validate(&custom, &defs, &frame, &ctx, &mut b, |_, _| Ok(false)).unwrap(),
            ValidateOutcome::Stop {
                reason_code: ReasonCode::StoppedByRule,
                reason_text: Some("自定义拦截".to_string()),
                stop_token: "自定义拦截".to_string(),
                ocr_error: None,
            }
        );
    }

    #[test]
    fn all_10_checks_and_short_circuit() {
        let mut defs = V2CompiledDefs::default();
        defs.values
            .insert("codes".to_string(), V2DefValue::IntArray(vec![100, 200]));
        let mut frame = BTreeMap::new();
        frame.insert("s".into(), V2Value::String("实付".into()));
        frame.insert("amt".into(), V2Value::AmountCents(200));
        frame.insert(
            "arr".into(),
            V2Value::Array(vec![V2Value::Int(1), V2Value::Int(1)]),
        );
        frame.insert(
            "uniq".into(),
            V2Value::Array(vec![
                V2Value::String("a".into()),
                V2Value::String("b".into()),
            ]),
        );
        frame.insert(
            "recs".into(),
            V2Value::Array(vec![
                V2Value::Record(Box::new(V2Record::GroupTotal {
                    count: 1,
                    amount_cents: 50,
                })),
                V2Value::Record(Box::new(V2Record::GroupTotal {
                    count: 2,
                    amount_cents: 50,
                })),
            ]),
        );
        let ctx = V2RuntimeCtx::default();
        let mut b = Budget::new_event();
        let spec = V2ValidateSpec {
            checks: vec![
                V2Check::Required {
                    reference: root_path("s"),
                },
                V2Check::Equals {
                    left: root_path("amt"),
                    right: V2Operand::IntLit(200),
                },
                V2Check::AllSame {
                    reference: root_path("recs"),
                    field: Some("amountCents".to_string()),
                    require_non_empty: true,
                },
                V2Check::Unique {
                    reference: root_path("uniq"),
                },
                V2Check::CountEq {
                    reference: root_path("arr"),
                    value: 2,
                },
                V2Check::Min {
                    reference: root_path("amt"),
                    value: 100,
                },
                V2Check::Max {
                    reference: root_path("amt"),
                    value: 200,
                },
                V2Check::Present {
                    cond: V2When::AlwaysTrue,
                },
                V2Check::Absent {
                    cond: V2When::AlwaysTrue,
                },
                V2Check::Match {
                    reference: root_path("amt"),
                    values: V2MatchValues::ValueRef("codes".to_string()),
                },
            ],
            on_fail: V2OnFail::Continue,
            reason: None,
        };
        // Absent(AlwaysTrue) is false when eval_cond returns true
        let mut calls = 0usize;
        let out = exec_validate(&spec, &defs, &frame, &ctx, &mut b, |_, _| {
            calls += 1;
            Ok(true)
        })
        .unwrap();
        assert!(matches!(
            out,
            ValidateOutcome::Continue {
                reason_code: ReasonCode::ValidationFailed,
                reason_text: None,
                ocr_error: None
            }
        ));
        // 短路验证：第 9 项失败后第 10 项不再执行
        assert_eq!(calls, 2);

        // 全部通过：eval_cond 仅 Present=true, Absent=false
        let mut seq = [true, false].into_iter();
        let pass = exec_validate(&spec, &defs, &frame, &ctx, &mut b, |_, _| {
            Ok(seq.next().unwrap_or(false))
        })
        .unwrap();
        assert_eq!(pass, ValidateOutcome::Passed);

        // Match 内联整数数组与 equals 字面量 "value:..."
        frame.insert("lit".into(), V2Value::String("value:amt".into()));
        let extra = V2ValidateSpec {
            checks: vec![
                V2Check::Match {
                    reference: root_path("amt"),
                    values: V2MatchValues::Ints(vec![100, 200]),
                },
                V2Check::Equals {
                    left: root_path("lit"),
                    right: V2Operand::StrLit("value:amt".to_string()),
                },
            ],
            on_fail: V2OnFail::Continue,
            reason: None,
        };
        // N6 边界：unique 规范化等值（Int(100) == AmountCents(100)）、countEq(Missing)==0、
        // allSame 非空数组全 Missing 投影返回 false
        frame.insert(
            "mixed_dup".into(),
            V2Value::Array(vec![V2Value::Int(100), V2Value::AmountCents(100)]),
        );
        let n6_uniq = V2ValidateSpec {
            checks: vec![V2Check::Unique {
                reference: root_path("mixed_dup"),
            }],
            on_fail: V2OnFail::Continue,
            reason: None,
        };
        assert!(matches!(
            exec_validate(&n6_uniq, &defs, &frame, &ctx, &mut b, |_, _| Ok(false)).unwrap(),
            ValidateOutcome::Continue {
                reason_code: ReasonCode::ValidationFailed,
                ..
            }
        ));
        let n6_count = V2ValidateSpec {
            checks: vec![V2Check::CountEq {
                reference: root_path("no_such_arr"),
                value: 0,
            }],
            on_fail: V2OnFail::Continue,
            reason: None,
        };
        assert_eq!(
            exec_validate(&n6_count, &defs, &frame, &ctx, &mut b, |_, _| Ok(false)).unwrap(),
            ValidateOutcome::Passed
        );
        assert_eq!(
            exec_validate(&extra, &defs, &frame, &ctx, &mut b, |_, _| Ok(false)).unwrap(),
            ValidateOutcome::Passed
        );
    }
}
