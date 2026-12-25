//! rule-pack-v2 P10 `emit` 原语：全字段解析、`fallbacks`、`empty:true`、OCR 币种/时间检查、
//! `sourcePolicy` 派生与 `category_overrides` 应用（规范 §6.10 / §9.2 / ADR-0103）。

#![allow(dead_code)]

use std::collections::BTreeMap;

use rstar_core::{BillKind, DraftBill};

use crate::catalog::{RuleMode, SceneId};
use crate::ocr::{is_iso_currency_code, normalize_order_value};
use crate::v1rules::sanitize_v1_order_id;
use crate::v2::budget::{Budget, ReasonCode};
use crate::v2::ir::{
    V2CompiledDefs, V2DirectionTarget, V2EmitSpec, V2EmitTimeFallback, V2Template, V2TemplateRef,
};
use crate::v2::source::derive_source;
use crate::v2::time::parse_v1_datetime_utc8;
use crate::v2::value::{render_template, resolve_path, StepAbort, V2RuntimeCtx, V2Value};
use crate::v2schema::VarPath;
use crate::PageKind;

/// v2 单条规则求值命中结果（支持 `emit.empty: true` 的 `draft: None` 形状）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct V2EvalResult {
    pub(crate) pack_id: String,
    pub(crate) rule_id: String,
    pub(crate) scene_id: SceneId,
    pub(crate) page: PageKind,
    pub(crate) draft: Option<DraftBill>,
    pub(crate) account_name: Option<String>,
    pub(crate) target_account_name: Option<String>,
    pub(crate) category_name: Option<String>,
    pub(crate) merchant: Option<String>,
    pub(crate) currency: Option<String>,
    pub(crate) order_id: Option<String>,
    pub(crate) version_unknown: bool,
    pub(crate) min_conf_permille: i32,
    pub(crate) low_confidence: bool,
    pub(crate) participating_lines: Vec<usize>,
}

/// 按规范 §9.2 应用 `category_overrides`（仅 `a11y`/`notice` v2 命中且 `draft.is_some()` 时调用，OCR 不调用）。
pub(crate) fn apply_category_overrides(result: &mut V2EvalResult, overrides: &[(String, String)]) {
    let Some(draft) = result.draft.as_ref() else {
        return;
    };
    if overrides.is_empty() {
        return;
    }
    let note = draft.note.as_str();
    for (kw, cat) in overrides {
        if !kw.is_empty() && note.contains(kw.as_str()) {
            result.category_name = Some(cat.clone());
            return;
        }
    }
}

fn target_to_bill_kind(t: V2DirectionTarget) -> BillKind {
    match t {
        V2DirectionTarget::Expense => BillKind::Expense,
        V2DirectionTarget::Income => BillKind::Income,
        V2DirectionTarget::Transfer => BillKind::Transfer,
    }
}

fn resolve_tpl_ref<'a>(
    tref: &'a V2TemplateRef,
    defs: &'a V2CompiledDefs,
) -> Option<&'a V2Template> {
    match tref {
        V2TemplateRef::Inline(t) => Some(t),
        V2TemplateRef::Def(k) => defs.templates.get(k),
    }
}

fn render_optional_field(
    tref: Option<&V2TemplateRef>,
    fallbacks: &[VarPath],
    defs: &V2CompiledDefs,
    frame: &BTreeMap<String, V2Value>,
    ctx: &V2RuntimeCtx,
    budget: &mut Budget,
) -> Result<Option<String>, StepAbort> {
    if let Some(tr) = tref {
        if let Some(tpl) = resolve_tpl_ref(tr, defs) {
            if let Some(s) = render_template(tpl, frame, ctx, budget)? {
                if !s.is_empty() {
                    return Ok(Some(s));
                }
            }
        }
    }
    for fb in fallbacks {
        budget.charge(1).map_err(StepAbort::Budget)?;
        if let V2Value::String(s) = resolve_path(frame, ctx, fb) {
            if !s.is_empty() {
                return Ok(Some(s));
            }
        }
    }
    Ok(None)
}

fn extract_single_amount(
    tpl: &V2Template,
    frame: &BTreeMap<String, V2Value>,
    ctx: &V2RuntimeCtx,
    budget: &mut Budget,
) -> Result<i64, StepAbort> {
    // §4.3：emit.amount 只接受单一 AmountCents 占位符；先检查直接占位符路径拿精确 i64 分
    if tpl.segments.len() == 1 {
        if let crate::v2::ir::V2TemplateSeg::Placeholder { path, .. } = &tpl.segments[0] {
            budget.charge(1).map_err(StepAbort::Budget)?;
            return match resolve_path(frame, ctx, path) {
                V2Value::AmountCents(c) => {
                    if c == 0 {
                        return Err(StepAbort::Reason {
                            code: ReasonCode::AmountInvalid,
                            text: None,
                        });
                    }
                    c.checked_abs().ok_or(StepAbort::Reason {
                        code: ReasonCode::NumberOverflow,
                        text: None,
                    })
                }
                V2Value::Missing => Err(StepAbort::Reason {
                    code: ReasonCode::AmountInvalid,
                    text: None,
                }),
                _ => Err(StepAbort::Reason {
                    code: ReasonCode::TemplateFailed,
                    text: None,
                }),
            };
        }
    }
    Err(StepAbort::Reason {
        code: ReasonCode::TemplateFailed,
        text: None,
    })
}

fn resolve_emit_time(
    spec: &V2EmitSpec,
    mode: RuleMode,
    frame: &BTreeMap<String, V2Value>,
    ctx: &V2RuntimeCtx,
    budget: &mut Budget,
) -> Result<i64, StepAbort> {
    let eff_fallback = if mode == RuleMode::Ocr {
        V2EmitTimeFallback::Reject
    } else {
        spec.time_fallback
    };
    let parsed = match &spec.time {
        None => None,
        Some(tpl) => {
            if tpl.segments.len() == 1 {
                if let crate::v2::ir::V2TemplateSeg::Placeholder { path, .. } = &tpl.segments[0] {
                    budget.charge(1).map_err(StepAbort::Budget)?;
                    match resolve_path(frame, ctx, path) {
                        V2Value::Int(ms) => Some(ms),
                        V2Value::String(s) => parse_v1_datetime_utc8(&s),
                        _ => None,
                    }
                } else {
                    render_template(tpl, frame, ctx, budget)?
                        .and_then(|s| parse_v1_datetime_utc8(&s))
                }
            } else {
                render_template(tpl, frame, ctx, budget)?.and_then(|s| parse_v1_datetime_utc8(&s))
            }
        }
    };
    match parsed {
        Some(ms) => Ok(ms),
        None => match eff_fallback {
            V2EmitTimeFallback::Now => Ok(ctx.now_ms),
            V2EmitTimeFallback::Reject => Err(StepAbort::Reason {
                code: ReasonCode::TimeInvalid,
                text: None,
            }),
        },
    }
}

fn resolve_ocr_currency(
    spec: &V2EmitSpec,
    auto_currency_var: Option<&str>,
    frame: &BTreeMap<String, V2Value>,
    ctx: &V2RuntimeCtx,
    budget: &mut Budget,
) -> Result<String, StepAbort> {
    let code = if let Some(tpl) = &spec.currency {
        render_template(tpl, frame, ctx, budget)?
    } else if let Some(var) = auto_currency_var {
        budget.charge(1).map_err(StepAbort::Budget)?;
        match frame.get(var) {
            Some(V2Value::String(s)) => Some(s.clone()),
            _ => None,
        }
    } else {
        None
    };
    match code {
        Some(c) if is_iso_currency_code(&c) => Ok(c),
        _ => Err(StepAbort::Reason {
            code: ReasonCode::CurrencyAmbiguous,
            text: None,
        }),
    }
}

/// P10 `emit` 执行上下文参数包。
pub(crate) struct EmitContext<'a> {
    pub(crate) pack_id: &'a str,
    pub(crate) rule_id: &'a str,
    pub(crate) scene_id: SceneId,
    pub(crate) mode: RuleMode,
    pub(crate) package: &'a str,
    pub(crate) auto_currency_var: Option<&'a str>,
    pub(crate) version_unknown: bool,
    pub(crate) participating_lines: Vec<usize>,
    pub(crate) min_conf_permille: i32,
    pub(crate) low_confidence: bool,
}

/// 执行 P10 `emit` 步骤，产出 `V2EvalResult`（`empty:true` 时 `draft: None` 且保留 hints）。
pub(crate) fn exec_emit(
    spec: &V2EmitSpec,
    emit_ctx: EmitContext<'_>,
    defs: &V2CompiledDefs,
    frame: &BTreeMap<String, V2Value>,
    ctx: &V2RuntimeCtx,
    budget: &mut Budget,
) -> Result<V2EvalResult, StepAbort> {
    let merchant = render_optional_field(
        spec.merchant.as_ref(),
        &spec.fallbacks.merchant,
        defs,
        frame,
        ctx,
        budget,
    )?;
    let note_raw = render_optional_field(
        spec.note.as_ref(),
        &spec.fallbacks.note,
        defs,
        frame,
        ctx,
        budget,
    )?;
    let account_name = render_optional_field(
        spec.account_from.as_ref(),
        &spec.fallbacks.account_from,
        defs,
        frame,
        ctx,
        budget,
    )?;
    let target_account_name = render_optional_field(
        spec.account_to.as_ref(),
        &spec.fallbacks.account_to,
        defs,
        frame,
        ctx,
        budget,
    )?;
    let order_raw = render_optional_field(
        spec.order_id.as_ref(),
        &spec.fallbacks.order_id,
        defs,
        frame,
        ctx,
        budget,
    )?;
    let order_id = order_raw.and_then(|raw| match emit_ctx.mode {
        RuleMode::Ocr => normalize_order_value(&raw),
        RuleMode::A11y | RuleMode::Notice => sanitize_v1_order_id(&raw),
    });
    let category_name = render_optional_field(
        spec.category_hint.as_ref(),
        &spec.fallbacks.category_hint,
        defs,
        frame,
        ctx,
        budget,
    )?;

    if spec.empty {
        return Ok(V2EvalResult {
            pack_id: emit_ctx.pack_id.to_string(),
            rule_id: emit_ctx.rule_id.to_string(),
            scene_id: emit_ctx.scene_id,
            page: spec.page_kind,
            draft: None,
            account_name,
            target_account_name,
            category_name,
            merchant,
            currency: None,
            order_id,
            version_unknown: emit_ctx.version_unknown,
            min_conf_permille: emit_ctx.min_conf_permille,
            low_confidence: emit_ctx.low_confidence,
            participating_lines: emit_ctx.participating_lines,
        });
    }

    let Some(amount_tpl) = spec.amount.as_ref() else {
        return Err(StepAbort::Reason {
            code: ReasonCode::AmountInvalid,
            text: None,
        });
    };
    let amount = extract_single_amount(amount_tpl, frame, ctx, budget)?;

    let currency = if emit_ctx.mode == RuleMode::Ocr {
        Some(resolve_ocr_currency(
            spec,
            emit_ctx.auto_currency_var,
            frame,
            ctx,
            budget,
        )?)
    } else {
        None
    };

    let occurred_at = resolve_emit_time(spec, emit_ctx.mode, frame, ctx, budget)?;
    let note = note_raw.or_else(|| merchant.clone()).unwrap_or_default();
    let source = derive_source(
        emit_ctx.pack_id,
        emit_ctx.rule_id,
        emit_ctx.mode,
        emit_ctx.package,
        spec.page_kind,
        spec.source_policy,
    );
    let draft = DraftBill {
        kind: target_to_bill_kind(spec.target_type),
        amount,
        category_id: None,
        account_id: None,
        target_account_id: None,
        occurred_at,
        note,
        source,
    }
    .validated()
    .map_err(|_| StepAbort::Reason {
        code: ReasonCode::AmountInvalid,
        text: None,
    })?;

    Ok(V2EvalResult {
        pack_id: emit_ctx.pack_id.to_string(),
        rule_id: emit_ctx.rule_id.to_string(),
        scene_id: emit_ctx.scene_id,
        page: spec.page_kind,
        draft: Some(draft),
        account_name,
        target_account_name,
        category_name,
        merchant,
        currency,
        order_id,
        version_unknown: emit_ctx.version_unknown,
        min_conf_permille: emit_ctx.min_conf_permille,
        low_confidence: emit_ctx.low_confidence,
        participating_lines: emit_ctx.participating_lines,
    })
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
mod tests {
    use super::*;
    use crate::v2::ir::{V2EmitFallbacks, V2SourcePolicy, V2TemplateSeg};

    fn single_ph(name: &str) -> V2Template {
        V2Template {
            raw: format!("{{{name}}}"),
            segments: vec![V2TemplateSeg::Placeholder {
                path: VarPath {
                    root: name.into(),
                    segments: Vec::new(),
                },
                optional: false,
            }],
        }
    }

    #[test]
    fn emit_handles_zero_overflow_empty_source_policy_and_category_override() {
        let defs = V2CompiledDefs::default();
        let ctx = V2RuntimeCtx {
            now_ms: 1_760_000_000_000,
            event_hour: Some(12),
            utc_offset_ms: 28_800_000,
        };
        let mut b = Budget::new_event();
        let base_emit = V2EmitSpec {
            target_type: V2DirectionTarget::Expense,
            amount: Some(single_ph("amt")),
            currency: None,
            time: None,
            time_fallback: V2EmitTimeFallback::Now,
            merchant: Some(V2TemplateRef::Inline(single_ph("m"))),
            note: None,
            account_from: Some(V2TemplateRef::Inline(single_ph("acct"))),
            account_to: None,
            order_id: Some(V2TemplateRef::Inline(single_ph("ord"))),
            category_hint: None,
            page_kind: PageKind::PaySuccess,
            source_policy: V2SourcePolicy::Default,
            empty: false,
            fallbacks: V2EmitFallbacks::default(),
        };
        let mk_ctx = |mode: RuleMode| EmitContext {
            pack_id: "third.party",
            rule_id: "r1",
            scene_id: SceneId::from_scene_str("third.party:s1"),
            mode,
            package: "com.eg.android.AlipayGphone",
            auto_currency_var: Some("cur"),
            version_unknown: false,
            participating_lines: vec![0],
            min_conf_permille: 900,
            low_confidence: false,
        };

        // 0 元 -> AmountInvalid
        let mut frame = BTreeMap::new();
        frame.insert("amt".into(), V2Value::AmountCents(0));
        assert_eq!(
            exec_emit(
                &base_emit,
                mk_ctx(RuleMode::A11y),
                &defs,
                &frame,
                &ctx,
                &mut b
            )
            .unwrap_err(),
            StepAbort::Reason {
                code: ReasonCode::AmountInvalid,
                text: None
            }
        );

        // i64::MIN -> NumberOverflow
        frame.insert("amt".into(), V2Value::AmountCents(i64::MIN));
        assert_eq!(
            exec_emit(
                &base_emit,
                mk_ctx(RuleMode::A11y),
                &defs,
                &frame,
                &ctx,
                &mut b
            )
            .unwrap_err(),
            StepAbort::Reason {
                code: ReasonCode::NumberOverflow,
                text: None
            }
        );

        // 正常命中 + sourcePolicy + category_overrides
        frame.insert("amt".into(), V2Value::AmountCents(-1234));
        frame.insert("m".into(), V2Value::String("瑞幸咖啡".into()));
        frame.insert("acct".into(), V2Value::String("花呗".into()));
        frame.insert("ord".into(), V2Value::String("1234567890".into()));
        let mut res = exec_emit(
            &base_emit,
            mk_ctx(RuleMode::A11y),
            &defs,
            &frame,
            &ctx,
            &mut b,
        )
        .unwrap();
        let draft = res.draft.as_ref().unwrap();
        assert_eq!(draft.amount, 1234);
        assert_eq!(draft.note, "瑞幸咖啡");
        assert_eq!(draft.source, "auto:sub:third.party:r1");
        apply_category_overrides(&mut res, &[("瑞幸".into(), "咖啡饮品".into())]);
        assert_eq!(res.category_name.as_deref(), Some("咖啡饮品"));

        // empty: true -> draft None, 保留 hints
        let empty_emit = V2EmitSpec {
            amount: None,
            empty: true,
            page_kind: PageKind::BillDetail,
            ..base_emit.clone()
        };
        let empty_res = exec_emit(
            &empty_emit,
            mk_ctx(RuleMode::A11y),
            &defs,
            &frame,
            &ctx,
            &mut b,
        )
        .unwrap();
        assert!(empty_res.draft.is_none());
        assert_eq!(empty_res.page, PageKind::BillDetail);
        assert_eq!(empty_res.merchant.as_deref(), Some("瑞幸咖啡"));
        assert_eq!(empty_res.account_name.as_deref(), Some("花呗"));

        // OCR 模式自动取 auto_currency_var + 时间缺失 reject
        frame.insert("cur".into(), V2Value::String("USD".into()));
        assert_eq!(
            exec_emit(
                &base_emit,
                mk_ctx(RuleMode::Ocr),
                &defs,
                &frame,
                &ctx,
                &mut b
            )
            .unwrap_err(),
            StepAbort::Reason {
                code: ReasonCode::TimeInvalid,
                text: None
            }
        );
        frame.insert("t".into(), V2Value::Int(1_760_000_000_000));
        let ocr_emit = V2EmitSpec {
            time: Some(single_ph("t")),
            time_fallback: V2EmitTimeFallback::Reject,
            ..base_emit
        };
        let ocr_res = exec_emit(
            &ocr_emit,
            mk_ctx(RuleMode::Ocr),
            &defs,
            &frame,
            &ctx,
            &mut b,
        )
        .unwrap();
        assert_eq!(ocr_res.currency.as_deref(), Some("USD"));
    }
}
