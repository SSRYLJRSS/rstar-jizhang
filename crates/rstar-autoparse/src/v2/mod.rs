//! rule-pack-v2 内部模块（I1：IR、值、三级预算、定义查询、来源派生）。
//!
//! 暴露面严格压至 `pub(crate)`；`rstar_autoparse::v2compile::V2CompiledPack` 等类型
//! 由 `v2compile` 再导出，避免扩大 crate 公共 API。

pub(crate) mod budget;
pub(crate) mod defs;
pub(crate) mod ir;
pub(crate) mod kernels;
pub(crate) mod source;
pub(crate) mod value;

#[allow(unused_imports)]
pub(crate) use budget::{
    Budget, BudgetScope, ReasonCode, BUDGET_EVENT, BUDGET_PACK, BUDGET_RULE, MAX_DYNAMIC_LIST,
    MAX_SCALAR_LEN, MAX_TAKE_ALL,
};
#[allow(unused_imports)]
pub(crate) use defs::{eval_table, lookup_def_value, match_tokens, TableMatch};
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
pub(crate) use source::{derive_source, OFFICIAL_PACK_ID};
#[allow(unused_imports)]
pub(crate) use value::{
    check_scalar_len, format_amount_cents, render_template, resolve_path, StepAbort, V2Record,
    V2RuntimeCtx, V2Value,
};
