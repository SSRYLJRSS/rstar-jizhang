//! rule-pack-v2 P5 `map` 原语：有序表映射、`byHour`/`byHourMode` 与 `onMissing`（规范 §6.5）。

#![allow(dead_code)]

use crate::v2::budget::{Budget, BudgetScope, ReasonCode};
use crate::v2::defs::{eval_table, TableMatch};
use crate::v2::ir::{
    V2ByHourMode, V2ByHourRange, V2CompiledDefs, V2MapLiteral, V2MapSpec, V2OnMissing, V2TableRef,
};
use crate::v2::transform::apply_trim;
use crate::v2::value::{check_scalar_len, StepAbort, V2RuntimeCtx, V2Value};

/// 按闭区间匹配小时（`0..=23`）。
pub(crate) fn match_by_hour(
    ranges: &[V2ByHourRange],
    hour: Option<i64>,
    budget: &mut Budget,
) -> Result<Option<String>, BudgetScope> {
    let Some(h) = hour else {
        return Ok(None);
    };
    for r in ranges {
        budget.charge(1)?;
        if h >= r.from && h <= r.to {
            return Ok(Some(r.value.clone()));
        }
    }
    Ok(None)
}

fn check_out(s: String) -> Result<V2Value, StepAbort> {
    check_scalar_len(&s).map_err(|code| StepAbort::Reason { code, text: None })?;
    Ok(V2Value::String(s))
}

fn eval_table_ref(
    table_ref: &V2TableRef,
    input: &str,
    defs: &V2CompiledDefs,
    budget: &mut Budget,
) -> Result<TableMatch, StepAbort> {
    let table = match table_ref {
        V2TableRef::Def(k) => match defs.tables.get(k) {
            Some(t) => t,
            None => return Ok(TableMatch::Empty),
        },
        V2TableRef::Inline(t) => t,
    };
    eval_table(table, input, budget).map_err(StepAbort::Budget)
}

/// 执行 P5 `map` 步骤。
///
/// 返回 `Ok(None)` 表示 `onMissing == "keep"`（调用方保留原绑定值）。
pub(crate) fn exec_map(
    spec: &V2MapSpec,
    input: V2Value,
    defs: &V2CompiledDefs,
    ctx: &V2RuntimeCtx,
    budget: &mut Budget,
) -> Result<Option<V2Value>, StepAbort> {
    let effective = match &spec.literal_value {
        Some(V2MapLiteral::Str(s)) => V2Value::String(s.clone()),
        Some(V2MapLiteral::Int(n)) => V2Value::Int(*n),
        None => input,
    };
    let hour_for_by_hour = match &effective {
        V2Value::Int(h) if spec.table.is_none() => Some(*h),
        V2Value::Missing if spec.table.is_none() => ctx.event_hour,
        _ => ctx.event_hour,
    };
    let trimmed_input = match &effective {
        V2Value::String(s) => Some(apply_trim(s, spec.trim).to_string()),
        _ => None,
    };

    let apply_missing =
        |on_missing: V2OnMissing, required: bool| -> Result<Option<V2Value>, StepAbort> {
            let policy = if required {
                V2OnMissing::Reject
            } else {
                on_missing
            };
            match policy {
                V2OnMissing::Empty => Ok(Some(V2Value::Missing)),
                V2OnMissing::Keep => Ok(None),
                V2OnMissing::Reject => Err(StepAbort::Reason {
                    code: ReasonCode::MapMissing,
                    text: None,
                }),
            }
        };

    let result = match spec.by_hour_mode {
        V2ByHourMode::Override => {
            if let Some(v) = match_by_hour(&spec.by_hour, hour_for_by_hour, budget)? {
                return check_out(v).map(Some);
            }
            if let Some(table_ref) = &spec.table {
                let Some(s) = trimmed_input.as_deref() else {
                    return apply_missing(spec.on_missing, spec.required);
                };
                match eval_table_ref(table_ref, s, defs, budget)? {
                    TableMatch::Value(v) => Some(v),
                    TableMatch::Keep => Some(s.to_string()),
                    TableMatch::Empty => None,
                }
            } else {
                None
            }
        }
        V2ByHourMode::Fallback => {
            let mut from_table: Option<TableMatch> = None;
            if let Some(table_ref) = &spec.table {
                if let Some(s) = trimmed_input.as_deref() {
                    from_table = Some(eval_table_ref(table_ref, s, defs, budget)?);
                }
            }
            match from_table {
                Some(TableMatch::Value(v)) => {
                    // 注意：如果表定义了显式字面量 fallback，eval_table 也返回 TableMatch::Value，
                    // 而未命中且 fallback == "empty" 返回 TableMatch::Empty 才会继续走 byHour。
                    Some(v)
                }
                Some(TableMatch::Keep) => {
                    if let Some(v) = match_by_hour(&spec.by_hour, hour_for_by_hour, budget)? {
                        Some(v)
                    } else {
                        trimmed_input.clone()
                    }
                }
                Some(TableMatch::Empty) | None => {
                    match_by_hour(&spec.by_hour, hour_for_by_hour, budget)?
                }
            }
        }
    };

    match result {
        Some(v) => check_out(v).map(Some),
        None => apply_missing(spec.on_missing, spec.required),
    }
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
mod tests {
    use super::*;
    use crate::v2::ir::{V2TableDef, V2TableFallback, V2TableMatch};

    #[test]
    fn by_hour_boundaries_and_modes() {
        let ranges = vec![
            V2ByHourRange {
                from: 4,
                to: 9,
                value: "早餐".into(),
            },
            V2ByHourRange {
                from: 10,
                to: 14,
                value: "午餐".into(),
            },
            V2ByHourRange {
                from: 15,
                to: 20,
                value: "晚餐".into(),
            },
            V2ByHourRange {
                from: 21,
                to: 23,
                value: "夜宵".into(),
            },
            V2ByHourRange {
                from: 0,
                to: 3,
                value: "夜宵".into(),
            },
        ];
        let mut b = Budget::new_event();
        for (h, expect) in [
            (0, "夜宵"),
            (3, "夜宵"),
            (4, "早餐"),
            (9, "早餐"),
            (10, "午餐"),
            (14, "午餐"),
            (15, "晚餐"),
            (20, "晚餐"),
            (21, "夜宵"),
            (23, "夜宵"),
        ] {
            assert_eq!(
                match_by_hour(&ranges, Some(h), &mut b).unwrap().as_deref(),
                Some(expect),
                "hour={h}"
            );
        }
        assert_eq!(match_by_hour(&ranges, None, &mut b).unwrap(), None);

        let table = V2TableRef::Inline(V2TableDef {
            match_kind: V2TableMatch::Contains,
            ascii_case_insensitive: false,
            entries: vec![("咖啡".into(), "饮料".into())],
            fallback: V2TableFallback::Empty,
        });
        let defs = V2CompiledDefs::default();
        let ctx = V2RuntimeCtx {
            now_ms: 0,
            event_hour: Some(8),
            utc_offset_ms: 0,
        };

        // fallback 模式：先 table 后 byHour
        let fb_spec = V2MapSpec {
            as_name: "cat".into(),
            source: None,
            literal_value: None,
            table: Some(table.clone()),
            by_hour: ranges.clone(),
            by_hour_mode: V2ByHourMode::Fallback,
            trim: crate::v2::ir::V2TrimMode::Unicode,
            on_missing: V2OnMissing::Empty,
            required: false,
        };
        assert_eq!(
            exec_map(
                &fb_spec,
                V2Value::String(" 咖啡 ".into()),
                &defs,
                &ctx,
                &mut b
            )
            .unwrap(),
            Some(V2Value::String("饮料".into()))
        );
        assert_eq!(
            exec_map(
                &fb_spec,
                V2Value::String("包子".into()),
                &defs,
                &ctx,
                &mut b
            )
            .unwrap(),
            Some(V2Value::String("早餐".into()))
        );

        // override 模式：先 byHour 后 table
        let ov_spec = V2MapSpec {
            by_hour_mode: V2ByHourMode::Override,
            ..fb_spec
        };
        assert_eq!(
            exec_map(
                &ov_spec,
                V2Value::String("咖啡".into()),
                &defs,
                &ctx,
                &mut b
            )
            .unwrap(),
            Some(V2Value::String("早餐".into()))
        );

        // onMissing: reject -> map_missing
        let rej = V2MapSpec {
            table: Some(table),
            by_hour: Vec::new(),
            on_missing: V2OnMissing::Reject,
            ..ov_spec
        };
        assert_eq!(
            exec_map(&rej, V2Value::String("未知".into()), &defs, &ctx, &mut b).unwrap_err(),
            StepAbort::Reason {
                code: ReasonCode::MapMissing,
                text: None
            }
        );
    }
}
