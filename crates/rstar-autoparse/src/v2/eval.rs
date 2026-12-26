//! rule-pack-v2 单包/规则求值器：P1 `when`、`branch`、扁平帧、`EvalOutcome` 三态、
//! 版本组序（a11y/notice）与 OCR 专用声明序及版本前探针（规范 §5 / §6.1 / §6.11 / ADR-0103 / ADR-0104）。

#![allow(dead_code)]

use std::collections::BTreeMap;

use crate::catalog::{RuleMode, SceneId};
use crate::ocr::{
    build_generic_excluded, next_line_below, same_row_right_text, spec_matches_pkg, OcrInput,
    OcrLine, OcrParseError, OrderedLines, NEGATION_TOKENS,
};
use crate::overrides::Overrides;
use crate::v1rules::V1VersionConstraint;
use crate::v2::budget::{Budget, BudgetScope, ReasonCode, MAX_DYNAMIC_LIST};
use crate::v2::defs::match_tokens;
use crate::v2::direction::{exec_direction, OcrDirectionCtx};
use crate::v2::emit::{exec_emit, EmitContext, V2EvalResult};
use crate::v2::extract::{exec_extract, extend_continuation_lines};
use crate::v2::ir::{
    V2Anchor, V2Check, V2Cmp, V2CompiledApp, V2CompiledDefs, V2CompiledPack, V2CompiledRule,
    V2DefValue, V2ExtractKind, V2InValues, V2OcrAction, V2OcrAnchorKind, V2OnFail, V2Operand,
    V2SelectSort, V2SourceSpec, V2Step, V2TextPredOp, V2When, V2WhenAtom, V2WhenComb, V2WhenV1,
    V2WhenV1Cond,
};
use crate::v2::map::exec_map;
use crate::v2::ocr::{
    build_ordered_lines_record, compute_min_conf_permille, exec_ocr_step, record_ocr_error_slot,
};
use crate::v2::select::{exec_select, OcrAnchorFn};
use crate::v2::time::exec_time;
use crate::v2::transform::exec_transform;
use crate::v2::validate::{exec_validate, ValidateOutcome};
use crate::v2::value::{resolve_path, StepAbort, V2Record, V2RuntimeCtx, V2Value};
use crate::{PageInput, VersionInfo};

/// 三态求值结果（规范 §5.1）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum EvalOutcome {
    /// 未命中或普通规则失败，继续后续候选。
    Continue,
    /// 命中规则（含 `emit.empty: true` 的 `draft: None` 形状）。
    Matched(Box<V2EvalResult>),
    /// `validate` `onFail: "stop"` 命中，终止同一事件后续规则/包/builtin。
    Stop(String),
}

/// OCR 单包求值结果（保留 13 变体待聚合槽位与 `stop` 元数据）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum V2OcrEvalOutcome {
    /// 无规则命中；携带按 §8.3 优先级聚合的 `(OcrParseError, ReasonCode)` 槽位。
    Continue {
        error_slot: Option<(OcrParseError, ReasonCode)>,
        last_reason_code: Option<ReasonCode>,
        last_reason_text: Option<String>,
    },
    /// 命中规则（覆盖检查由 I5 在提交前执行）。
    Matched(Box<V2EvalResult>),
    /// `validate` `onFail: "stop"` 命中。
    Stop {
        stop_token: String,
        ocr_error: Option<OcrParseError>,
        reason_code: ReasonCode,
        reason_text: Option<String>,
        version_unknown: bool,
        rule_id: String,
        scene_id: SceneId,
    },
}

/// 单条内部诊断事件。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct V2DiagEvent {
    pub(crate) rule_id: String,
    pub(crate) reason_code: ReasonCode,
    pub(crate) reason_text: Option<String>,
    pub(crate) budget_scope: Option<BudgetScope>,
}

/// 单包求值诊断追踪（供 I5/I7 `simulate_parity.rs` 检查内部原因码与优先级）。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct V2EvalTrace {
    pub(crate) diag_events: Vec<V2DiagEvent>,
    pub(crate) last_reason_code: Option<ReasonCode>,
    pub(crate) last_reason_text: Option<String>,
    pub(crate) ocr_slot: Option<(OcrParseError, ReasonCode)>,
    pub(crate) matched_rule_id: Option<String>,
    pub(crate) scene_id: Option<SceneId>,
    pub(crate) version_unknown: bool,
}

/// 事件级输入视图（统一 `a11y` / `notice` / `ocr` 三模式）。
#[derive(Clone)]
pub(crate) struct EventView<'a> {
    pub(crate) mode: RuleMode,
    pub(crate) package: &'a str,
    pub(crate) activity: Option<&'a str>,
    pub(crate) texts: &'a [String],
    pub(crate) extra_activities: &'a [String],
    pub(crate) ocr_lines: &'a [OcrLine],
    pub(crate) runtime: V2RuntimeCtx,
}

fn scene_id_for(_pack_id: &str, scene: &str) -> SceneId {
    SceneId::from_scene_str(scene)
}

fn ascii_trim_v1(s: &str) -> &str {
    s.trim_matches(|c: char| {
        matches!(
            c,
            '\u{0009}' | '\u{000A}' | '\u{000B}' | '\u{000C}' | '\u{000D}' | '\u{0020}'
        )
    })
}

fn has_version_evidence(version: &VersionInfo<'_>) -> bool {
    version
        .name
        .map(ascii_trim_v1)
        .is_some_and(|n| !n.is_empty())
        || version.code.is_some_and(|c| c >= 0)
}

/// v2 版本约束匹配（复用 `V1VersionConstraint::matches_version`，仅用于 OCR 声明序）。
fn check_rule_version(
    constraint: &V1VersionConstraint,
    version: &VersionInfo<'_>,
    ignore_version: bool,
) -> (bool, bool) {
    if constraint.is_any() || ignore_version {
        return (true, false);
    }
    if !has_version_evidence(version) {
        return (true, true);
    }
    (constraint.matches_version(version), false)
}

/// `a11y`/`notice` 版本组（与 `v1rules::V1VersionGroup` 排序及分组语义一致）。
struct V2VersionGroup<'a> {
    id: &'a str,
    constraint: &'a V1VersionConstraint,
    first_index: usize,
    rule_indices: Vec<usize>,
}

/// `a11y`/`notice` 版本组排序（tier1 names_any → tier2 prefix(标量降序) → tier3 codes/exclude → tier4 none）。
fn v2_version_groups(app: &V2CompiledApp) -> Vec<V2VersionGroup<'_>> {
    let tier = |c: &V1VersionConstraint| -> u8 {
        if !c.names_any.is_empty() {
            1
        } else if c.prefix.is_some() {
            2
        } else if c.codes_min.is_some()
            || c.codes_max.is_some()
            || !c.codes_any.is_empty()
            || !c.exclude_codes.is_empty()
        {
            3
        } else {
            4
        }
    };
    let mut groups: Vec<V2VersionGroup<'_>> = Vec::new();
    for (idx, rule) in app.rules.iter().enumerate() {
        if let Some(g) = groups.iter_mut().find(|g| g.id == rule.version_group_id) {
            g.rule_indices.push(idx);
        } else {
            groups.push(V2VersionGroup {
                id: rule.version_group_id.as_str(),
                constraint: &rule.version,
                first_index: idx,
                rule_indices: vec![idx],
            });
        }
    }
    groups.sort_by(|a, b| {
        let ta = tier(a.constraint);
        let tb = tier(b.constraint);
        ta.cmp(&tb)
            .then_with(|| {
                if ta == 2 {
                    let la = a
                        .constraint
                        .prefix
                        .as_deref()
                        .map(|p| p.chars().count())
                        .unwrap_or(0);
                    let lb = b
                        .constraint
                        .prefix
                        .as_deref()
                        .map(|p| p.chars().count())
                        .unwrap_or(0);
                    lb.cmp(&la)
                } else {
                    std::cmp::Ordering::Equal
                }
            })
            .then_with(|| a.first_index.cmp(&b.first_index))
    });
    groups
}

const ZH_EXPENSE_ANCHORS: &[&str] = &[
    "支付成功",
    "付款成功",
    "扣款成功",
    "消费成功",
    "已支付",
    "交易成功",
    "付款完成",
];
const ZH_INCOME_ANCHORS: &[&str] = &["收款成功", "收款到账", "已到账", "已收款", "已存入零钱"];
const MERCHANT_TRANSFER_INCOME_ANCHORS: &[&str] = &[
    "商家转账",
    "收款成功",
    "收款到账",
    "已到账",
    "已收款",
    "已存入零钱",
];
const EN_EXPENSE_ANCHORS: &[&str] = &["Payment Successful", "Payment Completed"];
const EN_INCOME_ANCHORS: &[&str] = &["Payment Received", "Payment Received Successfully"];

fn tokenize_ascii_alnum_lower(text: &str) -> Vec<String> {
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

fn ocr_en_phrase_matches_guarded(text: &str, phrase: &str) -> bool {
    let hay = tokenize_ascii_alnum_lower(text);
    if hay.iter().any(|t| NEGATION_TOKENS.contains(&t.as_str())) {
        return false;
    }
    let ndl = tokenize_ascii_alnum_lower(phrase);
    !ndl.is_empty() && hay.len() >= ndl.len() && hay.windows(ndl.len()).any(|w| w == ndl)
}

/// 按规则 id 或非排除行内容选择 OCR 方向锚点集与语言标志（规范 §8.2 / `rule_sim.py:5243-5296`）。
fn select_ocr_direction_anchors(
    rule_id: &str,
    texts: &[String],
    excluded: &[bool],
    order: &[usize],
) -> (&'static [&'static str], &'static [&'static str], bool) {
    let set = match rule_id {
        "wechat.ocr.merchant_transfer" => "merchant",
        "wechat.ocr.pay_detail_en" | "wechat.ocr.receive_detail_en" => "en",
        "wechat.ocr.pay_detail" | "wechat.ocr.bill_detail" | "alipay.ocr.bill_detail" => "zh",
        _ => {
            let has_merchant = order.iter().any(|&i| {
                !excluded.get(i).copied().unwrap_or(false)
                    && texts.get(i).is_some_and(|t| t.contains("商家转账"))
            });
            if has_merchant {
                "merchant"
            } else {
                let has_en = order.iter().any(|&i| {
                    if excluded.get(i).copied().unwrap_or(false) {
                        return false;
                    }
                    texts.get(i).is_some_and(|t| {
                        EN_EXPENSE_ANCHORS
                            .iter()
                            .chain(EN_INCOME_ANCHORS.iter())
                            .any(|anchor| ocr_en_phrase_matches_guarded(t, anchor))
                    })
                });
                if has_en {
                    "en"
                } else {
                    "zh"
                }
            }
        }
    };
    match set {
        "merchant" => (ZH_EXPENSE_ANCHORS, MERCHANT_TRANSFER_INCOME_ANCHORS, false),
        "en" => (EN_EXPENSE_ANCHORS, EN_INCOME_ANCHORS, true),
        _ => (ZH_EXPENSE_ANCHORS, ZH_INCOME_ANCHORS, false),
    }
}

fn ocr_line_to_value(l: &OcrLine) -> V2Value {
    V2Value::Record(Box::new(V2Record::OcrLine {
        text: l.text.clone(),
        left: i64::from(l.left),
        top: i64::from(l.top),
        right: i64::from(l.right),
        bottom: i64::from(l.bottom),
        conf_permille: i64::from(l.conf_permille),
    }))
}

fn resolve_source(
    source: &V2SourceSpec,
    ev: &EventView<'_>,
    defs: &V2CompiledDefs,
    frame: &BTreeMap<String, V2Value>,
    budget: &mut Budget,
) -> Result<V2Value, BudgetScope> {
    Ok(match source {
        V2SourceSpec::A11yTexts | V2SourceSpec::NoticeTexts => {
            V2Value::Array(ev.texts.iter().cloned().map(V2Value::String).collect())
        }
        V2SourceSpec::A11yActivity => ev
            .activity
            .map_or(V2Value::Missing, |a| V2Value::String(a.to_string())),
        V2SourceSpec::A11yExtraActivities => {
            if ev.extra_activities.len() > MAX_DYNAMIC_LIST {
                budget.mark_exceeded();
                return Err(BudgetScope::Rule);
            }
            V2Value::Array(
                ev.extra_activities
                    .iter()
                    .cloned()
                    .map(V2Value::String)
                    .collect(),
            )
        }
        V2SourceSpec::A11yPackage => V2Value::String(ev.package.to_string()),
        V2SourceSpec::NoticeTitle => ev
            .texts
            .first()
            .map_or(V2Value::Missing, |s| V2Value::String(s.clone())),
        V2SourceSpec::NoticeBody => {
            if ev.texts.len() > 1 {
                V2Value::String(ev.texts[1..].join(" "))
            } else {
                V2Value::Missing
            }
        }
        V2SourceSpec::OcrLines => {
            V2Value::Array(ev.ocr_lines.iter().map(ocr_line_to_value).collect())
        }
        V2SourceSpec::OcrRows => {
            let ordered = OrderedLines::new(ev.ocr_lines);
            V2Value::Array(
                ordered
                    .rows
                    .into_iter()
                    .map(|r| {
                        V2Value::Array(
                            r.into_iter()
                                .map(|i| V2Value::Int(i64::try_from(i).unwrap_or(0)))
                                .collect(),
                        )
                    })
                    .collect(),
            )
        }
        V2SourceSpec::Now => V2Value::Int(ev.runtime.now_ms),
        V2SourceSpec::EventHour => ev.runtime.event_hour.map_or(V2Value::Missing, V2Value::Int),
        V2SourceSpec::EventUtcOffsetMs => V2Value::Int(ev.runtime.utc_offset_ms),
        V2SourceSpec::Literal => V2Value::Missing,
        V2SourceSpec::Value(path) => resolve_path(frame, &ev.runtime, path),
        V2SourceSpec::DefValues(key) => match defs.values.get(key) {
            Some(V2DefValue::String(s)) => V2Value::String(s.clone()),
            Some(V2DefValue::Int(n)) => V2Value::Int(*n),
            Some(V2DefValue::StringArray(items)) => {
                V2Value::Array(items.iter().cloned().map(V2Value::String).collect())
            }
            Some(V2DefValue::IntArray(items)) => {
                V2Value::Array(items.iter().copied().map(V2Value::Int).collect())
            }
            None => V2Value::Missing,
        },
    })
}

fn elem_as_text(val: &V2Value) -> Option<&str> {
    match val {
        V2Value::String(s) => Some(s.as_str()),
        V2Value::Record(r) => match r.as_ref() {
            V2Record::OcrLine { text, .. } => Some(text.as_str()),
            _ => None,
        },
        _ => None,
    }
}

fn has_ocr_negation_token(s: &str) -> bool {
    let mut cur = String::new();
    for ch in s.chars() {
        if ch.is_ascii_alphanumeric() {
            cur.push(ch.to_ascii_lowercase());
        } else if !cur.is_empty() {
            if NEGATION_TOKENS.contains(&cur.as_str()) {
                return true;
            }
            cur.clear();
        }
    }
    !cur.is_empty() && NEGATION_TOKENS.contains(&cur.as_str())
}

fn fold_ascii(s: &str, ci: bool) -> String {
    if ci {
        s.to_ascii_lowercase()
    } else {
        s.to_string()
    }
}

fn match_text_pred(
    hay: &str,
    op: V2TextPredOp,
    needle: &str,
    ci: bool,
    guard: bool,
    budget: &mut Budget,
) -> Result<bool, BudgetScope> {
    let h = fold_ascii(hay, ci);
    let n = fold_ascii(needle, ci);
    match op {
        V2TextPredOp::Exact | V2TextPredOp::AbsentExact => Ok(h == n),
        V2TextPredOp::Contains | V2TextPredOp::AbsentContains | V2TextPredOp::NotContains => {
            Ok(h.contains(&n))
        }
        V2TextPredOp::Prefix | V2TextPredOp::AbsentPrefix | V2TextPredOp::NotPrefix => {
            Ok(h.starts_with(&n))
        }
        V2TextPredOp::Suffix => Ok(h.ends_with(&n)),
        V2TextPredOp::Token | V2TextPredOp::TokenGuarded => {
            let use_guard = guard || op == V2TextPredOp::TokenGuarded;
            if use_guard && has_ocr_negation_token(hay) {
                return Ok(false);
            }
            match_tokens(hay, needle, ci, budget)
        }
    }
}

fn cmp_i64(left: i64, cmp: V2Cmp, right: i64) -> bool {
    match cmp {
        V2Cmp::Eq => left == right,
        V2Cmp::Ne => left != right,
        V2Cmp::Lt => left < right,
        V2Cmp::Le => left <= right,
        V2Cmp::Gt => left > right,
        V2Cmp::Ge => left >= right,
    }
}

fn eval_when_atom(
    atom: &V2WhenAtom,
    elem_opt: Option<&V2Value>,
    ev: &EventView<'_>,
    defs: &V2CompiledDefs,
    frame: &BTreeMap<String, V2Value>,
    budget: &mut Budget,
) -> Result<bool, BudgetScope> {
    eval_when_atom_inner(atom, elem_opt, ev, defs, frame, budget, None)
}

fn eval_when_atom_inner(
    atom: &V2WhenAtom,
    elem_opt: Option<&V2Value>,
    ev: &EventView<'_>,
    defs: &V2CompiledDefs,
    frame: &BTreeMap<String, V2Value>,
    budget: &mut Budget,
    participating: Option<&mut Vec<usize>>,
) -> Result<bool, BudgetScope> {
    match atom {
        V2WhenAtom::Text {
            source,
            op,
            text,
            ascii_case_insensitive,
            ocr_negation_guard,
        } => {
            let val = match (elem_opt, source) {
                (Some(e), None) => e.clone(),
                (_, Some(src)) => resolve_source(src, ev, defs, frame, budget)?,
                (None, None) => {
                    let def_src = match ev.mode {
                        RuleMode::Ocr => V2SourceSpec::OcrLines,
                        RuleMode::Notice => V2SourceSpec::NoticeTexts,
                        RuleMode::A11y => V2SourceSpec::A11yTexts,
                    };
                    resolve_source(&def_src, ev, defs, frame, budget)?
                }
            };
            let is_neg = matches!(
                op,
                V2TextPredOp::AbsentExact
                    | V2TextPredOp::AbsentContains
                    | V2TextPredOp::AbsentPrefix
                    | V2TextPredOp::NotPrefix
                    | V2TextPredOp::NotContains
            );
            let ocr_ordered_source = match source {
                Some(V2SourceSpec::OcrLines) => true,
                None => ev.mode == RuleMode::Ocr && elem_opt.is_none(),
                _ => false,
            };
            let entries: Vec<(String, Option<usize>)> = match val {
                V2Value::Missing => Vec::new(),
                // 仅 `ocr.lines`（显式或 OCR 模式缺省 source）按几何阅读序取首个命中；
                // `value:<subset>` 等数组保持自身顺序，避免下标与序列错位（ADR-0104）。
                V2Value::Array(items) if ocr_ordered_source => {
                    let ordered = OrderedLines::new(ev.ocr_lines);
                    ordered
                        .order
                        .iter()
                        .filter_map(|&i| {
                            let item = items.get(i)?;
                            elem_as_text(item).map(|s| (s.to_string(), Some(i)))
                        })
                        .collect()
                }
                V2Value::Array(items) => items
                    .iter()
                    .enumerate()
                    .filter_map(|(i, item)| {
                        let idx = (ev.mode == RuleMode::Ocr
                            && matches!(
                                item,
                                V2Value::Record(r) if matches!(r.as_ref(), V2Record::OcrLine { .. })
                            ))
                        .then_some(i);
                        elem_as_text(item).map(|s| (s.to_string(), idx))
                    })
                    .collect(),
                other => elem_as_text(&other)
                    .map(|s| vec![(s.to_string(), None)])
                    .unwrap_or_default(),
            };
            let units = u32::try_from(entries.len().max(1)).unwrap_or(u32::MAX);
            budget.charge(units)?;
            if entries.is_empty() {
                return Ok(is_neg);
            }
            let mut matched_any = false;
            let mut first_hit_idx: Option<usize> = None;
            for (entry_text, idx_opt) in &entries {
                let hit = match_text_pred(
                    entry_text,
                    *op,
                    text,
                    *ascii_case_insensitive,
                    *ocr_negation_guard,
                    budget,
                )?;
                if hit {
                    if !matched_any {
                        first_hit_idx = *idx_opt;
                    }
                    matched_any = true;
                    if !is_neg {
                        break;
                    }
                }
            }
            if matched_any && !is_neg {
                if let (Some(i), Some(p)) = (first_hit_idx, participating) {
                    p.push(i);
                }
            }
            Ok(if is_neg { !matched_any } else { matched_any })
        }
        V2WhenAtom::InList {
            source,
            negated,
            values,
        } => {
            let val = resolve_source(source, ev, defs, frame, budget)?;
            let list: Vec<String> = match values {
                V2InValues::Static(items) => items.clone(),
                V2InValues::ValueRef(key) => match defs.values.get(key) {
                    Some(V2DefValue::StringArray(items)) => items.clone(),
                    _ => Vec::new(),
                },
                V2InValues::DynamicSource(src) => {
                    let dyn_val = resolve_source(src, ev, defs, frame, budget)?;
                    match dyn_val {
                        V2Value::Array(items) => items
                            .into_iter()
                            .filter_map(|v| match v {
                                V2Value::String(s) => Some(s),
                                _ => None,
                            })
                            .collect(),
                        _ => Vec::new(),
                    }
                }
            };
            let V2Value::String(target) = val else {
                budget.charge(1)?;
                return Ok(*negated);
            };
            if list.is_empty() {
                budget.charge(1)?;
                return Ok(*negated);
            }
            let mut found = false;
            for item in &list {
                budget.charge(1)?;
                if item == &target {
                    found = true;
                    break;
                }
            }
            Ok(if *negated { !found } else { found })
        }
        V2WhenAtom::Count {
            source,
            filter,
            cmp,
            value,
        } => {
            let arr = resolve_source(source, ev, defs, frame, budget)?;
            let items = match arr {
                V2Value::Array(v) => v,
                _ => Vec::new(),
            };
            let mut count = 0i64;
            for item in &items {
                budget.charge(1)?;
                let ok = match filter {
                    None => true,
                    Some(f) => eval_when_atom(f, Some(item), ev, defs, frame, budget)?,
                };
                if ok {
                    count += 1;
                }
            }
            Ok(cmp_i64(count, *cmp, *value))
        }
        V2WhenAtom::First { source, cond } => {
            let arr = resolve_source(source, ev, defs, frame, budget)?;
            let V2Value::Array(items) = arr else {
                return Ok(false);
            };
            let first = items
                .iter()
                .find(|v| elem_as_text(v).is_some_and(|s| !s.trim().is_empty()));
            match first {
                Some(el) => eval_when(cond, Some(el), ev, defs, frame, budget),
                None => Ok(false),
            }
        }
        V2WhenAtom::Nth {
            source,
            index,
            cond,
        } => {
            let arr = resolve_source(source, ev, defs, frame, budget)?;
            let V2Value::Array(items) = arr else {
                return Ok(false);
            };
            match items.get(*index) {
                Some(el) => eval_when(cond, Some(el), ev, defs, frame, budget),
                None => Ok(false),
            }
        }
        V2WhenAtom::Unique { source, filter } => {
            let arr = resolve_source(source, ev, defs, frame, budget)?;
            let V2Value::Array(items) = arr else {
                return Ok(false);
            };
            let mut hits = 0usize;
            for item in &items {
                budget.charge(1)?;
                if eval_when_atom(filter, Some(item), ev, defs, frame, budget)? {
                    hits += 1;
                    if hits > 1 {
                        return Ok(false);
                    }
                }
            }
            Ok(hits == 1)
        }
        V2WhenAtom::IntCmp { left, cmp, right } => {
            budget.charge(1)?;
            let lv = match resolve_path(frame, &ev.runtime, left) {
                V2Value::Int(n) | V2Value::AmountCents(n) => n,
                _ => return Ok(false),
            };
            let rv = match right {
                V2Operand::IntLit(n) => *n,
                V2Operand::Path(p) => match resolve_path(frame, &ev.runtime, p) {
                    V2Value::Int(n) | V2Value::AmountCents(n) => n,
                    _ => return Ok(false),
                },
                _ => return Ok(false),
            };
            Ok(cmp_i64(lv, *cmp, rv))
        }
        V2WhenAtom::ValueEq { left, right } => {
            budget.charge(1)?;
            let lv = resolve_path(frame, &ev.runtime, left);
            let rv = match right {
                V2Operand::Path(p) => resolve_path(frame, &ev.runtime, p),
                V2Operand::StrLit(s) => V2Value::String(s.clone()),
                V2Operand::IntLit(n) => V2Value::Int(*n),
                V2Operand::BoolLit(b) => V2Value::Bool(*b),
            };
            match (&lv, &rv) {
                (V2Value::Missing, _) | (_, V2Value::Missing) => Ok(false),
                _ => Ok(lv == rv),
            }
        }
    }
}

fn eval_v1_cond(
    cond: &V2WhenV1Cond,
    texts: &[String],
    budget: &mut Budget,
) -> Result<bool, BudgetScope> {
    budget.charge(1)?;
    Ok(match cond {
        V2WhenV1Cond::Text(needle) => texts.iter().any(|t| t.contains(needle.as_str())),
        V2WhenV1Cond::Pair { label, value } => {
            let take = value.as_deref().unwrap_or("nextLine");
            if !matches!(take, "sameLine" | "nextLine" | "nextText") {
                return Ok(false);
            }
            crate::v1rules::label_value(texts, label, take).is_some()
        }
    })
}

fn eval_when_v1(
    w: &V2WhenV1,
    ev: &EventView<'_>,
    budget: &mut Budget,
) -> Result<bool, BudgetScope> {
    budget.charge(1)?;
    if !w.activity_ids.is_empty() {
        let Some(act) = ev.activity else {
            return Ok(false);
        };
        if !w.activity_ids.iter().any(|id| id == act) {
            return Ok(false);
        }
    }
    if let Some(act) = ev.activity {
        if w.exclude_activity_ids.iter().any(|id| id == act) {
            return Ok(false);
        }
    }
    let texts_owned: Vec<String>;
    let texts: &[String] = if ev.mode == RuleMode::Ocr {
        texts_owned = OrderedLines::new(ev.ocr_lines).ordered_texts();
        &texts_owned
    } else {
        ev.texts
    };
    for c in &w.all {
        if !eval_v1_cond(c, texts, budget)? {
            return Ok(false);
        }
    }
    if !w.any.is_empty() {
        let mut any_ok = false;
        for c in &w.any {
            if eval_v1_cond(c, texts, budget)? {
                any_ok = true;
                break;
            }
        }
        if !any_ok {
            return Ok(false);
        }
    }
    for c in &w.none {
        if eval_v1_cond(c, texts, budget)? {
            return Ok(false);
        }
    }
    Ok(true)
}

fn eval_when_comb_inner(
    comb: &V2WhenComb,
    elem_opt: Option<&V2Value>,
    ev: &EventView<'_>,
    defs: &V2CompiledDefs,
    frame: &BTreeMap<String, V2Value>,
    budget: &mut Budget,
    mut participating: Option<&mut Vec<usize>>,
) -> Result<bool, BudgetScope> {
    if let Some(inner) = &comb.not {
        return Ok(!eval_when_inner(
            inner, elem_opt, ev, defs, frame, budget, None,
        )?);
    }
    for c in &comb.all {
        if !eval_when_inner(
            c,
            elem_opt,
            ev,
            defs,
            frame,
            budget,
            participating.as_deref_mut(),
        )? {
            return Ok(false);
        }
    }
    if !comb.any.is_empty() {
        let mut ok = false;
        for c in &comb.any {
            if eval_when_inner(
                c,
                elem_opt,
                ev,
                defs,
                frame,
                budget,
                participating.as_deref_mut(),
            )? {
                ok = true;
                break;
            }
        }
        if !ok {
            return Ok(false);
        }
    }
    for c in &comb.none {
        if eval_when_inner(c, elem_opt, ev, defs, frame, budget, None)? {
            return Ok(false);
        }
    }
    Ok(true)
}

fn eval_when_inner(
    cond: &V2When,
    elem_opt: Option<&V2Value>,
    ev: &EventView<'_>,
    defs: &V2CompiledDefs,
    frame: &BTreeMap<String, V2Value>,
    budget: &mut Budget,
    participating: Option<&mut Vec<usize>>,
) -> Result<bool, BudgetScope> {
    match cond {
        V2When::AlwaysTrue => Ok(true),
        V2When::V1(v1) => eval_when_v1(v1, ev, budget),
        V2When::Comb(comb) => {
            eval_when_comb_inner(comb, elem_opt, ev, defs, frame, budget, participating)
        }
        V2When::Atom(atom) => {
            eval_when_atom_inner(atom, elem_opt, ev, defs, frame, budget, participating)
        }
    }
}

/// 求值 `when` 条件树（根级或元素级）。
pub(crate) fn eval_when(
    cond: &V2When,
    elem_opt: Option<&V2Value>,
    ev: &EventView<'_>,
    defs: &V2CompiledDefs,
    frame: &BTreeMap<String, V2Value>,
    budget: &mut Budget,
) -> Result<bool, BudgetScope> {
    eval_when_inner(cond, elem_opt, ev, defs, frame, budget, None)
}

/// 规则步骤执行终止信号。
enum RuleFlow {
    Done,
    Matched(Box<V2EvalResult>),
    Abort {
        reason_code: ReasonCode,
        reason_text: Option<String>,
        ocr_error: Option<OcrParseError>,
        budget_scope: Option<BudgetScope>,
    },
    Stop {
        stop_token: String,
        ocr_error: Option<OcrParseError>,
        reason_code: ReasonCode,
        reason_text: Option<String>,
    },
}

fn map_reason_to_ocr_error(code: ReasonCode, is_standalone_amount: bool) -> Option<OcrParseError> {
    match code {
        ReasonCode::ExtractAmbiguous if is_standalone_amount => {
            Some(OcrParseError::MultipleAmounts)
        }
        ReasonCode::AmountInvalid => Some(OcrParseError::NoAmount),
        ReasonCode::TimeInvalid => Some(OcrParseError::NoTime),
        ReasonCode::CurrencyAmbiguous => Some(OcrParseError::CurrencyAmbiguous),
        ReasonCode::DirectionAmbiguous | ReasonCode::DirectionConflict => {
            Some(OcrParseError::DirectionAmbiguous)
        }
        _ => None,
    }
}

#[allow(clippy::too_many_arguments)]
fn eval_steps(
    steps: &[V2Step],
    pack_id: &str,
    rule: &V2CompiledRule,
    scene_id: &SceneId,
    version_unknown: bool,
    ev: &EventView<'_>,
    defs: &V2CompiledDefs,
    frame: &mut BTreeMap<String, V2Value>,
    participating: &mut Vec<usize>,
    ocr_slot: &mut Option<(OcrParseError, ReasonCode)>,
    budget: &mut Budget,
) -> RuleFlow {
    for step in steps {
        match step {
            V2Step::Select(spec) => {
                let src_val = match resolve_source(&spec.source, ev, defs, frame, budget) {
                    Ok(v) => v,
                    Err(scope) => {
                        return RuleFlow::Abort {
                            reason_code: ReasonCode::BudgetExceeded,
                            reason_text: None,
                            ocr_error: None,
                            budget_scope: Some(scope),
                        };
                    }
                };
                let raw_items = match src_val {
                    V2Value::Array(v) => v,
                    _ => Vec::new(),
                };
                let is_ocr_rows = ev.mode == RuleMode::Ocr
                    && spec.sort == V2SelectSort::OcrRows
                    && !ev.ocr_lines.is_empty();
                let ordered_ocr = is_ocr_rows.then(|| OrderedLines::new(ev.ocr_lines));
                let (items, orig_map): (Vec<V2Value>, Option<Vec<usize>>) =
                    if let Some(ref ord) = ordered_ocr {
                        let mut sorted = Vec::with_capacity(ord.order.len());
                        let mut map = Vec::with_capacity(ord.order.len());
                        for &orig_idx in &ord.order {
                            if let Some(it) = raw_items.get(orig_idx) {
                                sorted.push(it.clone());
                                map.push(orig_idx);
                            }
                        }
                        (sorted, Some(map))
                    } else {
                        (raw_items, None)
                    };
                let mut ocr_cb = |kind: V2OcrAnchorKind,
                                  idx_i64: i64,
                                  term: Option<&V2When>,
                                  b: &mut Budget|
                 -> Result<Option<(usize, Vec<usize>, String)>, BudgetScope> {
                    if ev.mode != RuleMode::Ocr || ev.ocr_lines.is_empty() {
                        return Ok(None);
                    }
                    let Ok(idx) = usize::try_from(idx_i64) else {
                        return Ok(None);
                    };
                    if idx >= ev.ocr_lines.len() {
                        return Ok(None);
                    }
                    let ord = OrderedLines::new(ev.ocr_lines);
                    match kind {
                        V2OcrAnchorKind::SameRowRight => {
                            if let Some((t, ls)) = same_row_right_text(&ord, idx) {
                                let units = u32::try_from(ls.len()).unwrap_or(u32::MAX);
                                b.charge(units)?;
                                let mut parts = Vec::with_capacity(1 + ls.len());
                                parts.push(idx);
                                parts.extend(ls);
                                Ok(Some((idx, parts, t)))
                            } else {
                                Ok(None)
                            }
                        }
                        V2OcrAnchorKind::NextLineBelow => {
                            if let Some((t, ls)) = next_line_below(&ord, idx) {
                                b.charge(1)?;
                                let mut parts = Vec::with_capacity(1 + ls.len());
                                parts.push(idx);
                                parts.extend(ls);
                                Ok(Some((idx, parts, t)))
                            } else {
                                Ok(None)
                            }
                        }
                        V2OcrAnchorKind::Continuation => {
                            let ord_val =
                                V2Value::Record(Box::new(build_ordered_lines_record(ev.ocr_lines)));
                            let res = extend_continuation_lines(
                                &ord_val,
                                idx_i64,
                                term,
                                8,
                                b,
                                |cond, line_txt, inner_b| {
                                    let lv = V2Value::String(line_txt.to_string());
                                    eval_when(cond, Some(&lv), ev, defs, frame, inner_b)
                                },
                            )?;
                            Ok(res.map(|(t, ls)| {
                                let parts = if ls.is_empty() { vec![idx] } else { ls };
                                (idx, parts, t)
                            }))
                        }
                    }
                };
                let cb_opt: Option<OcrAnchorFn<'_>> = if ev.mode == RuleMode::Ocr {
                    Some(&mut ocr_cb)
                } else {
                    None
                };
                let frame_ro = frame.clone();
                let res = exec_select(
                    spec,
                    &items,
                    &frame_ro,
                    &ev.runtime,
                    budget,
                    |atom, elem, b| eval_when_atom(atom, Some(elem), ev, defs, &frame_ro, b),
                    cb_opt,
                );
                let is_ocr_anchor = matches!(spec.anchor, Some(V2Anchor::Ocr { .. }));
                match res {
                    Ok(out) => {
                        if let Some(val) = out.value {
                            frame.insert(spec.as_name.clone(), val);
                        }
                        let mapped_idx = out.matched_index.and_then(|i| {
                            if is_ocr_anchor {
                                Some(i)
                            } else if let Some(ref map) = orig_map {
                                usize::try_from(i)
                                    .ok()
                                    .and_then(|u| map.get(u))
                                    .and_then(|&o| i64::try_from(o).ok())
                            } else {
                                Some(i)
                            }
                        });
                        if let Some(idx_name) = &spec.matched_index {
                            frame.insert(
                                idx_name.clone(),
                                mapped_idx.map_or(V2Value::Missing, V2Value::Int),
                            );
                        }
                        for p in out.participating_lines {
                            let orig = if is_ocr_anchor {
                                p
                            } else {
                                orig_map
                                    .as_ref()
                                    .and_then(|m| m.get(p).copied())
                                    .unwrap_or(p)
                            };
                            participating.push(orig);
                        }
                    }
                    Err(StepAbort::Budget(scope)) => {
                        return RuleFlow::Abort {
                            reason_code: ReasonCode::BudgetExceeded,
                            reason_text: None,
                            ocr_error: None,
                            budget_scope: Some(scope),
                        };
                    }
                    Err(StepAbort::Reason { code, text }) => {
                        return RuleFlow::Abort {
                            reason_code: code,
                            reason_text: text,
                            ocr_error: None,
                            budget_scope: None,
                        };
                    }
                }
            }
            V2Step::Transform(spec) => {
                let input = if spec.literal_value.is_some() {
                    V2Value::Missing
                } else {
                    match resolve_source(&spec.source, ev, defs, frame, budget) {
                        Ok(v) => v,
                        Err(scope) => {
                            return RuleFlow::Abort {
                                reason_code: ReasonCode::BudgetExceeded,
                                reason_text: None,
                                ocr_error: None,
                                budget_scope: Some(scope),
                            };
                        }
                    }
                };
                match exec_transform(spec, input, defs, budget) {
                    Ok(out) => {
                        if let Some(val) = out.value {
                            frame.insert(spec.as_name.clone(), val);
                        }
                        if let Some(idx_name) = &spec.matched_index {
                            frame.insert(
                                idx_name.clone(),
                                out.matched_index.map_or(V2Value::Missing, V2Value::Int),
                            );
                        }
                    }
                    Err(StepAbort::Budget(scope)) => {
                        return RuleFlow::Abort {
                            reason_code: ReasonCode::BudgetExceeded,
                            reason_text: None,
                            ocr_error: None,
                            budget_scope: Some(scope),
                        };
                    }
                    Err(StepAbort::Reason { code, text }) => {
                        return RuleFlow::Abort {
                            reason_code: code,
                            reason_text: text,
                            ocr_error: None,
                            budget_scope: None,
                        };
                    }
                }
            }
            V2Step::Extract(spec) => {
                let is_standalone = matches!(spec.kind, V2ExtractKind::StandaloneAmount { .. });
                let is_amount_kind = matches!(
                    spec.kind,
                    V2ExtractKind::BuiltinMoney { .. }
                        | V2ExtractKind::DotTwo { .. }
                        | V2ExtractKind::BareCents
                        | V2ExtractKind::OcrSignedAmount
                        | V2ExtractKind::GroupTotal { .. }
                        | V2ExtractKind::StandaloneAmount { .. }
                );
                let input = match resolve_source(&spec.source, ev, defs, frame, budget) {
                    Ok(v) => v,
                    Err(scope) => {
                        return RuleFlow::Abort {
                            reason_code: ReasonCode::BudgetExceeded,
                            reason_text: None,
                            ocr_error: None,
                            budget_scope: Some(scope),
                        };
                    }
                };
                let frame_ro = frame.clone();
                let res = exec_extract(
                    spec,
                    &input,
                    defs,
                    &frame_ro,
                    &ev.runtime,
                    budget,
                    |cond, line_txt, b| {
                        let lv = V2Value::String(line_txt.to_string());
                        eval_when(cond, Some(&lv), ev, defs, &frame_ro, b)
                    },
                );
                match res {
                    Ok(out) => {
                        if let Some((err, code)) = out.ocr_slot {
                            record_ocr_error_slot(ocr_slot, err, code);
                        }
                        if let Some(val) = out.value {
                            frame.insert(spec.as_name.clone(), val);
                        }
                        participating.extend(out.participating_lines);
                    }
                    Err(StepAbort::Budget(scope)) => {
                        return RuleFlow::Abort {
                            reason_code: ReasonCode::BudgetExceeded,
                            reason_text: None,
                            ocr_error: None,
                            budget_scope: Some(scope),
                        };
                    }
                    Err(StepAbort::Reason { code, text }) => {
                        // I3 N5：StandaloneAmount >1 -> (MultipleAmounts, ExtractAmbiguous)，
                        // required:true 0 命中 -> (NoAmount, AmountInvalid)；
                        // 非金额字段 ExtractAmbiguous 不映射 MultipleAmounts。
                        let ocr_err = if ev.mode == RuleMode::Ocr {
                            if code == ReasonCode::ExtractAmbiguous && is_amount_kind {
                                Some(OcrParseError::MultipleAmounts)
                            } else {
                                map_reason_to_ocr_error(code, is_standalone)
                            }
                        } else {
                            None
                        };
                        if let Some(e) = ocr_err {
                            record_ocr_error_slot(ocr_slot, e, code);
                        }
                        return RuleFlow::Abort {
                            reason_code: code,
                            reason_text: text,
                            ocr_error: ocr_err,
                            budget_scope: None,
                        };
                    }
                }
            }
            V2Step::Map(spec) => {
                let input = match &spec.source {
                    Some(src) => match resolve_source(src, ev, defs, frame, budget) {
                        Ok(v) => v,
                        Err(scope) => {
                            return RuleFlow::Abort {
                                reason_code: ReasonCode::BudgetExceeded,
                                reason_text: None,
                                ocr_error: None,
                                budget_scope: Some(scope),
                            };
                        }
                    },
                    None => V2Value::Missing,
                };
                match exec_map(spec, input, defs, &ev.runtime, budget) {
                    Ok(Some(val)) => {
                        frame.insert(spec.as_name.clone(), val);
                    }
                    Ok(None) => {}
                    Err(StepAbort::Budget(scope)) => {
                        return RuleFlow::Abort {
                            reason_code: ReasonCode::BudgetExceeded,
                            reason_text: None,
                            ocr_error: None,
                            budget_scope: Some(scope),
                        };
                    }
                    Err(StepAbort::Reason { code, text }) => {
                        return RuleFlow::Abort {
                            reason_code: code,
                            reason_text: text,
                            ocr_error: None,
                            budget_scope: None,
                        };
                    }
                }
            }
            V2Step::Direction(spec) => {
                let src_val = match &spec.source {
                    Some(src) => match resolve_source(src, ev, defs, frame, budget) {
                        Ok(v) => Some(v),
                        Err(scope) => {
                            return RuleFlow::Abort {
                                reason_code: ReasonCode::BudgetExceeded,
                                reason_text: None,
                                ocr_error: None,
                                budget_scope: Some(scope),
                            };
                        }
                    },
                    None => None,
                };
                let ocr_dir_bundle = if ev.mode == RuleMode::Ocr && !ev.ocr_lines.is_empty() {
                    let ord = OrderedLines::new(ev.ocr_lines);
                    let excluded = build_generic_excluded(&ord);
                    let texts: Vec<String> = ev.ocr_lines.iter().map(|l| l.text.clone()).collect();
                    Some((texts, excluded, ord.order))
                } else {
                    None
                };
                let ocr_ctx = ocr_dir_bundle.as_ref().map(|(texts, excluded, order)| {
                    let (expense_anchors, income_anchors, english) =
                        select_ocr_direction_anchors(&rule.id, texts, excluded, order);
                    OcrDirectionCtx {
                        ordered_texts: texts,
                        excluded,
                        order: Some(order.as_slice()),
                        expense_anchors,
                        income_anchors,
                        english,
                    }
                });
                match exec_direction(
                    spec,
                    src_val.as_ref(),
                    rule.emit.page_kind,
                    defs,
                    ocr_ctx.as_ref(),
                    budget,
                ) {
                    Ok(out) => {
                        frame.insert(
                            spec.as_name.clone(),
                            V2Value::String(out.target.as_str().to_string()),
                        );
                        participating.extend(out.participating_lines);
                    }
                    Err(StepAbort::Budget(scope)) => {
                        return RuleFlow::Abort {
                            reason_code: ReasonCode::BudgetExceeded,
                            reason_text: None,
                            ocr_error: None,
                            budget_scope: Some(scope),
                        };
                    }
                    Err(StepAbort::Reason { code, text }) => {
                        let ocr_err = (ev.mode == RuleMode::Ocr)
                            .then(|| map_reason_to_ocr_error(code, false))
                            .flatten();
                        if let Some(e) = ocr_err {
                            record_ocr_error_slot(ocr_slot, e, code);
                        }
                        return RuleFlow::Abort {
                            reason_code: code,
                            reason_text: text,
                            ocr_error: ocr_err,
                            budget_scope: None,
                        };
                    }
                }
            }
            V2Step::Time(spec) => {
                let input = match resolve_source(&spec.source, ev, defs, frame, budget) {
                    Ok(v) => v,
                    Err(scope) => {
                        return RuleFlow::Abort {
                            reason_code: ReasonCode::BudgetExceeded,
                            reason_text: None,
                            ocr_error: None,
                            budget_scope: Some(scope),
                        };
                    }
                };
                match exec_time(spec, &input, ev.mode, defs, &ev.runtime, budget) {
                    Ok(out) => {
                        if let Some(val) = out.value {
                            frame.insert(spec.as_name.clone(), val);
                        }
                        participating.extend(out.participating_lines);
                    }
                    Err(StepAbort::Budget(scope)) => {
                        return RuleFlow::Abort {
                            reason_code: ReasonCode::BudgetExceeded,
                            reason_text: None,
                            ocr_error: None,
                            budget_scope: Some(scope),
                        };
                    }
                    Err(StepAbort::Reason { code, text }) => {
                        let ocr_err = (ev.mode == RuleMode::Ocr)
                            .then(|| map_reason_to_ocr_error(code, false))
                            .flatten();
                        if let Some(e) = ocr_err {
                            record_ocr_error_slot(ocr_slot, e, code);
                        }
                        return RuleFlow::Abort {
                            reason_code: code,
                            reason_text: text,
                            ocr_error: ocr_err,
                            budget_scope: None,
                        };
                    }
                }
            }
            V2Step::Ocr(spec) => {
                let override_val = match &spec.action {
                    V2OcrAction::OrderLines { lines: Some(src) }
                    | V2OcrAction::ClassifyCurrency {
                        lines: Some(src), ..
                    } => match resolve_source(src, ev, defs, frame, budget) {
                        Ok(v) => Some(v),
                        Err(scope) => {
                            return RuleFlow::Abort {
                                reason_code: ReasonCode::BudgetExceeded,
                                reason_text: None,
                                ocr_error: None,
                                budget_scope: Some(scope),
                            };
                        }
                    },
                    _ => None,
                };
                let frame_ro = frame.clone();
                match exec_ocr_step(
                    spec,
                    ev.ocr_lines,
                    override_val.as_ref(),
                    &frame_ro,
                    &ev.runtime,
                    budget,
                    |cond, line_txt, b| {
                        let lv = V2Value::String(line_txt.to_string());
                        eval_when(cond, Some(&lv), ev, defs, &frame_ro, b)
                    },
                ) {
                    Ok(out) => {
                        frame.insert(spec.as_name.clone(), out.value);
                        participating.extend(out.participating_lines);
                    }
                    Err(StepAbort::Budget(scope)) => {
                        return RuleFlow::Abort {
                            reason_code: ReasonCode::BudgetExceeded,
                            reason_text: None,
                            ocr_error: None,
                            budget_scope: Some(scope),
                        };
                    }
                    Err(StepAbort::Reason { code, text }) => {
                        let ocr_err = map_reason_to_ocr_error(code, false);
                        if let Some(e) = ocr_err {
                            record_ocr_error_slot(ocr_slot, e, code);
                        }
                        return RuleFlow::Abort {
                            reason_code: code,
                            reason_text: text,
                            ocr_error: ocr_err,
                            budget_scope: None,
                        };
                    }
                }
            }
            V2Step::Validate(spec) => {
                let frame_ro = frame.clone();
                let res = exec_validate(spec, defs, &frame_ro, &ev.runtime, budget, |cond, b| {
                    eval_when_inner(
                        cond,
                        None,
                        ev,
                        defs,
                        &frame_ro,
                        b,
                        (ev.mode == RuleMode::Ocr).then_some(&mut *participating),
                    )
                });
                match res {
                    Ok(ValidateOutcome::Passed) => {}
                    Ok(ValidateOutcome::Continue {
                        reason_code,
                        reason_text,
                        ocr_error,
                    }) => {
                        if let Some(e) = ocr_error {
                            record_ocr_error_slot(ocr_slot, e, reason_code);
                        }
                        return RuleFlow::Abort {
                            reason_code,
                            reason_text,
                            ocr_error,
                            budget_scope: None,
                        };
                    }
                    Ok(ValidateOutcome::Stop {
                        reason_code,
                        reason_text,
                        stop_token,
                        ocr_error,
                    }) => {
                        return RuleFlow::Stop {
                            stop_token,
                            ocr_error,
                            reason_code,
                            reason_text,
                        };
                    }
                    Err(scope) => {
                        return RuleFlow::Abort {
                            reason_code: ReasonCode::BudgetExceeded,
                            reason_text: None,
                            ocr_error: None,
                            budget_scope: Some(scope),
                        };
                    }
                }
            }
            V2Step::Branch(br) => {
                let cond_ok = match eval_when_inner(
                    &br.when,
                    None,
                    ev,
                    defs,
                    frame,
                    budget,
                    (ev.mode == RuleMode::Ocr).then_some(&mut *participating),
                ) {
                    Ok(v) => v,
                    Err(scope) => {
                        return RuleFlow::Abort {
                            reason_code: ReasonCode::BudgetExceeded,
                            reason_text: None,
                            ocr_error: None,
                            budget_scope: Some(scope),
                        };
                    }
                };
                let body = if cond_ok {
                    &br.then_steps
                } else {
                    &br.else_steps
                };
                match eval_steps(
                    body,
                    pack_id,
                    rule,
                    scene_id,
                    version_unknown,
                    ev,
                    defs,
                    frame,
                    participating,
                    ocr_slot,
                    budget,
                ) {
                    RuleFlow::Done => {}
                    other => return other,
                }
            }
            V2Step::Emit(emit_spec) => {
                let (min_conf, low_conf) = compute_min_conf_permille(ev.ocr_lines, participating);
                match exec_emit(
                    emit_spec,
                    EmitContext {
                        pack_id,
                        rule_id: &rule.id,
                        scene_id: scene_id.clone(),
                        mode: ev.mode,
                        package: ev.package,
                        auto_currency_var: rule.auto_currency_var.as_deref(),
                        version_unknown,
                        participating_lines: participating.clone(),
                        min_conf_permille: min_conf,
                        low_confidence: low_conf,
                    },
                    defs,
                    frame,
                    &ev.runtime,
                    budget,
                ) {
                    Ok(result) => return RuleFlow::Matched(Box::new(result)),
                    Err(StepAbort::Budget(scope)) => {
                        return RuleFlow::Abort {
                            reason_code: ReasonCode::BudgetExceeded,
                            reason_text: None,
                            ocr_error: None,
                            budget_scope: Some(scope),
                        };
                    }
                    Err(StepAbort::Reason { code, text }) => {
                        let ocr_err = (ev.mode == RuleMode::Ocr)
                            .then(|| map_reason_to_ocr_error(code, false))
                            .flatten();
                        if let Some(e) = ocr_err {
                            record_ocr_error_slot(ocr_slot, e, code);
                        }
                        return RuleFlow::Abort {
                            reason_code: code,
                            reason_text: text,
                            ocr_error: ocr_err,
                            budget_scope: None,
                        };
                    }
                }
            }
        }
    }
    RuleFlow::Done
}

fn eval_single_rule(
    pack_id: &str,
    rule: &V2CompiledRule,
    version_unknown: bool,
    ev: &EventView<'_>,
    defs: &V2CompiledDefs,
    initial_participating: Vec<usize>,
    ocr_slot: &mut Option<(OcrParseError, ReasonCode)>,
    budget: &mut Budget,
) -> RuleFlow {
    eval_single_rule_from(
        pack_id,
        rule,
        0,
        version_unknown,
        ev,
        defs,
        initial_participating,
        ocr_slot,
        budget,
    )
}

#[allow(clippy::too_many_arguments)]
fn eval_single_rule_from(
    pack_id: &str,
    rule: &V2CompiledRule,
    start: usize,
    version_unknown: bool,
    ev: &EventView<'_>,
    defs: &V2CompiledDefs,
    initial_participating: Vec<usize>,
    ocr_slot: &mut Option<(OcrParseError, ReasonCode)>,
    budget: &mut Budget,
) -> RuleFlow {
    let scene_id = scene_id_for(pack_id, &rule.scene);
    let mut frame = BTreeMap::new();
    let mut participating = initial_participating;
    match eval_steps(
        &rule.steps[start..],
        pack_id,
        rule,
        &scene_id,
        version_unknown,
        ev,
        defs,
        &mut frame,
        &mut participating,
        ocr_slot,
        budget,
    ) {
        RuleFlow::Done => {
            let (min_conf, low_conf) = compute_min_conf_permille(ev.ocr_lines, &participating);
            match exec_emit(
                &rule.emit,
                EmitContext {
                    pack_id,
                    rule_id: &rule.id,
                    scene_id,
                    mode: ev.mode,
                    package: ev.package,
                    auto_currency_var: rule.auto_currency_var.as_deref(),
                    version_unknown,
                    participating_lines: participating,
                    min_conf_permille: min_conf,
                    low_confidence: low_conf,
                },
                defs,
                &frame,
                &ev.runtime,
                budget,
            ) {
                Ok(result) => RuleFlow::Matched(Box::new(result)),
                Err(StepAbort::Budget(scope)) => RuleFlow::Abort {
                    reason_code: ReasonCode::BudgetExceeded,
                    reason_text: None,
                    ocr_error: None,
                    budget_scope: Some(scope),
                },
                Err(StepAbort::Reason { code, text }) => {
                    let ocr_err = (ev.mode == RuleMode::Ocr)
                        .then(|| map_reason_to_ocr_error(code, false))
                        .flatten();
                    if let Some(e) = ocr_err {
                        record_ocr_error_slot(ocr_slot, e, code);
                    }
                    RuleFlow::Abort {
                        reason_code: code,
                        reason_text: text,
                        ocr_error: ocr_err,
                        budget_scope: None,
                    }
                }
            }
        }
        other => other,
    }
}

fn eval_a11y_or_notice(
    pack: &V2CompiledPack,
    ev: &EventView<'_>,
    version: &VersionInfo<'_>,
    overrides: &Overrides,
    budget: &mut Budget,
    trace: &mut V2EvalTrace,
) -> EvalOutcome {
    let ignore_version = overrides.ignore_version(ev.package);
    let eval_one_rule = |rule: &V2CompiledRule,
                         ver_unknown: bool,
                         budget: &mut Budget,
                         trace: &mut V2EvalTrace|
     -> Option<EvalOutcome> {
        budget.begin_rule();
        let frame = BTreeMap::new();
        let when_ok = match eval_when(&rule.when, None, ev, &pack.defs, &frame, budget) {
            Ok(v) => v,
            Err(scope) => {
                trace.diag_events.push(V2DiagEvent {
                    rule_id: rule.id.clone(),
                    reason_code: ReasonCode::BudgetExceeded,
                    reason_text: None,
                    budget_scope: Some(scope),
                });
                trace.last_reason_code = Some(ReasonCode::BudgetExceeded);
                if matches!(scope, BudgetScope::Pack | BudgetScope::Event) {
                    return Some(EvalOutcome::Continue);
                }
                return None;
            }
        };
        if !when_ok {
            return None;
        }
        // 禁用不预跳过（§5.1）：先正常求值规则，命中后由 I5 调用 apply_override_block。
        let mut slot = None;
        match eval_single_rule(
            &pack.id,
            rule,
            ver_unknown,
            ev,
            &pack.defs,
            Vec::new(),
            &mut slot,
            budget,
        ) {
            RuleFlow::Matched(res) => {
                trace.matched_rule_id = Some(res.rule_id.clone());
                trace.scene_id = Some(res.scene_id.clone());
                trace.version_unknown = res.version_unknown;
                Some(EvalOutcome::Matched(res))
            }
            RuleFlow::Stop {
                stop_token,
                reason_code,
                reason_text,
                ..
            } => {
                trace.matched_rule_id = Some(rule.id.clone());
                trace.scene_id = Some(scene_id_for(&pack.id, &rule.scene));
                trace.last_reason_code = Some(reason_code);
                trace.last_reason_text = reason_text.clone();
                trace.diag_events.push(V2DiagEvent {
                    rule_id: rule.id.clone(),
                    reason_code,
                    reason_text,
                    budget_scope: None,
                });
                Some(EvalOutcome::Stop(stop_token))
            }
            RuleFlow::Abort {
                reason_code,
                reason_text,
                budget_scope,
                ..
            } => {
                trace.last_reason_code = Some(reason_code);
                trace.last_reason_text = reason_text.clone();
                trace.diag_events.push(V2DiagEvent {
                    rule_id: rule.id.clone(),
                    reason_code,
                    reason_text,
                    budget_scope,
                });
                if matches!(budget_scope, Some(BudgetScope::Pack | BudgetScope::Event)) {
                    Some(EvalOutcome::Continue)
                } else {
                    None
                }
            }
            RuleFlow::Done => None,
        }
    };

    for (app_index, app) in pack.apps.iter().enumerate() {
        if !app
            .package_names
            .iter()
            .any(|spec| spec_matches_pkg(spec, ev.package))
        {
            continue;
        }
        let app_key = format!("sub:{}:{}", pack.id, app_index);
        let groups = v2_version_groups(app);
        let stored = overrides.version_group_scoped(&app_key);
        let manual_group = stored.and_then(|id| groups.iter().find(|g| g.id == id));

        if ignore_version {
            for rule in &app.rules {
                if rule.mode != ev.mode {
                    continue;
                }
                if let Some(outcome) = eval_one_rule(rule, false, budget, trace) {
                    return outcome;
                }
            }
            continue;
        }

        if let Some(group) = manual_group {
            for &idx in &group.rule_indices {
                let rule = &app.rules[idx];
                if rule.mode != ev.mode {
                    continue;
                }
                if let Some(outcome) = eval_one_rule(rule, false, budget, trace) {
                    return outcome;
                }
            }
            return EvalOutcome::Continue;
        }

        // 无有效手动（无存储或 stale）：自动评估；缺版本证据只匹配 none 组（对齐 v1rules.rs:2255-2292）。
        let candidate_groups: Vec<&V2VersionGroup<'_>> = groups
            .iter()
            .filter(|g| g.rule_indices.iter().any(|&i| app.rules[i].mode == ev.mode))
            .collect();
        if candidate_groups.is_empty() {
            continue;
        }
        let matching_groups: Vec<&V2VersionGroup<'_>> = candidate_groups
            .iter()
            .copied()
            .filter(|g| g.constraint.matches_version(version))
            .collect();
        if matching_groups.is_empty() {
            continue;
        }
        let missing_evidence = candidate_groups
            .iter()
            .any(|g| !g.constraint.is_any() && g.constraint.missing_evidence(version));
        for group in matching_groups {
            let none_group = group.constraint.is_any();
            for &idx in &group.rule_indices {
                let rule = &app.rules[idx];
                if rule.mode != ev.mode {
                    continue;
                }
                if let Some(outcome) =
                    eval_one_rule(rule, none_group && missing_evidence, budget, trace)
                {
                    return outcome;
                }
            }
        }
    }
    EvalOutcome::Continue
}

/// 评估 v2 `a11y` 单包（带诊断 trace）。
pub(crate) fn eval_a11y_with_trace(
    pack: &V2CompiledPack,
    input: &PageInput<'_>,
    extra_activities: &[String],
    overrides: &Overrides,
    budget: &mut Budget,
) -> (EvalOutcome, V2EvalTrace) {
    let mut trace = V2EvalTrace::default();
    let ev = EventView {
        mode: RuleMode::A11y,
        package: input.package,
        activity: (!input.activity.is_empty()).then_some(input.activity),
        texts: input.texts,
        extra_activities,
        ocr_lines: &[],
        runtime: V2RuntimeCtx {
            now_ms: input.now_ms,
            event_hour: Some(i64::from(input.hour)),
            utc_offset_ms: input.utc_offset_ms,
        },
    };
    let out = eval_a11y_or_notice(pack, &ev, &input.version, overrides, budget, &mut trace);
    (out, trace)
}

/// 评估 v2 `a11y` 单包。
pub(crate) fn eval_a11y(
    pack: &V2CompiledPack,
    input: &PageInput<'_>,
    extra_activities: &[String],
    overrides: &Overrides,
    budget: &mut Budget,
) -> EvalOutcome {
    eval_a11y_with_trace(pack, input, extra_activities, overrides, budget).0
}

/// 评估 v2 `notice` 单包（带诊断 trace）。
#[allow(clippy::too_many_arguments)]
pub(crate) fn eval_notification_with_trace(
    pack: &V2CompiledPack,
    package: &str,
    texts: &[String],
    now_ms: i64,
    hour: u32,
    utc_offset_ms: i64,
    version: &VersionInfo<'_>,
    overrides: &Overrides,
    budget: &mut Budget,
) -> (EvalOutcome, V2EvalTrace) {
    let mut trace = V2EvalTrace::default();
    let ev = EventView {
        mode: RuleMode::Notice,
        package,
        activity: None,
        texts,
        extra_activities: &[],
        ocr_lines: &[],
        runtime: V2RuntimeCtx {
            now_ms,
            event_hour: Some(i64::from(hour)),
            utc_offset_ms,
        },
    };
    let out = eval_a11y_or_notice(pack, &ev, version, overrides, budget, &mut trace);
    (out, trace)
}

/// 评估 v2 `notice` 单包。
#[allow(clippy::too_many_arguments)]
pub(crate) fn eval_notification(
    pack: &V2CompiledPack,
    package: &str,
    texts: &[String],
    now_ms: i64,
    hour: u32,
    utc_offset_ms: i64,
    version: &VersionInfo<'_>,
    overrides: &Overrides,
    budget: &mut Budget,
) -> EvalOutcome {
    eval_notification_with_trace(
        pack,
        package,
        texts,
        now_ms,
        hour,
        utc_offset_ms,
        version,
        overrides,
        budget,
    )
    .0
}

/// 评估 v2 `ocr` 单包（专用声明序：不走通用 `v1rules::version_groups` 预过滤；版本前探针见 ADR-0104）。
pub(crate) fn eval_ocr_with_trace(
    pack: &V2CompiledPack,
    input: &OcrInput<'_>,
    overrides: &Overrides,
    budget: &mut Budget,
) -> (V2OcrEvalOutcome, V2EvalTrace) {
    let mut trace = V2EvalTrace::default();
    let ev = EventView {
        mode: RuleMode::Ocr,
        package: input.package,
        activity: None,
        texts: &[],
        extra_activities: &[],
        ocr_lines: input.lines,
        runtime: V2RuntimeCtx {
            now_ms: input.now_ms,
            event_hour: Some(i64::from(input.hour)),
            utc_offset_ms: input.utc_offset_ms,
        },
    };
    let ignore_version = overrides.ignore_version(input.package);
    let mut ocr_slot: Option<(OcrParseError, ReasonCode)> = None;
    let mut first_generic_reason: Option<(ReasonCode, Option<String>)> = None;

    for app in &pack.apps {
        if !app
            .package_names
            .iter()
            .any(|spec| spec_matches_pkg(spec, input.package))
        {
            continue;
        }
        // OCR 专用声明序：按规则声明序逐条先 eval when，命中后才检查 version
        for rule in &app.rules {
            if rule.mode != RuleMode::Ocr {
                continue;
            }
            budget.begin_rule();
            let frame = BTreeMap::new();
            let mut when_participating = Vec::new();
            let when_ok = match eval_when_inner(
                &rule.when,
                None,
                &ev,
                &pack.defs,
                &frame,
                budget,
                Some(&mut when_participating),
            ) {
                Ok(v) => v,
                Err(scope) => {
                    if first_generic_reason.is_none() {
                        first_generic_reason = Some((ReasonCode::BudgetExceeded, None));
                    }
                    trace.last_reason_code = Some(ReasonCode::BudgetExceeded);
                    trace.diag_events.push(V2DiagEvent {
                        rule_id: rule.id.clone(),
                        reason_code: ReasonCode::BudgetExceeded,
                        reason_text: None,
                        budget_scope: Some(scope),
                    });
                    if matches!(scope, BudgetScope::Pack | BudgetScope::Event) {
                        trace.ocr_slot = ocr_slot;
                        let (ret_code, ret_text) = match &first_generic_reason {
                            Some((c, t)) => (Some(*c), t.clone()),
                            None => (trace.last_reason_code, trace.last_reason_text.clone()),
                        };
                        return (
                            V2OcrEvalOutcome::Continue {
                                error_slot: ocr_slot,
                                last_reason_code: ret_code,
                                last_reason_text: ret_text,
                            },
                            trace,
                        );
                    }
                    continue;
                }
            };
            if !when_ok {
                continue;
            }
            let probe_len = rule
                .steps
                .iter()
                .take_while(|step| match step {
                    V2Step::Validate(spec) => {
                        spec.on_fail == V2OnFail::Continue
                            && matches!(spec.reason.as_deref(), None | Some("ocr:FailedPage"))
                            && spec.checks.iter().all(|chk| {
                                matches!(chk, V2Check::Present { .. } | V2Check::Absent { .. })
                            })
                    }
                    _ => false,
                })
                .count();
            if probe_len > 0 {
                let scene_id = scene_id_for(&pack.id, &rule.scene);
                let mut probe_frame = BTreeMap::new();
                let mut probe_lines = when_participating;
                let probe_flow = eval_steps(
                    &rule.steps[..probe_len],
                    &pack.id,
                    rule,
                    &scene_id,
                    false,
                    &ev,
                    &pack.defs,
                    &mut probe_frame,
                    &mut probe_lines,
                    &mut ocr_slot,
                    budget,
                );
                when_participating = probe_lines;
                match probe_flow {
                    RuleFlow::Done => {}
                    RuleFlow::Abort {
                        reason_code,
                        reason_text,
                        ocr_error,
                        budget_scope,
                    } => {
                        if ocr_error.is_none() && first_generic_reason.is_none() {
                            first_generic_reason = Some((reason_code, reason_text.clone()));
                        }
                        trace.last_reason_code = Some(reason_code);
                        trace.last_reason_text = reason_text.clone();
                        trace.diag_events.push(V2DiagEvent {
                            rule_id: rule.id.clone(),
                            reason_code,
                            reason_text,
                            budget_scope,
                        });
                        if matches!(budget_scope, Some(BudgetScope::Pack | BudgetScope::Event)) {
                            trace.ocr_slot = ocr_slot;
                            let (ret_code, ret_text) = match &first_generic_reason {
                                Some((c, t)) => (Some(*c), t.clone()),
                                None => (trace.last_reason_code, trace.last_reason_text.clone()),
                            };
                            return (
                                V2OcrEvalOutcome::Continue {
                                    error_slot: ocr_slot,
                                    last_reason_code: ret_code,
                                    last_reason_text: ret_text,
                                },
                                trace,
                            );
                        }
                        continue;
                    }
                    RuleFlow::Stop {
                        stop_token,
                        ocr_error,
                        reason_code,
                        reason_text,
                    } => {
                        trace.matched_rule_id = Some(rule.id.clone());
                        trace.scene_id = Some(scene_id.clone());
                        trace.last_reason_code = Some(reason_code);
                        trace.last_reason_text = reason_text.clone();
                        trace.ocr_slot = ocr_slot;
                        return (
                            V2OcrEvalOutcome::Stop {
                                stop_token,
                                ocr_error,
                                reason_code,
                                reason_text,
                                version_unknown: false,
                                rule_id: rule.id.clone(),
                                scene_id,
                            },
                            trace,
                        );
                    }
                    RuleFlow::Matched(_) => {}
                }
            }
            // 仅 when 命中后检查版本；无关页面绝不记 VersionMismatch
            let (ver_ok, ver_unknown) =
                check_rule_version(&rule.version, &input.version, ignore_version);
            if !ver_ok {
                record_ocr_error_slot(
                    &mut ocr_slot,
                    OcrParseError::VersionMismatch,
                    ReasonCode::NoRuleMatched,
                );
                trace.last_reason_code = Some(ReasonCode::NoRuleMatched);
                trace.diag_events.push(V2DiagEvent {
                    rule_id: rule.id.clone(),
                    reason_code: ReasonCode::NoRuleMatched,
                    reason_text: None,
                    budget_scope: None,
                });
                continue;
            }
            match eval_single_rule_from(
                &pack.id,
                rule,
                probe_len,
                ver_unknown,
                &ev,
                &pack.defs,
                when_participating,
                &mut ocr_slot,
                budget,
            ) {
                RuleFlow::Matched(res) => {
                    trace.matched_rule_id = Some(res.rule_id.clone());
                    trace.scene_id = Some(res.scene_id.clone());
                    trace.version_unknown = res.version_unknown;
                    trace.ocr_slot = ocr_slot;
                    return (V2OcrEvalOutcome::Matched(res), trace);
                }
                RuleFlow::Stop {
                    stop_token,
                    ocr_error,
                    reason_code,
                    reason_text,
                } => {
                    trace.matched_rule_id = Some(rule.id.clone());
                    trace.scene_id = Some(scene_id_for(&pack.id, &rule.scene));
                    trace.version_unknown = ver_unknown;
                    trace.last_reason_code = Some(reason_code);
                    trace.last_reason_text = reason_text.clone();
                    trace.ocr_slot = ocr_slot;
                    return (
                        V2OcrEvalOutcome::Stop {
                            stop_token,
                            ocr_error,
                            reason_code,
                            reason_text,
                            version_unknown: ver_unknown,
                            rule_id: rule.id.clone(),
                            scene_id: scene_id_for(&pack.id, &rule.scene),
                        },
                        trace,
                    );
                }
                RuleFlow::Abort {
                    reason_code,
                    reason_text,
                    ocr_error,
                    budget_scope,
                } => {
                    // B4：优先级 6 通用失败按求值顺序保留首个（含首条 reason_text）。
                    if ocr_error.is_none() && first_generic_reason.is_none() {
                        first_generic_reason = Some((reason_code, reason_text.clone()));
                    }
                    trace.last_reason_code = Some(reason_code);
                    trace.last_reason_text = reason_text.clone();
                    trace.diag_events.push(V2DiagEvent {
                        rule_id: rule.id.clone(),
                        reason_code,
                        reason_text,
                        budget_scope,
                    });
                    if matches!(budget_scope, Some(BudgetScope::Pack | BudgetScope::Event)) {
                        trace.ocr_slot = ocr_slot;
                        let (ret_code, ret_text) = match &first_generic_reason {
                            Some((c, t)) => (Some(*c), t.clone()),
                            None => (trace.last_reason_code, trace.last_reason_text.clone()),
                        };
                        return (
                            V2OcrEvalOutcome::Continue {
                                error_slot: ocr_slot,
                                last_reason_code: ret_code,
                                last_reason_text: ret_text,
                            },
                            trace,
                        );
                    }
                }
                RuleFlow::Done => {}
            }
        }
    }
    trace.ocr_slot = ocr_slot;
    let (ret_code, ret_text) = match &first_generic_reason {
        Some((c, t)) => (Some(*c), t.clone()),
        None => (trace.last_reason_code, trace.last_reason_text.clone()),
    };
    (
        V2OcrEvalOutcome::Continue {
            error_slot: ocr_slot,
            last_reason_code: ret_code,
            last_reason_text: ret_text,
        },
        trace,
    )
}

/// 评估 v2 `ocr` 单包。
pub(crate) fn eval_ocr(
    pack: &V2CompiledPack,
    input: &OcrInput<'_>,
    overrides: &Overrides,
    budget: &mut Budget,
) -> V2OcrEvalOutcome {
    eval_ocr_with_trace(pack, input, overrides, budget).0
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
mod tests {
    use super::*;
    use crate::v2compile::compile_v2_pack;

    #[test]
    fn eval_a11y_minimal_extra_activities_and_256_fail_closed() {
        let json = r#"{
          "schema": 2, "id": "test.a11y", "name": "T", "version": 1, "minEngine": 2,
          "apps": [{
            "packageNames": ["com.eg.android.AlipayGphone"],
            "scenes": [{ "id": "s1", "name": "S1" }],
            "rules": [{
              "id": "r1", "mode": "a11y", "scene": "s1",
              "when": { "source": "a11y.activity", "op": "in", "values": { "source": "a11y.extraActivities" } },
              "steps": [
                { "op": "extract", "as": "amt", "source": "a11y.texts", "kind": "builtinMoney" }
              ],
              "emit": { "type": "expense", "amount": "{amt}" }
            }]
          }]
        }"#;
        let pack = compile_v2_pack(&crate::v1json::parse(json).unwrap()).unwrap();
        let texts = vec!["支付成功".to_string(), "¥18.50".to_string()];
        let input = PageInput {
            package: "com.eg.android.AlipayGphone",
            activity: "com.alipay.ExtraUI",
            texts: &texts,
            now_ms: 1_760_000_000_000,
            hour: 12,
            utc_offset_ms: 28_800_000,
            version: VersionInfo::default(),
            extra_ali_activities: &[],
        };
        let extra = vec!["com.alipay.ExtraUI".to_string()];
        let mut b = Budget::new_event();
        match eval_a11y(&pack, &input, &extra, &Overrides::default(), &mut b) {
            EvalOutcome::Matched(r) => {
                assert_eq!(r.draft.unwrap().amount, 1850);
            }
            other => panic!("expected Matched, got {other:?}"),
        }

        // >256 仅使引用该 source 的规则 fail-closed 返回 budget_exceeded
        let too_many: Vec<String> = (0..257).map(|i| format!("act_{i}")).collect();
        let mut b2 = Budget::new_event();
        let (out2, tr2) =
            eval_a11y_with_trace(&pack, &input, &too_many, &Overrides::default(), &mut b2);
        assert_eq!(out2, EvalOutcome::Continue);
        assert!(b2.exceeded_any);
        assert_eq!(tr2.last_reason_code, Some(ReasonCode::BudgetExceeded));
    }

    #[test]
    fn eval_ocr_declaration_order_version_check_and_standalone_amount_slots() {
        let json = r#"{
          "schema": 2, "id": "test.ocr", "name": "OCR", "version": 1, "minEngine": 2,
          "apps": [{
            "packageNames": ["com.tencent.mm"],
            "scenes": [{ "id": "s_ocr", "name": "OCR" }],
            "rules": [
              {
                "id": "r_first_unconstrained", "mode": "ocr", "scene": "s_ocr",
                "when": { "source": "ocr.lines", "op": "contains", "text": "账单详情" },
                "steps": [
                  { "op": "extract", "as": "amt", "source": "ocr.lines", "kind": "standaloneAmount" },
                  { "op": "ocr", "as": "cur", "action": "classifyCurrency", "template": "CNY" },
                  { "op": "time", "as": "tm", "source": "ocr.lines", "kind": "builtinPage" }
                ],
                "emit": { "type": "expense", "amount": "{amt.cents}", "time": "{tm.epochMs}", "timeFallback": "reject" }
              },
              {
                "id": "r_second_versioned", "mode": "ocr", "scene": "s_ocr",
                "version": { "names": { "prefix": "9.0." } },
                "when": { "source": "ocr.lines", "op": "contains", "text": "特殊页" },
                "steps": [],
                "emit": { "type": "expense", "empty": true, "currency": "CNY", "timeFallback": "reject" }
              }
            ]
          }]
        }"#;
        let pack = compile_v2_pack(&crate::v1json::parse(json).unwrap()).unwrap();
        let lines = vec![
            OcrLine {
                text: "账单详情".into(),
                left: 0,
                top: 0,
                right: 100,
                bottom: 20,
                conf_permille: 900,
            },
            OcrLine {
                text: "¥42.50".into(),
                left: 0,
                top: 40,
                right: 100,
                bottom: 60,
                conf_permille: 550,
            },
            OcrLine {
                text: "支付时间 2026-01-02 10:00:00".into(),
                left: 0,
                top: 80,
                right: 200,
                bottom: 100,
                conf_permille: 880,
            },
        ];
        let input = OcrInput {
            package: "com.tencent.mm",
            version: VersionInfo {
                name: Some("8.0.50"),
                code: None,
            },
            lines: &lines,
            now_ms: 1_760_000_000_000,
            utc_offset_ms: 28_800_000,
            hour: 10,
        };
        let mut b = Budget::new_event();
        match eval_ocr(&pack, &input, &Overrides::default(), &mut b) {
            V2OcrEvalOutcome::Matched(r) => {
                assert_eq!(r.rule_id, "r_first_unconstrained");
                assert_eq!(r.draft.unwrap().amount, 4250);
                assert_eq!(r.currency.as_deref(), Some("CNY"));
                assert_eq!(r.min_conf_permille, 550);
                assert!(r.low_confidence);
            }
            other => panic!("expected Matched, got {other:?}"),
        }

        // 无关页面 -> 无 VersionMismatch（返回 None 槽位）
        let unrelated = vec![OcrLine {
            text: "完全无关".into(),
            left: 0,
            top: 0,
            right: 50,
            bottom: 20,
            conf_permille: 900,
        }];
        let u_in = OcrInput {
            lines: &unrelated,
            ..input
        };
        let (u_out, _) = eval_ocr_with_trace(&pack, &u_in, &Overrides::default(), &mut b);
        assert!(matches!(
            u_out,
            V2OcrEvalOutcome::Continue {
                error_slot: None,
                ..
            }
        ));

        // 锚点命中 + 版本不匹配 -> VersionMismatch 槽位
        let v_lines = vec![OcrLine {
            text: "特殊页".into(),
            left: 0,
            top: 0,
            right: 50,
            bottom: 20,
            conf_permille: 900,
        }];
        let v_in = OcrInput {
            lines: &v_lines,
            ..input
        };
        let (v_out, _) = eval_ocr_with_trace(&pack, &v_in, &Overrides::default(), &mut b);
        assert!(matches!(
            v_out,
            V2OcrEvalOutcome::Continue {
                error_slot: Some((OcrParseError::VersionMismatch, ReasonCode::NoRuleMatched)),
                ..
            }
        ));

        // 多个独立金额行 -> (MultipleAmounts, ExtractAmbiguous) 槽位
        let multi = vec![
            lines[0].clone(),
            lines[1].clone(),
            OcrLine {
                text: "¥99.00".into(),
                top: 60,
                bottom: 80,
                ..lines[1].clone()
            },
            lines[2].clone(),
        ];
        let m_in = OcrInput {
            lines: &multi,
            ..input
        };
        let (m_out, _) = eval_ocr_with_trace(&pack, &m_in, &Overrides::default(), &mut b);
        assert!(matches!(
            m_out,
            V2OcrEvalOutcome::Continue {
                error_slot: Some((OcrParseError::MultipleAmounts, ReasonCode::ExtractAmbiguous)),
                ..
            }
        ));
    }

    #[test]
    fn eval_validate_stop_and_branch_frame() {
        let json = r#"{
          "schema": 2, "id": "test.stop", "name": "Stop", "version": 1, "minEngine": 2,
          "apps": [{
            "packageNames": ["com.tencent.mm"],
            "scenes": [{ "id": "s1", "name": "S1" }],
            "rules": [{
              "id": "r_stop", "mode": "a11y", "scene": "s1",
              "when": {},
              "steps": [
                {
                  "op": "validate",
                  "checks": [{ "kind": "present", "cond": { "source": "a11y.texts", "op": "contains", "text": "必须存在" } }],
                  "onFail": "stop",
                  "reason": "自定义阻断"
                }
              ],
              "emit": { "type": "expense", "empty": true }
            }]
          }]
        }"#;
        let pack = compile_v2_pack(&crate::v1json::parse(json).unwrap()).unwrap();
        let texts = vec!["普通文本".to_string()];
        let input = PageInput {
            package: "com.tencent.mm",
            activity: "",
            texts: &texts,
            now_ms: 1_760_000_000_000,
            hour: 12,
            utc_offset_ms: 28_800_000,
            version: VersionInfo::default(),
            extra_ali_activities: &[],
        };
        let mut b = Budget::new_event();
        let (out, tr) = eval_a11y_with_trace(&pack, &input, &[], &Overrides::default(), &mut b);
        assert_eq!(out, EvalOutcome::Stop("自定义阻断".to_string()));
        assert_eq!(tr.last_reason_code, Some(ReasonCode::StoppedByRule));
        assert_eq!(tr.last_reason_text.as_deref(), Some("自定义阻断"));
    }

    #[test]
    fn eval_when_array_not_contains_prefix_and_budget_b1_b7() {
        let texts = vec!["foo".to_string(), "退款中".to_string(), "bar".to_string()];
        let ev = EventView {
            mode: RuleMode::A11y,
            package: "com.tencent.mm",
            activity: None,
            texts: &texts,
            extra_activities: &[],
            ocr_lines: &[],
            runtime: V2RuntimeCtx::default(),
        };
        let defs = V2CompiledDefs::default();
        let frame = BTreeMap::new();

        // B7：AlwaysTrue 不扣预算
        let mut b_true = Budget::new_event();
        assert!(eval_when(&V2When::AlwaysTrue, None, &ev, &defs, &frame, &mut b_true).unwrap());
        assert_eq!(b_true.rule_used, 0);

        // B1：数组源 notContains / notPrefix 命中任一元素应返回 false，且一次 charge(len)
        let nc_hit = V2When::Atom(Box::new(V2WhenAtom::Text {
            source: Some(V2SourceSpec::A11yTexts),
            op: V2TextPredOp::NotContains,
            text: "退款".into(),
            ascii_case_insensitive: false,
            ocr_negation_guard: false,
        }));
        let mut b_nc = Budget::new_event();
        assert!(!eval_when(&nc_hit, None, &ev, &defs, &frame, &mut b_nc).unwrap());
        assert_eq!(b_nc.rule_used, 3);

        let nc_miss = V2When::Atom(Box::new(V2WhenAtom::Text {
            source: Some(V2SourceSpec::A11yTexts),
            op: V2TextPredOp::NotContains,
            text: "不存在".into(),
            ascii_case_insensitive: false,
            ocr_negation_guard: false,
        }));
        let mut b_nc_miss = Budget::new_event();
        assert!(eval_when(&nc_miss, None, &ev, &defs, &frame, &mut b_nc_miss).unwrap());
        assert_eq!(b_nc_miss.rule_used, 3);

        let np_hit = V2When::Atom(Box::new(V2WhenAtom::Text {
            source: Some(V2SourceSpec::A11yTexts),
            op: V2TextPredOp::NotPrefix,
            text: "ba".into(),
            ascii_case_insensitive: false,
            ocr_negation_guard: false,
        }));
        let mut b_np = Budget::new_event();
        assert!(!eval_when(&np_hit, None, &ev, &defs, &frame, &mut b_np).unwrap());
        assert_eq!(b_np.rule_used, 3);

        // 命中首项 contains 也应一次 charge(max(1, len(entries)))
        let c_first = V2When::Atom(Box::new(V2WhenAtom::Text {
            source: Some(V2SourceSpec::A11yTexts),
            op: V2TextPredOp::Contains,
            text: "foo".into(),
            ascii_case_insensitive: false,
            ocr_negation_guard: false,
        }));
        let mut b_c = Budget::new_event();
        assert!(eval_when(&c_first, None, &ev, &defs, &frame, &mut b_c).unwrap());
        assert_eq!(b_c.rule_used, 3);

        // 空数组 absent/not* 返回 true 且 charge(max(1, 0)) == 1
        let empty_ev = EventView { texts: &[], ..ev };
        let mut b_empty = Budget::new_event();
        assert!(eval_when(&nc_hit, None, &empty_ev, &defs, &frame, &mut b_empty).unwrap());
        assert_eq!(b_empty.rule_used, 1);
    }

    #[test]
    fn eval_ocr_when_participating_lines_affect_min_conf_b2() {
        let json = r#"{
          "schema": 2, "id": "test.ocr.when_conf", "name": "OCR", "version": 1, "minEngine": 2,
          "apps": [{
            "packageNames": ["com.tencent.mm"],
            "scenes": [{ "id": "s_ocr", "name": "OCR" }],
            "rules": [{
              "id": "r1", "mode": "ocr", "scene": "s_ocr",
              "when": { "source": "ocr.lines", "op": "contains", "text": "锚点低置信" },
              "steps": [
                { "op": "extract", "as": "amt", "source": "ocr.lines", "kind": "standaloneAmount" },
                { "op": "time", "as": "tm", "source": "ocr.lines", "kind": "builtinPage" }
              ],
              "emit": { "type": "expense", "amount": "{amt.cents}", "currency": "CNY", "time": "{tm.epochMs}", "timeFallback": "reject" }
            }]
          }]
        }"#;
        let pack = compile_v2_pack(&crate::v1json::parse(json).unwrap()).unwrap();
        let lines = vec![
            OcrLine {
                text: "锚点低置信".into(),
                left: 0,
                top: 0,
                right: 100,
                bottom: 20,
                conf_permille: 420,
            },
            OcrLine {
                text: "¥15.00".into(),
                left: 0,
                top: 40,
                right: 100,
                bottom: 60,
                conf_permille: 950,
            },
            OcrLine {
                text: "支付时间 2026-01-02 10:00:00".into(),
                left: 0,
                top: 80,
                right: 200,
                bottom: 100,
                conf_permille: 920,
            },
        ];
        let input = OcrInput {
            package: "com.tencent.mm",
            version: VersionInfo::default(),
            lines: &lines,
            now_ms: 1_760_000_000_000,
            utc_offset_ms: 28_800_000,
            hour: 10,
        };
        let mut b = Budget::new_event();
        match eval_ocr(&pack, &input, &Overrides::default(), &mut b) {
            V2OcrEvalOutcome::Matched(r) => {
                assert!(r.participating_lines.contains(&0));
                assert_eq!(r.min_conf_permille, 420);
                assert!(r.low_confidence);
            }
            other => panic!("expected Matched, got {other:?}"),
        }
    }

    #[test]
    fn eval_version_group_missing_evidence_and_manual_override_b3() {
        let json = r#"{
          "schema": 2, "id": "test.vg", "name": "VG", "version": 1, "minEngine": 2,
          "apps": [{
            "packageNames": ["com.tencent.mm"],
            "scenes": [{ "id": "s1", "name": "S1" }],
            "rules": [
              {
                "id": "r_v8", "mode": "a11y", "scene": "s1",
                "version": { "names": { "prefix": "8.0." } },
                "when": {},
                "steps": [{ "op": "extract", "as": "amt", "source": "a11y.texts", "kind": "builtinMoney" }],
                "emit": { "type": "expense", "amount": "{amt}" }
              },
              {
                "id": "r_none", "mode": "a11y", "scene": "s1",
                "when": {},
                "steps": [{ "op": "extract", "as": "amt", "source": "a11y.texts", "kind": "builtinMoney" }],
                "emit": { "type": "expense", "amount": "{amt}" }
              }
            ]
          }]
        }"#;
        let pack = compile_v2_pack(&crate::v1json::parse(json).unwrap()).unwrap();
        let texts = vec!["¥9.99".to_string()];

        // 缺证据（含负 code / 纯 ASCII 空白 name）只能执行 none 组且 version_unknown == true
        let input_missing = PageInput {
            package: "com.tencent.mm",
            activity: "",
            texts: &texts,
            now_ms: 1_760_000_000_000,
            hour: 12,
            utc_offset_ms: 28_800_000,
            version: VersionInfo {
                name: Some("   "),
                code: Some(-1),
            },
            extra_ali_activities: &[],
        };
        let mut b = Budget::new_event();
        match eval_a11y(&pack, &input_missing, &[], &Overrides::default(), &mut b) {
            EvalOutcome::Matched(r) => {
                assert_eq!(r.rule_id, "r_none");
                assert!(r.version_unknown);
            }
            other => panic!("expected Matched r_none, got {other:?}"),
        }

        // 有匹配版本证据时走 tier2 prefix 组且 version_unknown == false
        let input_v8 = PageInput {
            version: VersionInfo {
                name: Some("8.0.50"),
                code: None,
            },
            ..input_missing
        };
        let mut b2 = Budget::new_event();
        match eval_a11y(&pack, &input_v8, &[], &Overrides::default(), &mut b2) {
            EvalOutcome::Matched(r) => {
                assert_eq!(r.rule_id, "r_v8");
                assert!(!r.version_unknown);
            }
            other => panic!("expected Matched r_v8, got {other:?}"),
        }

        // 手动 overrides.version_group_scoped 强制选 none 组（即使版本匹配 8.0.50，version_unknown == false）
        let none_gid = pack.apps[0].rules[1].version_group_id.clone();
        let ov = Overrides {
            loaded: true,
            apps: Vec::new(),
            scenes: Vec::new(),
            version_groups: vec![crate::overrides::VersionGroupOverride {
                app_key: "sub:test.vg:0".into(),
                group_id: none_gid,
            }],
        };
        let mut b3 = Budget::new_event();
        match eval_a11y(&pack, &input_v8, &[], &ov, &mut b3) {
            EvalOutcome::Matched(r) => {
                assert_eq!(r.rule_id, "r_none");
                assert!(!r.version_unknown);
            }
            other => panic!("expected manual override r_none, got {other:?}"),
        }

        // stale group_id 回退自动匹配
        let ov_stale = Overrides {
            loaded: true,
            apps: Vec::new(),
            scenes: Vec::new(),
            version_groups: vec![crate::overrides::VersionGroupOverride {
                app_key: "sub:test.vg:0".into(),
                group_id: "0".repeat(64),
            }],
        };
        let mut b4 = Budget::new_event();
        match eval_a11y(&pack, &input_v8, &[], &ov_stale, &mut b4) {
            EvalOutcome::Matched(r) => {
                assert_eq!(r.rule_id, "r_v8");
                assert!(!r.version_unknown);
            }
            other => panic!("expected stale fallback r_v8, got {other:?}"),
        }
    }

    #[test]
    fn ocr_direction_anchor_sets_and_empty_lines_b4_n4() {
        let ord = [0usize];
        let excl = [false];
        // ZH 规则集含消费成功/已支付/付款完成/已存入零钱
        let t_zh = vec!["消费成功".to_string()];
        let (exp, inc, en) =
            select_ocr_direction_anchors("wechat.ocr.pay_detail", &t_zh, &excl, &ord);
        assert!(!en);
        assert!(exp.contains(&"消费成功"));
        assert!(exp.contains(&"已支付"));
        assert!(exp.contains(&"付款完成"));
        assert!(inc.contains(&"已存入零钱"));

        // merchant_transfer 规则集含商家转账收入锚点
        let (m_exp, m_inc, m_en) =
            select_ocr_direction_anchors("wechat.ocr.merchant_transfer", &t_zh, &excl, &ord);
        assert!(!m_en);
        assert!(m_exp.contains(&"付款完成"));
        assert!(m_inc.contains(&"商家转账"));
        assert!(m_inc.contains(&"已存入零钱"));

        // EN 规则集 english=true
        let (e_exp, e_inc, e_en) =
            select_ocr_direction_anchors("wechat.ocr.pay_detail_en", &t_zh, &excl, &ord);
        assert!(e_en);
        assert!(e_exp.contains(&"Payment Successful"));
        assert!(e_exp.contains(&"Payment Completed"));
        assert!(e_inc.contains(&"Payment Received"));
        assert!(e_inc.contains(&"Payment Received Successfully"));

        // 未知规则 id 按内容回退：商家转账 / EN（含否定词守卫） / ZH
        let t_mt = vec!["商家转账到账".to_string()];
        let (_, inc_fb_mt, en_fb_mt) =
            select_ocr_direction_anchors("custom.rule", &t_mt, &excl, &ord);
        assert!(!en_fb_mt && inc_fb_mt.contains(&"商家转账"));

        let t_en_ok = vec!["Payment Received".to_string()];
        let (_, _, en_fb_ok) = select_ocr_direction_anchors("custom.rule", &t_en_ok, &excl, &ord);
        assert!(en_fb_ok);

        let t_en_neg = vec!["Payment Received failed".to_string()];
        let (_, _, en_fb_neg) = select_ocr_direction_anchors("custom.rule", &t_en_neg, &excl, &ord);
        assert!(!en_fb_neg);

        // N4：空行事件下 OCR direction 策略应走缺失/歧义路径且不 panic
        let json = r#"{
          "schema": 2, "id": "test.ocr.dir_empty", "name": "DirEmpty", "version": 1, "minEngine": 2,
          "apps": [{
            "packageNames": ["com.tencent.mm"],
            "scenes": [{ "id": "s_ocr", "name": "OCR" }],
            "rules": [{
              "id": "wechat.ocr.pay_detail_en", "mode": "ocr", "scene": "s_ocr",
              "when": {},
              "steps": [
                { "op": "direction", "as": "dir", "strategy": "ocr", "onMissing": "reject" }
              ],
              "emit": { "type": "expense", "empty": true, "currency": "USD", "timeFallback": "reject" }
            }]
          }]
        }"#;
        let pack = compile_v2_pack(&crate::v1json::parse(json).unwrap()).unwrap();
        let empty_in = OcrInput {
            package: "com.tencent.mm",
            version: VersionInfo::default(),
            lines: &[],
            now_ms: 1_760_000_000_000,
            utc_offset_ms: 28_800_000,
            hour: 10,
        };
        let mut b = Budget::new_event();
        let (out, tr) = eval_ocr_with_trace(&pack, &empty_in, &Overrides::default(), &mut b);
        assert!(matches!(out, V2OcrEvalOutcome::Continue { .. }));
        assert_eq!(tr.last_reason_code, Some(ReasonCode::DirectionAmbiguous));
    }

    #[test]
    fn eval_v1_compat_pair_semantics_b6() {
        let mut b = Budget::new_event();
        // ASCII trim 与跳过空行：整行等于 label + sameLine -> false
        let exact_same = vec!["  支付方式  ".to_string(), "微信零钱".to_string()];
        assert!(!eval_v1_cond(
            &V2WhenV1Cond::Pair {
                label: "支付方式".into(),
                value: Some("sameLine".into()),
            },
            &exact_same,
            &mut b
        )
        .unwrap());

        // label 后仅分隔符 + sameLine -> false
        let sep_only = vec!["支付方式：   ".to_string()];
        assert!(!eval_v1_cond(
            &V2WhenV1Cond::Pair {
                label: "支付方式".into(),
                value: Some("sameLine".into()),
            },
            &sep_only,
            &mut b
        )
        .unwrap());

        // strip_label_prefix 后有值 + sameLine -> true
        let same_ok = vec!["支付方式： 微信零钱".to_string()];
        assert!(eval_v1_cond(
            &V2WhenV1Cond::Pair {
                label: "支付方式".into(),
                value: Some("sameLine".into()),
            },
            &same_ok,
            &mut b
        )
        .unwrap());

        // nextLine 跳过空行找到下一个非空 trimmed 行 -> true
        let next_skip_blank = vec![
            "支付方式".to_string(),
            "   \t ".to_string(),
            "  微信零钱 ".to_string(),
        ];
        assert!(eval_v1_cond(
            &V2WhenV1Cond::Pair {
                label: "支付方式".into(),
                value: Some("nextLine".into()),
            },
            &next_skip_blank,
            &mut b
        )
        .unwrap());

        // 未知 value 模式 -> false
        assert!(!eval_v1_cond(
            &V2WhenV1Cond::Pair {
                label: "支付方式".into(),
                value: Some("unknownMode".into()),
            },
            &next_skip_blank,
            &mut b
        )
        .unwrap());
    }

    #[test]
    fn eval_ocr_select_anchor_ocr_participating_and_matched_index_b2r() {
        // 故意打乱数组存储序与几何顺序，验证 sort:ocrRows 下 matchedIndex 与 participating 仍保持原数组 0-based 下标
        let json = r#"{
          "schema": 2, "id": "test.ocr.anchor_b2r", "name": "B2R", "version": 1, "minEngine": 2,
          "apps": [{
            "packageNames": ["com.tencent.mm"],
            "scenes": [{ "id": "s_ocr", "name": "OCR" }],
            "rules": [{
              "id": "r_srr", "mode": "ocr", "scene": "s_ocr",
              "when": {},
              "steps": [
                {
                  "op": "select", "as": "m", "matchedIndex": "mIdx",
                  "source": "ocr.lines", "sort": "ocrRows",
                  "anchor": { "ocr": "sameRowRight", "ref": 1 }
                },
                {
                  "op": "select", "as": "nl", "matchedIndex": "nlIdx",
                  "source": "ocr.lines",
                  "anchor": { "ocr": "nextLineBelow", "ref": 1 }
                },
                {
                  "op": "select", "as": "ct", "matchedIndex": "ctIdx",
                  "source": "ocr.lines",
                  "anchor": { "ocr": "continuation", "ref": 4 }
                },
                {
                  "op": "select", "as": "miss", "matchedIndex": "missIdx",
                  "source": "ocr.lines",
                  "required": false,
                  "anchor": { "ocr": "sameRowRight", "ref": 99 }
                },
                {
                  "op": "validate",
                  "checks": [
                    { "kind": "present", "cond": { "op": "intCmp", "left": "value:mIdx", "cmp": "eq", "right": 1 } },
                    { "kind": "present", "cond": { "op": "intCmp", "left": "value:nlIdx", "cmp": "eq", "right": 1 } },
                    { "kind": "present", "cond": { "op": "intCmp", "left": "value:ctIdx", "cmp": "eq", "right": 4 } }
                  ],
                  "onFail": "continue"
                }
              ],
              "emit": {
                "type": "expense",
                "empty": true,
                "currency": "CNY",
                "timeFallback": "reject",
                "merchant": "{m}",
                "orderId": "{ct}",
                "note": "{mIdx}|{nlIdx}|{ctIdx}|{missIdx}|{nl}"
              }
            }]
          }]
        }"#;
        let pack = compile_v2_pack(&crate::v1json::parse(json).unwrap()).unwrap();
        let lines = vec![
            // index 0: 位于右侧第二个 value 行（置信度 510，必须被 sameRowRight 计入 minConfPermille）
            OcrLine {
                text: "有限公司".into(),
                left: 160,
                top: 0,
                right: 260,
                bottom: 20,
                conf_permille: 510,
            },
            // index 1: 标签行（ref = 1，置信度 880）
            OcrLine {
                text: "商户".into(),
                left: 0,
                top: 0,
                right: 60,
                bottom: 20,
                conf_permille: 880,
            },
            // index 2: 右侧第一个 value 行（置信度 900）
            OcrLine {
                text: "星巴克".into(),
                left: 80,
                top: 0,
                right: 150,
                bottom: 20,
                conf_permille: 900,
            },
            // index 3: nextLineBelow 目标行（置信度 750）
            OcrLine {
                text: "咖啡厅".into(),
                left: 0,
                top: 40,
                right: 100,
                bottom: 60,
                conf_permille: 750,
            },
            // index 4: continuation 起始行（ref = 4，置信度 920）
            OcrLine {
                text: "123456".into(),
                left: 0,
                top: 100,
                right: 100,
                bottom: 120,
                conf_permille: 920,
            },
            // index 5: continuation 续行（置信度 480，必须被 continuation 计入 minConfPermille）
            OcrLine {
                text: "789012".into(),
                left: 0,
                top: 125,
                right: 100,
                bottom: 145,
                conf_permille: 480,
            },
        ];
        let input = OcrInput {
            package: "com.tencent.mm",
            version: VersionInfo::default(),
            lines: &lines,
            now_ms: 1_760_000_000_000,
            utc_offset_ms: 28_800_000,
            hour: 10,
        };
        let mut b = Budget::new_event();
        match eval_ocr(&pack, &input, &Overrides::default(), &mut b) {
            V2OcrEvalOutcome::Matched(r) => {
                // sameRowRight(1) 必须包含 ref=1 及全部 value 行 2,0
                assert!(r.participating_lines.contains(&1));
                assert!(r.participating_lines.contains(&2));
                assert!(r.participating_lines.contains(&0));
                // nextLineBelow(1) 必须包含 1,3
                assert!(r.participating_lines.contains(&3));
                // continuation(4) 必须包含 4,5
                assert!(r.participating_lines.contains(&4));
                assert!(r.participating_lines.contains(&5));
                assert_eq!(r.min_conf_permille, 480);
                assert!(r.low_confidence);
                assert_eq!(r.merchant.as_deref(), Some("星巴克 有限公司"));
                assert_eq!(r.order_id.as_deref(), Some("123456789012"));
            }
            other => panic!("expected Matched, got {other:?}"),
        }

        // 单独验证 sameRowRight 多值行（无 continuation 干扰）：index 0 的 510 必被计入
        let json_srr = r#"{
          "schema": 2, "id": "test.ocr.anchor_srr", "name": "SRR", "version": 1, "minEngine": 2,
          "apps": [{
            "packageNames": ["com.tencent.mm"],
            "scenes": [{ "id": "s_ocr", "name": "OCR" }],
            "rules": [{
              "id": "r_srr_only", "mode": "ocr", "scene": "s_ocr",
              "when": {},
              "steps": [
                {
                  "op": "select", "as": "m", "matchedIndex": "mIdx",
                  "source": "ocr.lines", "sort": "ocrRows",
                  "anchor": { "ocr": "sameRowRight", "ref": 1 }
                },
                {
                  "op": "validate",
                  "checks": [{ "kind": "present", "cond": { "op": "intCmp", "left": "value:mIdx", "cmp": "eq", "right": 1 } }],
                  "onFail": "continue"
                }
              ],
              "emit": {
                "type": "expense", "empty": true, "currency": "CNY", "timeFallback": "reject",
                "merchant": "{m}"
              }
            }]
          }]
        }"#;
        let pack_srr = compile_v2_pack(&crate::v1json::parse(json_srr).unwrap()).unwrap();
        let mut b2 = Budget::new_event();
        match eval_ocr(&pack_srr, &input, &Overrides::default(), &mut b2) {
            V2OcrEvalOutcome::Matched(r) => {
                assert_eq!(r.participating_lines, vec![1, 2, 0]);
                assert_eq!(r.min_conf_permille, 510);
                assert!(r.low_confidence);
                assert_eq!(r.merchant.as_deref(), Some("星巴克 有限公司"));
            }
            other => panic!("expected Matched for srr_only with mIdx==1, got {other:?}"),
        }

        // ref 行自身低置信度也必须计入
        let mut lines_ref_low = lines.clone();
        lines_ref_low[1].conf_permille = 350;
        let in_low = OcrInput {
            lines: &lines_ref_low,
            ..input
        };
        let mut b3 = Budget::new_event();
        match eval_ocr(&pack_srr, &in_low, &Overrides::default(), &mut b3) {
            V2OcrEvalOutcome::Matched(r) => {
                assert_eq!(r.min_conf_permille, 350);
                assert!(r.low_confidence);
            }
            other => panic!("expected Matched with ref low conf, got {other:?}"),
        }
    }
}
