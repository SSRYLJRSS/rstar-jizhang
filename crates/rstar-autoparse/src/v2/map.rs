//! rule-pack-v2 P5 `map` 原语：有序表映射、`byHour`/`byHourMode` 与 `onMissing`（规范 §6.5）。

#![allow(dead_code)]

use crate::v2::budget::{Budget, BudgetScope, ReasonCode};
use crate::v2::defs::match_tokens;
use crate::v2::ir::{
    V2ByHourMode, V2ByHourRange, V2CompiledDefs, V2MapLiteral, V2MapSpec, V2OnMissing, V2TableDef,
    V2TableFallback, V2TableMatch, V2TableRef, V2TrimMode,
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

fn fold_ascii(s: &str, ci: bool) -> String {
    if ci {
        s.to_ascii_lowercase()
    } else {
        s.to_string()
    }
}

/// 仅匹配表项（不应用 `table.fallback`），以便 `byHourMode:"fallback"` 按
/// `table 命中 → byHour → table.fallback → onMissing` 精确顺序求值（B3）。
fn match_table_entry_only(
    table: &V2TableDef,
    input: &str,
    budget: &mut Budget,
) -> Result<Option<String>, BudgetScope> {
    let ci = table.ascii_case_insensitive;
    let hay = fold_ascii(input, ci);
    for (k, v) in &table.entries {
        budget.charge(1)?;
        let matched = match table.match_kind {
            V2TableMatch::Exact => hay == fold_ascii(k, ci),
            V2TableMatch::Contains => hay.contains(&fold_ascii(k, ci)),
            V2TableMatch::Prefix => hay.starts_with(&fold_ascii(k, ci)),
            V2TableMatch::Suffix => hay.ends_with(&fold_ascii(k, ci)),
            V2TableMatch::Token => match_tokens(input, k, ci, budget)?,
        };
        if matched {
            return Ok(Some(v.clone()));
        }
    }
    Ok(None)
}

fn resolve_table<'a>(
    table_ref: &'a V2TableRef,
    defs: &'a V2CompiledDefs,
) -> Option<&'a V2TableDef> {
    match table_ref {
        V2TableRef::Def(k) => defs.tables.get(k),
        V2TableRef::Inline(t) => Some(t),
    }
}

fn apply_table_fallback(
    table: Option<&V2TableDef>,
    original_input: Option<&str>,
) -> Option<String> {
    match table.map(|t| &t.fallback) {
        Some(V2TableFallback::Literal(lit)) => Some(lit.clone()),
        Some(V2TableFallback::Keep) => original_input.map(str::to_string),
        Some(V2TableFallback::Empty) | None => None,
    }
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
    // B3：仅当 source 缺省（仅 byHour 且省略 source）时默认 event.hour；
    // 显式 source 解析为 Missing 时不得回落 event.hour。
    let hour_for_by_hour = if spec.table.is_none() {
        match (&effective, &spec.source) {
            (V2Value::Int(h), _) => Some(*h),
            (V2Value::Missing, None) => ctx.event_hour,
            _ => None,
        }
    } else {
        ctx.event_hour
    };
    let original_str = match &effective {
        V2Value::String(s) => Some(s.as_str()),
        _ => None,
    };
    let trimmed_input = match original_str {
        Some(s) => {
            if spec.trim != V2TrimMode::None {
                let units = u32::try_from(s.chars().count().max(1)).unwrap_or(u32::MAX);
                budget.charge(units).map_err(StepAbort::Budget)?;
            }
            Some(apply_trim(s, spec.trim).to_string())
        }
        None => None,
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

    let table_def = spec.table.as_ref().and_then(|tr| resolve_table(tr, defs));
    let result = match spec.by_hour_mode {
        V2ByHourMode::Override => {
            // 顺序：byHour -> table 命中 -> table.fallback -> onMissing
            if let Some(v) = match_by_hour(&spec.by_hour, hour_for_by_hour, budget)? {
                return check_out(v).map(Some);
            }
            if let Some(table) = table_def {
                let hit = match trimmed_input.as_deref() {
                    Some(s) => {
                        match_table_entry_only(table, s, budget).map_err(StepAbort::Budget)?
                    }
                    None => None,
                };
                hit.or_else(|| apply_table_fallback(Some(table), original_str))
            } else {
                None
            }
        }
        V2ByHourMode::Fallback => {
            // B3 顺序：table 命中 -> byHour -> table.fallback -> onMissing
            let entry_hit = match (table_def, trimmed_input.as_deref()) {
                (Some(table), Some(s)) => {
                    match_table_entry_only(table, s, budget).map_err(StepAbort::Budget)?
                }
                _ => None,
            };
            if let Some(v) = entry_hit {
                Some(v)
            } else if let Some(v) = match_by_hour(&spec.by_hour, hour_for_by_hour, budget)? {
                Some(v)
            } else {
                apply_table_fallback(table_def, original_str)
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

        // B3：① fallback 字面量不跳过 byHour
        let lit_fb_table = V2TableRef::Inline(V2TableDef {
            match_kind: V2TableMatch::Contains,
            ascii_case_insensitive: false,
            entries: vec![("咖啡".into(), "饮料".into())],
            fallback: V2TableFallback::Literal("其他".into()),
        });
        let lit_fb_spec = V2MapSpec {
            table: Some(lit_fb_table),
            by_hour: ranges.clone(),
            by_hour_mode: V2ByHourMode::Fallback,
            on_missing: V2OnMissing::Empty,
            ..rej.clone()
        };
        assert_eq!(
            exec_map(
                &lit_fb_spec,
                V2Value::String("包子".into()),
                &defs,
                &ctx,
                &mut b
            )
            .unwrap(),
            Some(V2Value::String("早餐".into()))
        );
        // byHour 缺失时才落 table.fallback 字面量
        let no_hour_ctx = V2RuntimeCtx {
            now_ms: 0,
            event_hour: None,
            utc_offset_ms: 0,
        };
        assert_eq!(
            exec_map(
                &lit_fb_spec,
                V2Value::String("包子".into()),
                &defs,
                &no_hour_ctx,
                &mut b
            )
            .unwrap(),
            Some(V2Value::String("其他".into()))
        );

        // B3：② fallback: keep 返回原始未 trim 字符串（且 trim 计预算）
        let keep_table = V2TableRef::Inline(V2TableDef {
            match_kind: V2TableMatch::Exact,
            ascii_case_insensitive: false,
            entries: vec![("咖啡".into(), "饮料".into())],
            fallback: V2TableFallback::Keep,
        });
        let keep_spec = V2MapSpec {
            table: Some(keep_table),
            by_hour: Vec::new(),
            trim: V2TrimMode::Unicode,
            on_missing: V2OnMissing::Empty,
            ..rej.clone()
        };
        let mut kb = Budget::new_event();
        assert_eq!(
            exec_map(
                &keep_spec,
                V2Value::String("  未命中  ".into()),
                &defs,
                &ctx,
                &mut kb
            )
            .unwrap(),
            Some(V2Value::String("  未命中  ".into()))
        );
        assert!(kb.rule_used >= "  未命中  ".chars().count() as u32);

        // B3：③ 仅 byHour 且显式 source 为 Missing 时不得回落 ctx.event_hour
        let explicit_missing = V2MapSpec {
            source: Some(crate::v2::ir::V2SourceSpec::EventHour),
            table: None,
            by_hour: ranges.clone(),
            on_missing: V2OnMissing::Empty,
            ..rej.clone()
        };
        assert_eq!(
            exec_map(&explicit_missing, V2Value::Missing, &defs, &ctx, &mut b).unwrap(),
            Some(V2Value::Missing)
        );
        // 省略 source 时才默认 ctx.event_hour
        let default_hour = V2MapSpec {
            source: None,
            ..explicit_missing
        };
        assert_eq!(
            exec_map(&default_hour, V2Value::Missing, &defs, &ctx, &mut b).unwrap(),
            Some(V2Value::String("早餐".into()))
        );
    }
}
