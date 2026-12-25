//! rule-pack-v2 内部模块（I1：IR、值、三级预算、定义查询、来源派生）。
//!
//! 暴露面严格压至 `pub(crate)`；`rstar_autoparse::v2compile::V2CompiledPack` 等类型
//! 由 `v2compile` 再导出，避免扩大 crate 公共 API。

pub(crate) mod budget;
pub(crate) mod defs;
pub(crate) mod direction;
pub(crate) mod emit;
pub(crate) mod eval;
pub(crate) mod extract;
pub(crate) mod ir;
pub(crate) mod kernels;
pub(crate) mod map;
pub(crate) mod ocr;
pub(crate) mod select;
#[cfg(test)]
mod simulate_parity;
pub(crate) mod source;
pub(crate) mod time;
pub(crate) mod transform;
pub(crate) mod validate;
pub(crate) mod value;

#[allow(unused_imports)]
pub(crate) use budget::{
    Budget, BudgetScope, ReasonCode, BUDGET_EVENT, BUDGET_PACK, BUDGET_RULE, MAX_DYNAMIC_LIST,
    MAX_SCALAR_LEN, MAX_TAKE_ALL,
};
#[allow(unused_imports)]
pub(crate) use defs::{eval_table, lookup_def_value, match_tokens, TableMatch};
#[allow(unused_imports)]
pub(crate) use direction::{
    exec_direction, resolve_direction_ocr, DirectionOutput, OcrDirectionCtx,
};
#[allow(unused_imports)]
pub(crate) use emit::{apply_category_overrides, exec_emit, EmitContext, V2EvalResult};
#[allow(unused_imports)]
pub(crate) use eval::{
    eval_a11y, eval_a11y_with_trace, eval_notification, eval_notification_with_trace, eval_ocr,
    eval_ocr_with_trace, eval_when, EvalOutcome, EventView, V2DiagEvent, V2EvalTrace,
    V2OcrEvalOutcome,
};
#[allow(unused_imports)]
pub(crate) use extract::{exec_extract, extend_continuation_lines, reduce_multiple, ExtractOutput};
#[allow(unused_imports)]
pub(crate) use ir::*;
#[allow(unused_imports)]
pub(crate) use kernels::{
    bare_cents, builtin_money, category_for_v2, dot_two, extract_number, group_total,
    meal_category_by_hour_v2, merchant_guess, notification_amount, ocr_order_id_str,
    ocr_signed_amount, packet_sender, pdd_split_pay, to_cents, unionpay_mixed_node,
    unionpay_split_node, BuiltinMoneyParams, PddSplitPayState, SignKind, UnionpayState,
};
#[allow(unused_imports)]
pub(crate) use map::{exec_map, match_by_hour};
#[allow(unused_imports)]
pub(crate) use ocr::{
    build_ocr_diag, build_ordered_lines_record, compute_min_conf_permille, exec_ocr_step,
    ocr_error_default_reason, ocr_error_diag_name, ocr_error_priority, record_ocr_error_slot,
    OcrStepOutput,
};
#[allow(unused_imports)]
pub(crate) use select::{exec_select, find_label_occurrence, OcrAnchorFn, SelectOutput};
#[allow(unused_imports)]
pub(crate) use source::{derive_source, OFFICIAL_PACK_ID};
#[allow(unused_imports)]
pub(crate) use time::{
    exec_time, local_hour, parse_english_ocr_time, parse_v1_datetime_utc8, TimeOutput,
};
#[allow(unused_imports)]
pub(crate) use transform::{
    apply_trim, exec_transform, normalize_width, trim_ascii, trim_unicode, TransformOutput,
};
#[allow(unused_imports)]
pub(crate) use validate::{exec_validate, parse_ocr_diag_token, ValidateOutcome, OCR_DIAG_TOKENS};
#[allow(unused_imports)]
pub(crate) use value::{
    check_scalar_len, format_amount_cents, render_template, resolve_path, StepAbort, V2Record,
    V2RuntimeCtx, V2Value,
};
