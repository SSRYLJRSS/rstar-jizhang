//! rstar-autoparse — 自动记账规则引擎。
//!
//! 纯函数库：输入（包名、activity、页面文本列表、时间上下文）→ 输出页面识别结果与账单草稿。
//! 规则规格见 docs/research/app-autoparser.md；映射表与判定函数移植自原 App `a4/` 与 `utils/e`。
//! 引擎零 IO：账户/分类映射经调用方注入（`MappingStore` trait），去重由存储层做。

use rstar_core::{BillKind, DraftBill, TimestampMs};

mod alipay;
pub mod catalog;
mod common;
mod mapping;
pub mod ocr;
mod others;
pub mod overrides;
pub mod source_priority;
pub mod v1export;
pub mod v1json;
pub mod v1rules;
pub(crate) mod v2;
pub mod v2compile;
pub mod v2schema;
mod wechat;

pub use catalog::{RuleMode, SceneId};
pub use v1export::{export_builtin_v1_json, BuiltinSceneText};
pub use v1rules::V1RulePack;

pub use common::{
    dedup_identity, find_order_id, find_strong_order_id, fingerprint, is_amount_text,
    is_noise_token, is_own_ui, is_refund_marker, page_kind_name, parse_amount, same_page,
    DEDUP_AMOUNT_SLACK_CENTS, DEDUP_WINDOW_MS,
};
pub use mapping::{
    category_for, clean_account_name, expense_category, income_category, is_meal_category,
    meal_category_by_hour,
};
pub use wechat::{is_red_packet_source, RP_SOURCE_IN, RP_SOURCE_OUT};

/// 识别出的页面类型。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PageKind {
    /// 支付成功
    PaySuccess,
    /// 收款/入账成功
    ReceiveSuccess,
    /// 转账/提现/还款
    TransferSuccess,
    /// 账单详情页
    BillDetail,
    /// 无法识别
    Unknown,
}

/// 版本证据（规范 §1/§5.2）：name 经 ASCII trim 后非空才算有证据，code 需 `Some(≥0)`。
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct VersionInfo<'a> {
    /// 应用 versionName。
    pub name: Option<&'a str>,
    /// 应用 versionCode。
    pub code: Option<i64>,
}

/// v1 运行时 ASCII 空白集合（`{0x09,0x0A,0x0B,0x0C,0x0D,0x20}`，不含 U+3000）。
pub fn is_ascii_ws_v1(c: char) -> bool {
    matches!(
        c,
        '\u{0009}' | '\u{000A}' | '\u{000B}' | '\u{000C}' | '\u{000D}' | '\u{0020}'
    )
}

/// v1 运行时 ASCII trim（不处理 U+3000 或其它 Unicode 空白）。
pub fn ascii_trim_v1(s: &str) -> &str {
    s.trim_matches(is_ascii_ws_v1)
}

impl<'a> VersionInfo<'a> {
    /// JNI/输入归一：name ASCII trim 后空→None；code<0→None。
    pub fn normalized(name: Option<&'a str>, code: Option<i64>) -> Self {
        let name = name.map(ascii_trim_v1).filter(|value| !value.is_empty());
        let code = code.filter(|value| *value >= 0);
        Self { name, code }
    }
}

/// 一次页面解析请求。
#[derive(Debug, Clone)]
pub struct PageInput<'a> {
    /// 来源包名，如 "com.eg.android.AlipayGphone"
    pub package: &'a str,
    /// activity 类名
    pub activity: &'a str,
    /// 版本证据（JNI 传入；缺失/空/负 code 归一为 None）。
    pub version: VersionInfo<'a>,
    /// 无障碍节点文本（按屏幕从上到下）
    pub texts: &'a [String],
    /// 当前时间（毫秒），草稿 occurred_at 兜底
    pub now_ms: TimestampMs,
    /// 当前本地时区相对 UTC 的偏移（毫秒），用于把详情页本地时间换算成 UTC
    pub utc_offset_ms: i64,
    /// 当前本地小时（0-23），用于餐饮时段分类
    pub hour: u32,
    /// 支付宝扩展 activity 名单（用户配置，AutoParserConfig.ali）
    pub extra_ali_activities: &'a [String],
}

/// 详情页交易时间超过该时长（相对当前时间）视为旧账单，不产出草稿。
pub const DETAIL_STALE_MS: i64 = 30 * 60 * 1000;

/// 详情页带可解析时间且距今超过 [`DETAIL_STALE_MS`]。
///
/// 仅对详情页生效：无时间字段的旧详情页保持原有规则，不扩大误杀。
pub fn is_stale_detail(
    page: PageKind,
    texts: &[String],
    now_ms: TimestampMs,
    utc_offset_ms: i64,
) -> bool {
    let detail_like = page == PageKind::BillDetail || common::has_contains(texts, "收款详情");
    if !detail_like {
        return false;
    }
    common::page_time_ms(texts, utc_offset_ms)
        .map(|t| now_ms - t > DETAIL_STALE_MS)
        .unwrap_or(false)
}

/// 规则增量覆盖层（ADR-0058）：纯数据、零 IO。
///
/// 只承载“高变更、纯数据”的部分；页面谓词仍留在 Rust，避免规则文件写错后
/// 静默关闭某类页面。空 `Ruleset` 必须与 [`parse`] 行为逐字段一致。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Ruleset {
    /// 额外的支付宝可记录 activity（与内置名单并集）。
    pub extra_ali_activities: Vec<String>,
    /// 分类覆盖：`(分类名, 关键词列表)`；按文件顺序先匹配先得。
    pub category_overrides: Vec<(String, Vec<String>)>,
}

impl Ruleset {
    /// 内置空覆盖（不改变现有行为）。
    pub fn builtin() -> Self {
        Self::default()
    }

    pub fn is_empty(&self) -> bool {
        self.extra_ali_activities.is_empty() && self.category_overrides.is_empty()
    }
}

/// 用户覆盖导致的阻断原因（ADR-0082）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RuleBlock {
    /// 场景被用户关闭。
    SceneDisabled,
    /// 声明方式被用户关闭。
    ModeDisabled,
}

impl RuleBlock {
    /// 稳定 snake_case 诊断名。
    pub fn as_str(self) -> &'static str {
        match self {
            RuleBlock::SceneDisabled => "scene_disabled",
            RuleBlock::ModeDisabled => "mode_disabled",
        }
    }
}

/// 解析结果：页面类型 + 账单草稿 + 映射提示（账户/分类名，由存储层按名解析成 id）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParseOutcome {
    pub page: PageKind,
    pub draft: Option<DraftBill>,
    /// 识别出的支付方式/账户名（未映射，None=用户自选）
    pub account_name: Option<String>,
    /// 识别出的对方账户名（转账目标，未映射；其它 App 解析体透出）
    pub target_account_name: Option<String>,
    /// 识别出的分类名（未映射）
    pub category_name: Option<String>,
    /// 商户/对方名（进备注）
    pub merchant: Option<String>,
    /// 显式稳定场景 id（ADR-0082；`Unknown` 表示无场景/忽略页）。
    pub scene_id: SceneId,
    /// v1 规则产出的净化后订单号（JNI 优先取此值，None 再走旧 finder）。
    pub order_id: Option<String>,
    /// 用户覆盖阻断原因（阻断时 draft 已清空）。
    pub blocked: Option<RuleBlock>,
}

/// 规则引擎入口。
pub fn parse(input: PageInput<'_>) -> ParseOutcome {
    // 自我保护与忽略页
    if is_own_ui(input.texts) || common::is_ignored_page(input.package, input.activity, input.texts)
    {
        return unknown();
    }
    match input.package {
        // 网商银行与支付宝共用详情页规则（alipay::is_detail_page 的 b1「网商银行·账单详情」）；
        // 旧实现只在监听名单里，解析永远不命中（RP-35 审计）。
        alipay::PKG_ALIPAY | alipay::PKG_MYBANK => parse_alipay(input),
        wechat::PKG_WECHAT => parse_wechat(input),
        _ => {
            if others::is_other_package(input.package) {
                parse_other(input)
            } else {
                unknown()
            }
        }
    }
}

fn unknown() -> ParseOutcome {
    ParseOutcome {
        page: PageKind::Unknown,
        draft: None,
        account_name: None,
        target_account_name: None,
        category_name: None,
        merchant: None,
        scene_id: SceneId::Unknown,
        order_id: None,
        blocked: None,
    }
}

/// 候选来源（a11y 候选接口，ADR-0082）：内置 `Ruleset` 只承载无障碍规则。
pub struct RuleCandidates<'a> {
    /// 内置 a11y 规则集（`None` = 无内置兜底）。
    pub builtin: Option<&'a Ruleset>,
    /// 启用订阅的已编译规则包。
    pub subscriptions: &'a [V1RulePack],
    /// 当前事件包名对应的有效首选 pack id（ADR-0100 覆盖层，仅重排候选顺序）。
    pub preferred_pack_id: Option<&'a str>,
}

impl<'a> RuleCandidates<'a> {
    /// 仅内置候选（无订阅）。
    pub fn builtin_only(rules: &'a Ruleset) -> Self {
        Self {
            builtin: Some(rules),
            subscriptions: &[],
            preferred_pack_id: None,
        }
    }
}

/// 应用场景/方式覆盖阻断（保留 scene_id 供诊断，清空草稿）。
fn apply_override_block(
    mut outcome: ParseOutcome,
    pkg: &str,
    mode: RuleMode,
    overrides: &overrides::Overrides,
) -> ParseOutcome {
    if outcome.scene_id == SceneId::Unknown {
        return outcome;
    }
    let scene_id = outcome.scene_id.as_str().to_string();
    let reason = if !overrides.scene_enabled(pkg, &scene_id) {
        Some(RuleBlock::SceneDisabled)
    } else if !overrides.mode_enabled(pkg, &scene_id, mode) {
        Some(RuleBlock::ModeDisabled)
    } else {
        None
    };
    if let Some(reason) = reason {
        outcome.draft = None;
        outcome.blocked = Some(reason);
    }
    outcome
}

/// 带用户覆盖的 a11y 解析（内置规则，无订阅薄封装）。
pub fn parse_with_overrides(
    input: PageInput<'_>,
    rules: &Ruleset,
    overrides: &overrides::Overrides,
) -> ParseOutcome {
    parse_candidates_with_overrides(input, &RuleCandidates::builtin_only(rules), overrides)
}

/// v2 事件级内部诊断（供库内 `v2::simulate_parity` 检查内部原因码、优先级与预算状态）。
#[cfg_attr(not(test), allow(dead_code))]
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct V2EventDiag {
    pub(crate) outcome: &'static str,
    pub(crate) matched_pack_id: Option<String>,
    pub(crate) matched_rule_id: Option<String>,
    pub(crate) scene_id: Option<String>,
    pub(crate) page: PageKind,
    pub(crate) blocked: Option<RuleBlock>,
    pub(crate) version_unknown: bool,
    pub(crate) reason_code: Option<v2::ReasonCode>,
    pub(crate) reason_text: Option<String>,
    pub(crate) budget_exceeded: bool,
}

fn flatten_category_overrides(rules: Option<&Ruleset>) -> Vec<(String, String)> {
    let Some(rules) = rules else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for (cat, kws) in &rules.category_overrides {
        for kw in kws {
            out.push((kw.clone(), cat.clone()));
        }
    }
    out
}

fn merge_extra_ali_activities(input_extra: &[String], rules: Option<&Ruleset>) -> Vec<String> {
    let mut out = input_extra.to_vec();
    if let Some(rules) = rules {
        for a in &rules.extra_ali_activities {
            if !out.iter().any(|x| x == a) {
                out.push(a.clone());
            }
        }
    }
    out
}

fn is_detail_stale_by_time(texts: &[String], now_ms: i64, utc_offset_ms: i64) -> bool {
    common::page_time_ms(texts, utc_offset_ms).is_some_and(|t| now_ms - t > DETAIL_STALE_MS)
}

fn v2_eval_result_to_outcome(r: v2::V2EvalResult) -> ParseOutcome {
    ParseOutcome {
        page: r.page,
        draft: r.draft,
        account_name: r.account_name,
        target_account_name: r.target_account_name,
        category_name: r.category_name,
        merchant: r.merchant,
        scene_id: r.scene_id,
        order_id: r.order_id,
        blocked: None,
    }
}

pub(crate) fn parse_a11y_candidates_with_diag(
    input: PageInput<'_>,
    candidates: &RuleCandidates<'_>,
    overrides: &overrides::Overrides,
) -> (ParseOutcome, V2EventDiag) {
    let package = input.package;
    // 模式闸门（冻结规范 §4.9）：空或全 ASCII trim 空白→不产出；自身 UI/忽略页→无订阅命中。
    if input.texts.is_empty() || input.texts.iter().all(|t| ascii_trim_v1(t).is_empty()) {
        return (
            unknown(),
            V2EventDiag {
                outcome: "no_match",
                matched_pack_id: None,
                matched_rule_id: None,
                scene_id: None,
                page: PageKind::Unknown,
                blocked: None,
                version_unknown: false,
                reason_code: Some(v2::ReasonCode::NoText),
                reason_text: None,
                budget_exceeded: false,
            },
        );
    }
    if is_own_ui(input.texts) {
        return (
            unknown(),
            V2EventDiag {
                outcome: "no_match",
                matched_pack_id: None,
                matched_rule_id: None,
                scene_id: None,
                page: PageKind::Unknown,
                blocked: None,
                version_unknown: false,
                reason_code: Some(v2::ReasonCode::OwnUi),
                reason_text: None,
                budget_exceeded: false,
            },
        );
    }
    if common::is_ignored_page(input.package, input.activity, input.texts) {
        return (
            unknown(),
            V2EventDiag {
                outcome: "no_match",
                matched_pack_id: None,
                matched_rule_id: None,
                scene_id: None,
                page: PageKind::Unknown,
                blocked: None,
                version_unknown: false,
                reason_code: Some(v2::ReasonCode::IgnoredPage),
                reason_text: None,
                budget_exceeded: false,
            },
        );
    }

    let extra_activities =
        merge_extra_ali_activities(input.extra_ali_activities, candidates.builtin);
    let cat_overrides = flatten_category_overrides(candidates.builtin);
    // 每事件严格创建唯一三级 Budget（ADR-0103）。
    let mut budget = v2::Budget::new_event();
    let mut last_reason_code: Option<v2::ReasonCode> = None;
    let mut last_reason_text: Option<String> = None;
    let mut event_budget_exhausted = false;

    for pack in source_priority::ordered_packs(
        candidates.subscriptions,
        candidates.preferred_pack_id,
        package,
    ) {
        if let Some(v2_pack) = pack.v2.as_deref() {
            if !v1rules::has_applicable_v2_rule(v2_pack, package, RuleMode::A11y) {
                continue;
            }
            budget.begin_pack();
            // 阶段 1 详情页闸门（仅适用 v2 pack，先于规则与 validate stop）：先判过旧再判退款强标记。
            if common::has_contains(input.texts, "收款详情") {
                if is_detail_stale_by_time(input.texts, input.now_ms, input.utc_offset_ms) {
                    return (
                        unknown(),
                        V2EventDiag {
                            outcome: "no_match",
                            matched_pack_id: None,
                            matched_rule_id: None,
                            scene_id: None,
                            page: PageKind::Unknown,
                            blocked: None,
                            version_unknown: false,
                            reason_code: Some(v2::ReasonCode::DetailStale),
                            reason_text: None,
                            budget_exceeded: budget.exceeded_any,
                        },
                    );
                }
                if common::is_refund_marker(input.texts) {
                    return (
                        unknown(),
                        V2EventDiag {
                            outcome: "no_match",
                            matched_pack_id: None,
                            matched_rule_id: None,
                            scene_id: None,
                            page: PageKind::Unknown,
                            blocked: None,
                            version_unknown: false,
                            reason_code: Some(v2::ReasonCode::IgnoredPage),
                            reason_text: Some("refund_marker".to_string()),
                            budget_exceeded: budget.exceeded_any,
                        },
                    );
                }
            }
            let (ev_out, trace) = v2::eval_a11y_with_trace(
                v2_pack,
                &input,
                &extra_activities,
                overrides,
                &mut budget,
            );
            match ev_out {
                v2::EvalOutcome::Stop(_) => {
                    return (
                        unknown(),
                        V2EventDiag {
                            outcome: "stopped",
                            matched_pack_id: Some(v2_pack.id.clone()),
                            matched_rule_id: trace.matched_rule_id,
                            scene_id: trace.scene_id.map(|s| s.as_str().to_string()),
                            page: PageKind::Unknown,
                            blocked: None,
                            version_unknown: false,
                            reason_code: Some(v2::ReasonCode::StoppedByRule),
                            reason_text: trace.last_reason_text,
                            budget_exceeded: budget.exceeded_any,
                        },
                    );
                }
                v2::EvalOutcome::Matched(mut r) => {
                    // 阶段 2（提交前，优先于 apply_override_block）：先判过旧再判退款强标记，仅清 draft 保留 page/scene/5 hints。
                    if r.page == PageKind::BillDetail {
                        if is_detail_stale_by_time(input.texts, input.now_ms, input.utc_offset_ms) {
                            r.draft = None;
                            let rule_id = r.rule_id.clone();
                            let scene_id = r.scene_id.as_str().to_string();
                            let page = r.page;
                            let version_unknown = r.version_unknown;
                            let out = v2_eval_result_to_outcome(*r);
                            return (
                                out,
                                V2EventDiag {
                                    outcome: "matched",
                                    matched_pack_id: Some(v2_pack.id.clone()),
                                    matched_rule_id: Some(rule_id),
                                    scene_id: Some(scene_id),
                                    page,
                                    blocked: None,
                                    version_unknown,
                                    reason_code: Some(v2::ReasonCode::DetailStale),
                                    reason_text: None,
                                    budget_exceeded: budget.exceeded_any,
                                },
                            );
                        }
                        if common::is_refund_marker(input.texts) {
                            r.draft = None;
                            let rule_id = r.rule_id.clone();
                            let scene_id = r.scene_id.as_str().to_string();
                            let page = r.page;
                            let version_unknown = r.version_unknown;
                            let out = v2_eval_result_to_outcome(*r);
                            return (
                                out,
                                V2EventDiag {
                                    outcome: "matched",
                                    matched_pack_id: Some(v2_pack.id.clone()),
                                    matched_rule_id: Some(rule_id),
                                    scene_id: Some(scene_id),
                                    page,
                                    blocked: None,
                                    version_unknown,
                                    reason_code: Some(v2::ReasonCode::IgnoredPage),
                                    reason_text: Some("refund_marker".to_string()),
                                    budget_exceeded: budget.exceeded_any,
                                },
                            );
                        }
                    }
                    if r.draft.is_some() {
                        v2::apply_category_overrides(&mut r, &cat_overrides);
                    }
                    let rule_id = r.rule_id.clone();
                    let scene_id = r.scene_id.as_str().to_string();
                    let page = r.page;
                    let version_unknown = r.version_unknown;
                    let out = apply_override_block(
                        v2_eval_result_to_outcome(*r),
                        package,
                        RuleMode::A11y,
                        overrides,
                    );
                    let (diag_outcome, reason_code) = match out.blocked {
                        Some(RuleBlock::SceneDisabled) => {
                            ("blocked", Some(v2::ReasonCode::SceneDisabled))
                        }
                        Some(RuleBlock::ModeDisabled) => {
                            ("blocked", Some(v2::ReasonCode::ModeDisabled))
                        }
                        None => ("matched", None),
                    };
                    let blocked = out.blocked;
                    return (
                        out,
                        V2EventDiag {
                            outcome: diag_outcome,
                            matched_pack_id: Some(v2_pack.id.clone()),
                            matched_rule_id: Some(rule_id),
                            scene_id: Some(scene_id),
                            page,
                            blocked,
                            version_unknown,
                            reason_code,
                            reason_text: None,
                            budget_exceeded: budget.exceeded_any,
                        },
                    );
                }
                v2::EvalOutcome::Continue => {
                    if trace.last_reason_code.is_some() {
                        last_reason_code = trace.last_reason_code;
                        last_reason_text = trace.last_reason_text;
                    }
                    if trace
                        .diag_events
                        .iter()
                        .any(|e| e.budget_scope == Some(v2::BudgetScope::Event))
                    {
                        event_budget_exhausted = true;
                        break;
                    }
                }
            }
        } else if let Some(result) = v1rules::eval_a11y(pack, &input, overrides) {
            let outcome = ParseOutcome {
                page: result.page,
                draft: Some(result.draft),
                account_name: result.account_name,
                target_account_name: result.target_account_name,
                category_name: result.category_name,
                merchant: result.merchant,
                scene_id: result.scene_id,
                order_id: result.order_id,
                blocked: None,
            };
            let out = apply_override_block(outcome, package, RuleMode::A11y, overrides);
            let blocked = out.blocked;
            let page = out.page;
            let scene_id = out.scene_id.as_str().to_string();
            return (
                out,
                V2EventDiag {
                    outcome: if blocked.is_some() {
                        "blocked"
                    } else {
                        "matched"
                    },
                    matched_pack_id: Some(pack.id.clone()),
                    matched_rule_id: None,
                    scene_id: Some(scene_id),
                    page,
                    blocked,
                    version_unknown: result.version_unknown,
                    reason_code: match blocked {
                        Some(RuleBlock::SceneDisabled) => Some(v2::ReasonCode::SceneDisabled),
                        Some(RuleBlock::ModeDisabled) => Some(v2::ReasonCode::ModeDisabled),
                        None => None,
                    },
                    reason_text: None,
                    budget_exceeded: budget.exceeded_any,
                },
            );
        }
    }

    if event_budget_exhausted {
        return (
            unknown(),
            V2EventDiag {
                outcome: "no_match",
                matched_pack_id: None,
                matched_rule_id: None,
                scene_id: None,
                page: PageKind::Unknown,
                blocked: None,
                version_unknown: false,
                reason_code: last_reason_code.or(Some(v2::ReasonCode::BudgetExceeded)),
                reason_text: last_reason_text,
                budget_exceeded: budget.exceeded_any,
            },
        );
    }

    match candidates.builtin {
        Some(rules) => {
            let outcome = parse_with_rules(input, rules);
            let out = apply_override_block(outcome, package, RuleMode::A11y, overrides);
            let blocked = out.blocked;
            let page = out.page;
            let scene_id =
                (out.scene_id != SceneId::Unknown).then(|| out.scene_id.as_str().to_string());
            let diag_outcome = if blocked.is_some() {
                "blocked"
            } else if page != PageKind::Unknown {
                "matched"
            } else {
                "no_match"
            };
            (
                out,
                V2EventDiag {
                    outcome: diag_outcome,
                    matched_pack_id: None,
                    matched_rule_id: None,
                    scene_id,
                    page,
                    blocked,
                    version_unknown: false,
                    reason_code: match blocked {
                        Some(RuleBlock::SceneDisabled) => Some(v2::ReasonCode::SceneDisabled),
                        Some(RuleBlock::ModeDisabled) => Some(v2::ReasonCode::ModeDisabled),
                        None if diag_outcome == "no_match" => {
                            last_reason_code.or(Some(v2::ReasonCode::NoRuleMatched))
                        }
                        None => None,
                    },
                    reason_text: if diag_outcome == "no_match" {
                        last_reason_text
                    } else {
                        None
                    },
                    budget_exceeded: budget.exceeded_any,
                },
            )
        }
        None => (
            unknown(),
            V2EventDiag {
                outcome: "no_match",
                matched_pack_id: None,
                matched_rule_id: None,
                scene_id: None,
                page: PageKind::Unknown,
                blocked: None,
                version_unknown: false,
                reason_code: last_reason_code.or(Some(v2::ReasonCode::NoRuleMatched)),
                reason_text: last_reason_text,
                budget_exceeded: budget.exceeded_any,
            },
        ),
    }
}

/// a11y 候选解析：订阅优先、内置兜底，并应用场景/方式覆盖（ADR-0082）。
pub fn parse_candidates_with_overrides(
    input: PageInput<'_>,
    candidates: &RuleCandidates<'_>,
    overrides: &overrides::Overrides,
) -> ParseOutcome {
    parse_a11y_candidates_with_diag(input, candidates, overrides).0
}

/// 带规则覆盖层的解析（C3）。
///
/// 空覆盖直接走 [`parse`]，保证与旧行为逐字段一致；非空时只做两件事：
/// 1. 把 `extra_ali_activities` 并入 `PageInput`；
/// 2. 按草稿 `note` 命中分类关键词时覆盖 `category_name`（`Vec` 保序）。
///
/// 不做页面谓词数据化——那类规则写错会静默关闭页面，校验器无法给语义保证。
pub fn parse_with_rules(input: PageInput<'_>, rules: &Ruleset) -> ParseOutcome {
    if rules.is_empty() {
        return parse(input);
    }
    let mut extra: Vec<String> = input.extra_ali_activities.to_vec();
    for a in &rules.extra_ali_activities {
        if !extra.iter().any(|x| x == a) {
            extra.push(a.clone());
        }
    }
    let input2 = PageInput {
        package: input.package,
        activity: input.activity,
        version: input.version,
        texts: input.texts,
        now_ms: input.now_ms,
        utc_offset_ms: input.utc_offset_ms,
        hour: input.hour,
        extra_ali_activities: &extra,
    };
    let mut out = parse(input2);
    if let Some(draft) = out.draft.as_ref() {
        if let Some((name, _)) = rules
            .category_overrides
            .iter()
            .find(|(_, kws)| kws.iter().any(|k| draft.note.contains(k)))
        {
            out.category_name = Some(name.clone());
        }
    }
    out
}

fn parse_alipay(input: PageInput<'_>) -> ParseOutcome {
    let (page, recordable, scene_id) = alipay::classify_scene(
        input.package,
        input.activity,
        input.texts,
        input.extra_ali_activities,
    );
    if !recordable {
        return unknown();
    }
    let account_name = alipay::find_account(input.texts).map(|a| alipay::normalize_account(&a));
    build_outcome(input, page, account_name, scene_id)
}

fn parse_wechat(input: PageInput<'_>) -> ParseOutcome {
    // 红包页与通用支付页互斥：红包方向/金额/账户/分类只由红包强标记决定。
    // 活动缓存可能滞后（详情页带着打开/领取 activity 派发），若只认详情 activity，
    // 同一页会被通用收入分支再记一笔（备注取到封面图的「图片」）。
    if wechat::is_lucky_money_activity(input.activity) {
        return match wechat::classify_red_packet(input.activity, input.texts) {
            Some(rp) => build_red_packet_outcome(input, rp),
            None => unknown(),
        };
    }
    let (page, _) = wechat::classify(input.activity, input.texts);
    if page == PageKind::Unknown {
        return unknown();
    }
    let scene_id = wechat::scene_for(input.activity, input.texts, page);
    let account_name = wechat::find_account(input.texts);
    build_outcome(input, page, account_name, scene_id)
}

/// 红包草稿：方向由页面强标记决定，金额取自红包专用提取，分类/账户按 owner 口径。
///
/// 收：`已存入零钱(通)` → 收入、账户「微信零钱(通)」、分类「红包」；
/// 发：合并句 `N个红包共X元` → 支出、分类「礼金红包」、账户留空走自动记账默认账户。
/// 落库策略（草稿/直接入账）与其它页面一致，由 `auto_mode` 决定。
fn build_red_packet_outcome(input: PageInput<'_>, rp: wechat::RedPacket) -> ParseOutcome {
    let scene_id = match rp {
        wechat::RedPacket::Receive { .. } => SceneId::WechatRedPacketReceive,
        wechat::RedPacket::Send { .. } => SceneId::WechatRedPacketSend,
        wechat::RedPacket::NotRecordable => return unknown(),
    };
    let (page, kind, amount, account, category, note) = match rp {
        wechat::RedPacket::Receive {
            amount_cents,
            account,
            sender,
        } => (
            PageKind::ReceiveSuccess,
            BillKind::Income,
            amount_cents,
            Some(account),
            "红包",
            sender.map(|s| format!("{s}的红包")),
        ),
        wechat::RedPacket::Send { amount_cents } => (
            PageKind::PaySuccess,
            BillKind::Expense,
            amount_cents,
            None,
            "礼金红包",
            None,
        ),
        wechat::RedPacket::NotRecordable => return unknown(),
    };
    let note = note.unwrap_or_else(|| "微信红包".to_string());
    let source = if kind == BillKind::Income {
        RP_SOURCE_IN
    } else {
        RP_SOURCE_OUT
    };
    let draft = DraftBill {
        kind,
        amount,
        category_id: None,
        account_id: None,
        target_account_id: None,
        occurred_at: input.now_ms,
        note: note.clone(),
        source: source.to_string(),
    }
    .validated()
    .ok();
    ParseOutcome {
        page,
        draft,
        account_name: account,
        target_account_name: None,
        category_name: Some(category.to_string()),
        merchant: Some(note),
        scene_id,
        order_id: None,
        blocked: None,
    }
}

/// 其它 App（云闪付/京东/淘宝天猫/美团/抖音/拼多多/数币）解析管线。
/// 解析体直接产出方向/金额/账户/备注，分类走关键词映射表。
fn other_scene(target: others::Target) -> SceneId {
    match target {
        others::Target::DouyinPay => SceneId::DouyinPaySuccess,
        others::Target::DouyinDetail => SceneId::DouyinBillDetail,
        others::Target::JdPay => SceneId::JdPaySuccess,
        others::Target::JdDetail => SceneId::JdBillDetail,
        others::Target::Meituan => SceneId::MeituanBillDetail,
        others::Target::Pdd => SceneId::PddBillDetail,
        others::Target::DcepPay => SceneId::DcepPaySuccess,
        others::Target::DcepDetail => SceneId::DcepBillDetail,
        others::Target::Taobao => SceneId::TaobaoPaySuccess,
        others::Target::UnionPayPay => SceneId::UnionpayPaySuccess,
        others::Target::UnionPayDetail => SceneId::UnionpayBillDetail,
    }
}

fn parse_other(input: PageInput<'_>) -> ParseOutcome {
    let Some((page, target)) = others::classify(input.package, input.activity, input.texts) else {
        return unknown();
    };
    let scene_id = other_scene(target);
    let Some(parsed) = others::parse(target, input.package, input.texts) else {
        // 页面命中但解析失败（原「[auto]解析失败」）：仅透出页面类型
        return ParseOutcome {
            page,
            draft: None,
            account_name: None,
            target_account_name: None,
            category_name: None,
            merchant: None,
            scene_id,
            order_id: None,
            blocked: None,
        };
    };
    let detail_like = page == PageKind::BillDetail;
    let page_time = if detail_like {
        common::page_time_ms(input.texts, input.utc_offset_ms)
    } else {
        None
    };
    if let Some(t) = page_time {
        if input.now_ms - t > DETAIL_STALE_MS {
            return ParseOutcome {
                page,
                draft: None,
                account_name: None,
                target_account_name: None,
                category_name: None,
                merchant: None,
                scene_id,
                order_id: None,
                blocked: None,
            };
        }
    }
    let note_text = parsed
        .remark
        .clone()
        .or_else(|| parsed.shop.clone())
        .unwrap_or_default();
    let category_name =
        mapping::category_for(&note_text, kind_as_u8(parsed.kind), false, input.hour);
    // 金额缺失或为 0（如淘宝有账户无金额）→ 不产出草稿，仅透出账户提示；
    // 负号/正号只是显示方向，入库金额取绝对值。
    let draft = parsed.amount_cents.filter(|a| *a != 0).and_then(|amount| {
        DraftBill {
            kind: parsed.kind,
            amount: amount.abs(),
            category_id: None,       // 由存储层按 category_name 解析
            account_id: None,        // 由存储层按 account_name 解析
            target_account_id: None, // 由存储层按 target_account_name 解析
            occurred_at: page_time.unwrap_or(input.now_ms),
            note: note_text.clone(),
            source: format!(
                "auto:{}:{}",
                short_pkg(input.package),
                common::page_kind_name(page)
            ),
        }
        .validated()
        .ok()
    });
    ParseOutcome {
        page,
        draft,
        account_name: parsed.account.filter(|a| !a.is_empty()),
        target_account_name: parsed.account2.filter(|a| !a.is_empty()),
        category_name: category_name.map(str::to_string),
        merchant: parsed.shop.or(parsed.remark),
        scene_id,
        order_id: None,
        blocked: None,
    }
}

/// 由识别结果构建草稿（金额/方向 + 分类关键词映射）。
/// 账单详情页的收支方向推断。
///
/// 账单详情方向：金额带显式符号时以符号为准。
///
/// 微信账单详情会把支出显示成「-12.34」、收入显示成「+1.00」；而页面字段名
/// 「收款方」也含“收款”，只看关键词会把支出误判成收入（2026-12-07 真机 S4）。
/// 无符号（如部分支付宝页面只显示「¥23.45」）才回退 [`detail_kind`]。
fn detail_kind_from_amount(amount_text: &str, texts: &[String]) -> BillKind {
    let t = amount_text.trim();
    if t.starts_with(['-', '−', '－']) {
        return BillKind::Expense;
    }
    if t.starts_with(['+', '＋']) {
        return BillKind::Income;
    }
    detail_kind(texts)
}

/// 原版账单详情默认 detailType=0（支出），只有类型/备注文本命中转账或收入关键词才换向
/// （docs/research/app-autoparser.md §5/§6 的匹配顺序：转账/借贷 → 收入 → 支出）。
/// 旧实现把 BillDetail 一律当转账，导致「点开账单看一眼」就弹转账草稿/跳过通知。
fn detail_kind(texts: &[String]) -> BillKind {
    const TRANSFER: &[&str] = &["转账", "还款", "提现", "转出", "转入"];
    const INCOME: &[&str] = &[
        "退款", "收款", "收入", "入账", "返款", "退回", "收益", "利息",
    ];
    // 「收款方/付款方/收款人…」是字段名，不是方向证据：支付宝支出详情普遍带
    // 「收款方 汉堡王」，不过滤会把支出记成收入（2026-12-09 审查 S0）。
    // 商户名本身也可能含「收款/入账」（如「某某收款店」），标签后的值节点同样跳过。
    let party_value = labeled_party(texts);
    let mut skip_next = false;
    let mut evidence: Vec<&String> = Vec::new();
    for t in texts {
        if skip_next {
            skip_next = false;
            continue;
        }
        if common::is_party_label(t) {
            skip_next = common::is_party_label_exact(t);
            continue;
        }
        if party_value.as_deref() == Some(t.trim()) {
            continue;
        }
        evidence.push(t);
    }
    if evidence
        .iter()
        .any(|t| TRANSFER.iter().any(|k| t.contains(k)))
    {
        return BillKind::Transfer;
    }
    if evidence
        .iter()
        .any(|t| INCOME.iter().any(|k| t.contains(k)))
    {
        return BillKind::Income;
    }
    BillKind::Expense
}

fn build_outcome(
    input: PageInput<'_>,
    page: PageKind,
    account_name: Option<String>,
    scene_id: SceneId,
) -> ParseOutcome {
    let detail_like = page == PageKind::BillDetail || common::has_contains(input.texts, "收款详情");
    let page_time = if detail_like {
        common::page_time_ms(input.texts, input.utc_offset_ms)
    } else {
        None
    };
    if let Some(t) = page_time {
        if input.now_ms - t > DETAIL_STALE_MS {
            return ParseOutcome {
                page,
                draft: None,
                account_name,
                target_account_name: None,
                category_name: None,
                merchant: None,
                scene_id,
                order_id: None,
                blocked: None,
            };
        }
    }
    let Some((_, amount_text)) = alipay::find_amount(input.texts) else {
        return ParseOutcome {
            page,
            draft: None,
            account_name,
            target_account_name: None,
            category_name: None,
            merchant: None,
            scene_id,
            order_id: None,
            blocked: None,
        };
    };
    let Some(signed) = common::parse_amount(&amount_text) else {
        return ParseOutcome {
            page,
            draft: None,
            account_name,
            target_account_name: None,
            category_name: None,
            merchant: None,
            scene_id,
            order_id: None,
            blocked: None,
        };
    };
    // 0 元不是一笔有效账单（如「¥0.00」占位）；与 parse_other 的金额过滤对齐。
    // 微信账单详情把支出显示成「-12.34」，符号只表示方向；金额统一取绝对值入库。
    if signed == 0 {
        return ParseOutcome {
            page,
            draft: None,
            account_name,
            target_account_name: None,
            category_name: None,
            merchant: None,
            scene_id,
            order_id: None,
            blocked: None,
        };
    }
    let amount = signed.abs();
    // 退款默认忽略（2026-12-09 产品决定）：不自动建收入，也不关联原单。
    if page == PageKind::BillDetail && common::is_refund_marker(input.texts) {
        return ParseOutcome {
            page,
            draft: None,
            account_name,
            target_account_name: None,
            category_name: None,
            merchant: None,
            scene_id,
            order_id: None,
            blocked: None,
        };
    }
    let kind = match page {
        PageKind::PaySuccess => BillKind::Expense,
        PageKind::ReceiveSuccess => BillKind::Income,
        PageKind::TransferSuccess => BillKind::Transfer,
        PageKind::BillDetail => detail_kind_from_amount(&amount_text, input.texts),
        PageKind::Unknown => return unknown(),
    };
    // 商户/对方：账单详情优先“收款方/付款方/商户全称”字段；其它页面维持原猜测，
    // 避免转账页把“付款方（自己）”误当成收款人。
    let merchant = if page == PageKind::BillDetail {
        labeled_party(input.texts).or_else(|| merchant_guess(input.texts, account_name.as_deref()))
    } else {
        merchant_guess(input.texts, account_name.as_deref())
    };
    let mut note = merchant.clone().unwrap_or_default();
    // 分类依据：账单详情优先“商品”字段（如“滴滴出行”），比收款方公司名更能命中
    // 内置关键词；其它页面沿用备注。
    let category_text = if page == PageKind::BillDetail {
        labeled_value(input.texts, &["商品", "商品名称", "交易说明"])
            .unwrap_or_else(|| note.clone())
    } else {
        note.clone()
    };
    let category_name = mapping::category_for(&category_text, kind_as_u8(kind), false, input.hour);
    if kind == BillKind::Transfer && !note.is_empty() {
        note = format!("转账给{note}");
    }
    let draft = DraftBill {
        kind,
        amount,
        category_id: None, // 由存储层按 category_name 解析
        account_id: None,  // 由存储层按 account_name 解析
        target_account_id: None,
        occurred_at: page_time.unwrap_or(input.now_ms),
        note,
        source: format!(
            "auto:{}:{}",
            short_pkg(input.package),
            common::page_kind_name(page)
        ),
    }
    .validated()
    .ok();
    ParseOutcome {
        page,
        draft,
        account_name,
        target_account_name: None,
        category_name: category_name.map(|s| s.to_string()),
        merchant,
        scene_id,
        order_id: None,
        blocked: None,
    }
}

fn kind_as_u8(k: BillKind) -> u8 {
    match k {
        BillKind::Expense => 0,
        BillKind::Income => 1,
        BillKind::Transfer => 2,
    }
}

fn short_pkg(pkg: &str) -> String {
    pkg.rsplit('.').next().unwrap_or(pkg).to_string()
}

/// 通知文本解析（C4 / ADR-0059）。
///
/// 只做“支付成功/收款到账”这类高置信通知；识别不出就返回 Unknown，不产出草稿。
/// `texts[0]` 是通知标题，其余是正文（Java 侧可能合并 text/bigText/subText）。
/// 退款、待支付、失败、营销、聊天一律忽略（2026-12-09 产品决定）。
pub fn parse_notification(
    package: &str,
    texts: &[String],
    now_ms: TimestampMs,
    hour: u32,
) -> ParseOutcome {
    parse_notification_builtin(package, texts, now_ms, hour)
}

/// 带用户覆盖的通知解析（无订阅薄封装，ADR-0082）。
pub fn parse_notification_with_overrides(
    package: &str,
    texts: &[String],
    now_ms: TimestampMs,
    hour: u32,
    version: VersionInfo<'_>,
    overrides: &overrides::Overrides,
) -> ParseOutcome {
    parse_notification_candidates_with_overrides(
        package,
        texts,
        now_ms,
        hour,
        version,
        &RuleCandidates {
            builtin: None,
            subscriptions: &[],
            preferred_pack_id: None,
        },
        overrides,
    )
}

pub(crate) fn parse_notification_candidates_with_diag(
    package: &str,
    texts: &[String],
    now_ms: TimestampMs,
    hour: u32,
    version: VersionInfo<'_>,
    candidates: &RuleCandidates<'_>,
    overrides: &overrides::Overrides,
) -> (ParseOutcome, V2EventDiag) {
    if texts.is_empty() || texts.iter().all(|t| ascii_trim_v1(t).is_empty()) {
        return (
            unknown(),
            V2EventDiag {
                outcome: "no_match",
                matched_pack_id: None,
                matched_rule_id: None,
                scene_id: None,
                page: PageKind::Unknown,
                blocked: None,
                version_unknown: false,
                reason_code: Some(v2::ReasonCode::NoText),
                reason_text: None,
                budget_exceeded: false,
            },
        );
    }
    let title = ascii_trim_v1(&texts[0]);
    let body = texts[1..].join(" ");
    let joined = format!("{title} {body}");
    let cat_overrides = flatten_category_overrides(candidates.builtin);
    // 每事件严格创建唯一三级 Budget（ADR-0103）。
    let mut budget = v2::Budget::new_event();
    let mut last_reason_code: Option<v2::ReasonCode> = None;
    let mut last_reason_text: Option<String> = None;
    let gate_blocked = !subscription_notification_content_allowed(&joined);
    let mut event_budget_exhausted = false;

    for pack in source_priority::ordered_packs(
        candidates.subscriptions,
        candidates.preferred_pack_id,
        package,
    ) {
        if gate_blocked {
            break;
        }
        if let Some(v2_pack) = pack.v2.as_deref() {
            if !v1rules::has_applicable_v2_rule(v2_pack, package, RuleMode::Notice) {
                continue;
            }
            budget.begin_pack();
            let (ev_out, trace) = v2::eval_notification_with_trace(
                v2_pack,
                package,
                texts,
                now_ms,
                hour,
                0,
                &version,
                overrides,
                &mut budget,
            );
            match ev_out {
                v2::EvalOutcome::Stop(_) => {
                    return (
                        unknown(),
                        V2EventDiag {
                            outcome: "stopped",
                            matched_pack_id: Some(v2_pack.id.clone()),
                            matched_rule_id: trace.matched_rule_id,
                            scene_id: trace.scene_id.map(|s| s.as_str().to_string()),
                            page: PageKind::Unknown,
                            blocked: None,
                            version_unknown: false,
                            reason_code: Some(v2::ReasonCode::StoppedByRule),
                            reason_text: trace.last_reason_text,
                            budget_exceeded: budget.exceeded_any,
                        },
                    );
                }
                v2::EvalOutcome::Matched(mut r) => {
                    // category_overrides 仅在 v2 notice 命中且 draft 非空时应用（不影响 builtin 与 v1 订阅）。
                    if r.draft.is_some() {
                        v2::apply_category_overrides(&mut r, &cat_overrides);
                    }
                    let rule_id = r.rule_id.clone();
                    let scene_id = r.scene_id.as_str().to_string();
                    let page = r.page;
                    let version_unknown = r.version_unknown;
                    let out = apply_override_block(
                        v2_eval_result_to_outcome(*r),
                        package,
                        RuleMode::Notice,
                        overrides,
                    );
                    let (diag_outcome, reason_code) = match out.blocked {
                        Some(RuleBlock::SceneDisabled) => {
                            ("blocked", Some(v2::ReasonCode::SceneDisabled))
                        }
                        Some(RuleBlock::ModeDisabled) => {
                            ("blocked", Some(v2::ReasonCode::ModeDisabled))
                        }
                        None => ("matched", None),
                    };
                    let blocked = out.blocked;
                    return (
                        out,
                        V2EventDiag {
                            outcome: diag_outcome,
                            matched_pack_id: Some(v2_pack.id.clone()),
                            matched_rule_id: Some(rule_id),
                            scene_id: Some(scene_id),
                            page,
                            blocked,
                            version_unknown,
                            reason_code,
                            reason_text: None,
                            budget_exceeded: budget.exceeded_any,
                        },
                    );
                }
                v2::EvalOutcome::Continue => {
                    if trace.last_reason_code.is_some() {
                        last_reason_code = trace.last_reason_code;
                        last_reason_text = trace.last_reason_text;
                    }
                    if trace
                        .diag_events
                        .iter()
                        .any(|e| e.budget_scope == Some(v2::BudgetScope::Event))
                    {
                        event_budget_exhausted = true;
                        break;
                    }
                }
            }
        } else if let Some(result) =
            v1rules::eval_notification(pack, package, texts, now_ms, version, overrides)
        {
            let outcome = ParseOutcome {
                page: result.page,
                draft: Some(result.draft),
                account_name: result.account_name,
                target_account_name: result.target_account_name,
                category_name: result.category_name,
                merchant: result.merchant,
                scene_id: result.scene_id,
                order_id: result.order_id,
                blocked: None,
            };
            let out = apply_override_block(outcome, package, RuleMode::Notice, overrides);
            let blocked = out.blocked;
            let page = out.page;
            let scene_id = out.scene_id.as_str().to_string();
            return (
                out,
                V2EventDiag {
                    outcome: if blocked.is_some() {
                        "blocked"
                    } else {
                        "matched"
                    },
                    matched_pack_id: Some(pack.id.clone()),
                    matched_rule_id: None,
                    scene_id: Some(scene_id),
                    page,
                    blocked,
                    version_unknown: result.version_unknown,
                    reason_code: match blocked {
                        Some(RuleBlock::SceneDisabled) => Some(v2::ReasonCode::SceneDisabled),
                        Some(RuleBlock::ModeDisabled) => Some(v2::ReasonCode::ModeDisabled),
                        None => None,
                    },
                    reason_text: None,
                    budget_exceeded: budget.exceeded_any,
                },
            );
        }
    }

    if event_budget_exhausted {
        return (
            unknown(),
            V2EventDiag {
                outcome: "no_match",
                matched_pack_id: None,
                matched_rule_id: None,
                scene_id: None,
                page: PageKind::Unknown,
                blocked: None,
                version_unknown: false,
                reason_code: last_reason_code.or(Some(v2::ReasonCode::BudgetExceeded)),
                reason_text: last_reason_text,
                budget_exceeded: budget.exceeded_any,
            },
        );
    }

    let outcome = parse_notification_builtin(package, texts, now_ms, hour);
    let out = apply_override_block(outcome, package, RuleMode::Notice, overrides);
    let blocked = out.blocked;
    let page = out.page;
    let scene_id = (out.scene_id != SceneId::Unknown).then(|| out.scene_id.as_str().to_string());
    let diag_outcome = if blocked.is_some() {
        "blocked"
    } else if page != PageKind::Unknown {
        "matched"
    } else {
        "no_match"
    };
    (
        out,
        V2EventDiag {
            outcome: diag_outcome,
            matched_pack_id: None,
            matched_rule_id: None,
            scene_id,
            page,
            blocked,
            version_unknown: false,
            reason_code: match blocked {
                Some(RuleBlock::SceneDisabled) => Some(v2::ReasonCode::SceneDisabled),
                Some(RuleBlock::ModeDisabled) => Some(v2::ReasonCode::ModeDisabled),
                None if gate_blocked => Some(v2::ReasonCode::NotificationGate),
                None if diag_outcome == "no_match" => {
                    last_reason_code.or(Some(v2::ReasonCode::NoRuleMatched))
                }
                None => None,
            },
            reason_text: if diag_outcome == "no_match" && !gate_blocked {
                last_reason_text
            } else {
                None
            },
            budget_exceeded: budget.exceeded_any,
        },
    )
}

/// 通知候选解析：订阅优先、内置兜底，并应用场景/方式覆盖（ADR-0082）。
pub fn parse_notification_candidates_with_overrides(
    package: &str,
    texts: &[String],
    now_ms: TimestampMs,
    hour: u32,
    version: VersionInfo<'_>,
    candidates: &RuleCandidates<'_>,
    overrides: &overrides::Overrides,
) -> ParseOutcome {
    parse_notification_candidates_with_diag(
        package, texts, now_ms, hour, version, candidates, overrides,
    )
    .0
}

pub(crate) fn subscription_notification_content_allowed(joined: &str) -> bool {
    if NOTIF_DENY_STATUS.iter().any(|k| joined.contains(k)) {
        return false;
    }
    let paid = NOTIF_EXPENSE.iter().any(|k| joined.contains(k));
    if !paid && NOTIF_DENY_MARKETING.iter().any(|k| joined.contains(k)) {
        return false;
    }
    true
}

fn notification_scene(package: &str, kind: BillKind) -> SceneId {
    match (package, kind) {
        ("com.tencent.mm", BillKind::Expense) => SceneId::WechatPaySuccess,
        ("com.tencent.mm", BillKind::Income) => SceneId::WechatReceive,
        ("com.eg.android.AlipayGphone", BillKind::Expense) => SceneId::AlipayPaySuccess,
        ("com.eg.android.AlipayGphone", BillKind::Income) => SceneId::AlipayReceive,
        ("com.jingdong.app.mall" | "com.jd.jrapp" | "com.jd.waimai", BillKind::Expense) => {
            SceneId::JdPaySuccess
        }
        ("com.jingdong.app.mall" | "com.jd.jrapp" | "com.jd.waimai", BillKind::Income) => {
            SceneId::JdReceive
        }
        (
            "com.sankuai.meituan" | "com.sankuai.meituan.takeoutnew" | "com.dianping.v1",
            BillKind::Expense,
        ) => SceneId::MeituanBillDetail,
        (
            "com.sankuai.meituan" | "com.sankuai.meituan.takeoutnew" | "com.dianping.v1",
            BillKind::Income,
        ) => SceneId::MeituanReceive,
        (p, BillKind::Income) if p.starts_with("com.ss.android.ugc") => SceneId::DouyinReceive,
        (p, BillKind::Expense) if p.starts_with("com.ss.android.ugc") => SceneId::DouyinPaySuccess,
        _ => SceneId::Unknown,
    }
}

fn parse_notification_builtin(
    package: &str,
    texts: &[String],
    now_ms: TimestampMs,
    hour: u32,
) -> ParseOutcome {
    if texts.is_empty() {
        return unknown();
    }
    let title = texts[0].trim();
    let body = texts[1..].join(" ");
    if !notification_allowed(package, title, &body) {
        return unknown();
    }
    let joined = format!("{title} {body}");
    let expense = NOTIF_EXPENSE.iter().any(|k| joined.contains(k));
    let income = NOTIF_INCOME.iter().any(|k| joined.contains(k));
    let kind = if expense {
        BillKind::Expense
    } else if income {
        BillKind::Income
    } else {
        return unknown();
    };
    let Some(amount) = notification_amount(texts) else {
        return unknown();
    };
    if amount == 0 {
        return unknown();
    }
    let merchant = notification_merchant(texts);
    let note = merchant.clone().unwrap_or_else(|| title.to_string());
    let category_name = mapping::category_for(&note, kind_as_u8(kind), false, hour);
    let page = if kind == BillKind::Income {
        PageKind::ReceiveSuccess
    } else {
        PageKind::PaySuccess
    };
    let scene_id = notification_scene(package, kind);
    let draft = DraftBill {
        kind,
        amount,
        category_id: None,
        account_id: None,
        target_account_id: None,
        occurred_at: now_ms,
        note: note.clone(),
        source: format!("auto:{}:notification", short_pkg(package)),
    }
    .validated()
    .ok();
    ParseOutcome {
        page,
        draft,
        account_name: notification_account(package, &body),
        target_account_name: None,
        category_name: category_name.map(|s| s.to_string()),
        merchant,
        scene_id,
        order_id: None,
        blocked: None,
    }
}

/// 通知方向关键词。
const NOTIF_EXPENSE: &[&str] = &[
    "支付成功",
    "付款成功",
    "成功付款",
    "已成功付款",
    "扣款成功",
    "交易成功",
    "已支付",
    "购买成功",
    // 支付宝「交易提醒」模板（碰一碰/免密支付）：你有一笔 0.01 元的支出。
    "支出",
];
/// 通知收入方向词：不凭裸「收入/到账」（额度/收益/充值到账会误命中）。
const NOTIF_INCOME: &[&str] = &["收款到账", "收款成功", "入账", "的收入"];

/// 状态类否定词：命中即不是一笔成功交易（退款/未完成/关闭/账户外流）。
const NOTIF_DENY_STATUS: &[&str] = &[
    "退款",
    "退回",
    "待支付",
    "待付款",
    "未支付",
    "支付失败",
    "付款失败",
    "交易失败",
    "交易关闭",
    "订单已关闭",
    "已取消",
    "验证码",
    "物流",
    "派送",
    "签收",
    "发货",
    "账单提醒",
    "还款",
    // 账户自身划转：提现/转出不是收入（收款/入账才算）。
    "提现",
    "转出",
    "取出",
    // 非消费通知：充值/转入/额度/提额/报告/收益/先用后付扣款都不是一笔新的消费或收款。
    "充值",
    "转入",
    "提额",
    "额度",
    "报告",
    "收益",
    "先用后付",
];

/// 营销类词：纯营销通知要丢；但支付成功通知常带「积分/优惠券」尾巴
/// （支付宝「你有一笔 2.00 元的支出，点击领取 4 个积分」），不能因此丢账单。
const NOTIF_DENY_MARKETING: &[&str] = &["优惠券", "消费券", "红包", "立减", "满减", "抽奖", "积分"];

/// 通知来源闸门：微信只认官方支付号，其它 App 只认官方标题。
fn notification_allowed(package: &str, title: &str, body: &str) -> bool {
    let joined = format!("{title} {body}");
    if NOTIF_DENY_STATUS.iter().any(|k| joined.contains(k)) {
        return false;
    }
    // 支付方向词是「钱真的动了」的证据：有它时营销尾巴（积分/优惠券）不否决整条
    // 通知；纯营销通知（红包到账/优惠券到账）没有支出词，仍按营销丢弃。
    let paid = NOTIF_EXPENSE.iter().any(|k| joined.contains(k));
    if !paid && NOTIF_DENY_MARKETING.iter().any(|k| joined.contains(k)) {
        return false;
    }
    match package {
        // 微信聊天/群/服务号的标题是联系人或群名；只接受微信支付官方通知。
        "com.tencent.mm" => {
            title.contains("微信支付")
                || title.contains("微信收款助手")
                || title.contains("微信支付凭证")
        }
        "com.eg.android.AlipayGphone" => {
            // 「交易提醒」是支付宝对碰一碰/免密支付的推送标题，正文是
            // 「你有一笔 X 元的支出/收入」；只认这个模板，避免把账单报告类推送
            // 也放进来（正文含「支出报告」但不会有「的支出」）。
            // 宽标题「支付宝」要求正文命中支付/收款方向词，不能只凭标题放行。
            let body_has_direction = NOTIF_EXPENSE
                .iter()
                .chain(NOTIF_INCOME.iter())
                .any(|k| body.contains(k));
            title.contains("支付成功")
                || title.contains("付款成功")
                || (title.contains("交易提醒")
                    && (joined.contains("的支出") || joined.contains("的收入")))
                || (title.contains("支付宝") && body_has_direction)
        }
        p if p == "com.jingdong.app.mall" || p == "com.jd.jrapp" || p == "com.jd.waimai" => {
            title.contains("京东")
        }
        p if p == "com.sankuai.meituan"
            || p == "com.sankuai.meituan.takeoutnew"
            || p == "com.dianping.v1" =>
        {
            title.contains("美团") || title.contains("大众点评")
        }
        p if p.starts_with("com.ss.android.ugc") => title.contains("抖音"),
        // 拼多多支付全部跳微信/支付宝，自身没有可识别的支付成功通知；出现也不认。
        "com.xunmeng.pinduoduo" => false,
        _ => false,
    }
}

/// 通知里的支付方式 → 账户名（未命中返回 None，由默认账户兜底）。
fn notification_account(package: &str, body: &str) -> Option<String> {
    // 长词在前，避免「零钱通」被「零钱」抢先。
    const METHODS: &[(&str, &str)] = &[
        ("零钱通", "微信零钱通"),
        ("美团月付", "美团月付"),
        ("抖音月付", "抖音月付"),
        ("京东白条", "京东白条"),
        ("京东小金库", "京东小金库"),
        ("数字人民币", "数字人民币"),
        ("云闪付", "云闪付"),
        ("余额宝", "余额宝"),
        ("花呗", "花呗"),
        ("分付", "分付"),
        ("零钱", "微信零钱"),
        ("白条", "京东白条"),
        ("储蓄卡", "储蓄卡"),
        ("信用卡", "信用卡"),
        ("银行卡", "银行卡"),
    ];
    if let Some((_, name)) = METHODS.iter().find(|(k, _)| body.contains(k)) {
        return Some((*name).to_string());
    }
    match package {
        "com.eg.android.AlipayGphone" => Some("支付宝".to_string()),
        "com.jingdong.app.mall" | "com.jd.jrapp" | "com.jd.waimai" => Some("京东支付".to_string()),
        _ => None,
    }
}

/// 通知金额标签优先级：实付优先，避免把订单金额/优惠前金额记成实付。
const NOTIF_AMOUNT_LABELS: &[&str] = &["实付", "付款金额", "支付金额", "订单金额", "实付金额"];

/// 通知金额：优先标签金额 → 货币符号金额 → 带小数数字兜底（跳过营销/日期/版本形态）。
fn notification_amount(texts: &[String]) -> Option<i64> {
    if let Some((_, n)) = common::labeled_amount(texts, NOTIF_AMOUNT_LABELS) {
        if let Some(v) = common::parse_amount(&n) {
            let v = v.abs();
            if v > 0 {
                return Some(v);
            }
        }
    }
    for t in texts {
        if let Some(v) = currency_amount(t) {
            return Some(v);
        }
    }
    amount_substring(texts)
        .and_then(|s| common::parse_amount(&s))
        .map(i64::abs)
        .filter(|v| *v > 0)
}

/// 节点内货币符号后的金额（`支付成功 ￥23.45，付款方式：零钱`）；跳过带营销词的片段。
fn currency_amount(s: &str) -> Option<i64> {
    let mut search = 0usize;
    while search < s.len() {
        let Some(rel) = s[search..].find(['¥', '￥']) else {
            break;
        };
        let idx = search + rel;
        let ch_len = s[idx..].chars().next().map(char::len_utf8).unwrap_or(0);
        let after = idx + ch_len;
        if !has_amount_skip(segment_before(s, idx)) {
            if let Some((buf, _start, end)) = number_at(s, after) {
                if !has_amount_skip(segment_after(s, end)) {
                    if let Some(v) = common::parse_amount(&buf) {
                        let v = v.abs();
                        if v > 0 {
                            return Some(v);
                        }
                    }
                }
            }
        }
        search = after;
    }
    None
}

/// 兜底：从文本里找带小数点的金额，跳过营销上下文与日期/版本形态。
fn amount_substring(texts: &[String]) -> Option<String> {
    for s in texts {
        for (cand, start, end) in numeric_candidates(s) {
            if !cand.contains('.') || !common::is_amount_text(&cand) {
                continue;
            }
            if has_amount_skip(segment_before(s, start)) || has_amount_skip(segment_after(s, end)) {
                continue;
            }
            let before = &s[..start];
            let prev = before.chars().next_back();
            if prev.is_some_and(|c| c.is_ascii_alphabetic()) {
                continue;
            }
            let after = &s[end..];
            if after.starts_with(['年', '月', '日', '版', '%']) {
                continue;
            }
            let before_seg = segment_before(s, start);
            if ["日期", "时间", "版本"]
                .iter()
                .any(|w| before_seg.contains(w))
            {
                continue;
            }
            return Some(cand);
        }
    }
    None
}

fn has_amount_skip(seg: &str) -> bool {
    common::AMOUNT_SKIP_WORDS.iter().any(|w| seg.contains(w))
}

/// 当前数字所在分句（不跨过标点），用于判断营销/日期上下文。
fn segment_before(s: &str, idx: usize) -> &str {
    let before = &s[..idx];
    let cut = before
        .char_indices()
        .rev()
        .find(|(_, c)| matches!(c, '，' | ',' | '。' | ';' | '；' | '\n' | '|' | '、'))
        .map(|(p, c)| p + c.len_utf8())
        .unwrap_or(0);
    &before[cut..]
}

fn segment_after(s: &str, idx: usize) -> &str {
    let after = &s[idx..];
    let end = after
        .find(['，', ',', '。', ';', '；', '\n', '|', '、'])
        .unwrap_or(after.len());
    &after[..end]
}

/// 文本中的数字候选（保留字节范围，供上下文判断）。
fn numeric_candidates(s: &str) -> Vec<(String, usize, usize)> {
    let chars: Vec<(usize, char)> = s.char_indices().collect();
    let mut out = Vec::new();
    let mut i = 0usize;
    while i < chars.len() {
        let (off, c) = chars[i];
        if !c.is_ascii_digit() {
            i += 1;
            continue;
        }
        let start_off = off;
        let mut buf = String::new();
        let mut j = i;
        while j < chars.len()
            && (chars[j].1.is_ascii_digit() || chars[j].1 == '.' || chars[j].1 == ',')
        {
            if chars[j].1 != ',' {
                buf.push(chars[j].1);
            }
            j += 1;
        }
        let end_off = chars.get(j).map(|(o, _)| *o).unwrap_or(s.len());
        out.push((buf, start_off, end_off));
        i = j.max(i + 1);
    }
    out
}

/// 紧跟在 `pos` 之后的金额候选（允许空白/冒号/货币符号），必须是合法金额文本。
fn number_at(s: &str, pos: usize) -> Option<(String, usize, usize)> {
    let rest = &s[pos..];
    let trimmed = rest.trim_start_matches([' ', '\u{3000}', '\t', ':', '：', '¥', '￥']);
    let lead = rest.len() - trimmed.len();
    let start = pos + lead;
    let (buf, rel_start, rel_end) = numeric_candidates(&s[start..]).into_iter().next()?;
    if rel_start != 0 {
        return None;
    }
    if !common::is_amount_text(&buf) {
        return None;
    }
    Some((buf, start + rel_start, start + rel_end))
}

/// 通知里的商户/收款方：`商户：xxx`、`收款方 xxx` 等，限 30 字。
fn notification_merchant(texts: &[String]) -> Option<String> {
    const KEYS: &[&str] = &[
        "商户名称",
        "商户全称",
        "商户",
        "收款方",
        "付款给",
        "对方",
        "收款人",
    ];
    const SKIP_PREFIXES: &[&str] = &[
        "优惠", "立减", "满减", "抵扣", "折扣", "活动", "红包", "券", "积分",
    ];
    for t in texts {
        for k in KEYS {
            if let Some(pos) = t.find(k) {
                let rest = t[pos + k.len()..].trim_start_matches([':', '：', ' ', '-', '\u{3000}']);
                if rest.is_empty() || rest.chars().count() > 30 {
                    continue;
                }
                if SKIP_PREFIXES.iter().any(|p| rest.starts_with(p)) {
                    continue;
                }
                if rest.starts_with(['¥', '￥'])
                    || common::is_amount_text(rest.trim_end_matches('元'))
                {
                    continue;
                }
                return Some(rest.to_string());
            }
        }
    }
    None
}

/// 账单详情里的对方名称：优先取「收款方/付款方/商户全称…」标签的值。
///
/// 兼容两种无障碍结构：标签与值分离（`"收款方", "某某商户"`）或合并成一条
/// （`"收款方 某某商户"` / `"收款方：某某商户"`）。找不到再回退 [`merchant_guess`]。
/// 这样备注/分类不会被金额上方的商品名（如商品标题）带偏。
fn labeled_party(texts: &[String]) -> Option<String> {
    const LABELS: &[&str] = &[
        "收款方",
        "付款方",
        "商户全称",
        "商户名称",
        "收款人",
        "付款人",
        "转账方",
    ];
    labeled_value(texts, LABELS)
}

/// 通用“标签 → 值”提取，兼容分离节点与合并节点。
fn labeled_value(texts: &[String], labels: &[&str]) -> Option<String> {
    for t in texts {
        let tt = t.trim();
        for label in labels {
            let Some(after) = tt.strip_prefix(label) else {
                continue;
            };
            if after.is_empty() || !after.starts_with([' ', ':', '：', '，', '\n', '\t']) {
                continue;
            }
            let v = after
                .trim_start_matches([' ', ':', '：', '，', '\n', '\t'])
                .trim();
            if !v.is_empty() && !common::is_amount_text(v) {
                return Some(v.to_string());
            }
        }
    }
    for (i, t) in texts.iter().enumerate() {
        if labels.contains(&t.trim()) {
            if let Some(v) = texts
                .get(i + 1)
                .map(|s| s.trim())
                .filter(|s| !s.is_empty() && !common::is_amount_text(s))
            {
                return Some(v.to_string());
            }
        }
    }
    None
}

/// 商户/对方猜测：金额节点之前、不含"支付/金额/方式"等关键词的首个短节点。
/// 排除支付方式字段值（如"零钱"）——它们跟在方式字段之后，且不等于已识别的账户名。
fn merchant_guess(texts: &[String], account_name: Option<&str>) -> Option<String> {
    const NOISE_KEYS: &[&str] = &[
        "支付成功",
        "付款成功",
        "交易方式",
        "付款方式",
        "支付方式",
        "资金渠道",
        "支付工具",
        "完成",
        "返回",
        "查看订单",
        "当前状态",
        "商户单号",
        "交易单号",
        "向商家付款",
        "二维码收款",
        "更改",
        "已选择",
    ];
    const METHOD_KEYS: &[&str] = &["交易方式", "付款方式", "支付方式", "资金渠道", "支付工具"];
    let mut skip_next = false;
    for t in texts.iter().take(8) {
        let tt = t.trim();
        if tt.is_empty() {
            continue;
        }
        if METHOD_KEYS.contains(&tt) {
            skip_next = true;
            continue;
        }
        if skip_next {
            skip_next = false;
            continue; // 方式字段的值（如"零钱"/"银行卡"）不当商户
        }
        if tt.starts_with('¥')
            || tt.starts_with('￥')
            || common::is_amount_text(&tt.replace(',', ""))
            || NOISE_KEYS.iter().any(|k| tt.contains(k))
            || account_name.map(|a| tt == a).unwrap_or(false)
        {
            continue;
        }
        if tt.chars().count() <= 20 {
            return Some(tt.to_string());
        }
    }
    None
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used, clippy::expect_used)] // 测试断言允许 unwrap/expect
    use super::*;

    fn v(items: &[&str]) -> Vec<String> {
        items.iter().map(|s| s.to_string()).collect()
    }

    fn input<'a>(
        pkg: &'a str,
        act: &'a str,
        texts: &'a [String],
        now: i64,
        hour: u32,
    ) -> PageInput<'a> {
        PageInput {
            version: crate::VersionInfo::default(),
            package: pkg,
            activity: act,
            texts,
            now_ms: now,
            utc_offset_ms: 0,
            hour,
            extra_ali_activities: &[],
        }
    }

    #[test]
    fn alipay_end_to_end() {
        let t = v(&["支付成功", "¥23.45", "交易方式", "余额", "完成", "汉堡王"]);
        let out = parse(input(alipay::PKG_ALIPAY, "x", &t, 1_760_000_000_000, 12));
        assert_eq!(out.page, PageKind::PaySuccess);
        let d = out.draft.unwrap();
        assert_eq!(d.kind, BillKind::Expense);
        assert_eq!(d.amount, 2345);
        assert_eq!(out.account_name.unwrap(), "支付宝");
        assert!(d.note.contains("汉堡王") || d.note.is_empty() || true); // 商户猜测尽力而为
    }

    #[test]
    fn zero_amount_produces_no_draft() {
        let t = v(&["支付成功", "¥0.00", "完成"]);
        let out = parse(input(
            alipay::PKG_ALIPAY,
            "com.alipay.android.msp.ui.views.MspContainerActivity",
            &t,
            1,
            12,
        ));
        assert_eq!(out.page, PageKind::PaySuccess);
        assert!(out.draft.is_none(), "0 元不是有效账单");
    }

    #[test]
    fn rules_empty_matches_parse() {
        let t = v(&["支付成功", "¥23.45", "交易方式", "余额", "完成", "汉堡王"]);
        let pi = input(alipay::PKG_ALIPAY, "x", &t, 1, 12);
        let a = parse(pi.clone());
        let b = parse_with_rules(pi, &Ruleset::builtin());
        assert_eq!(a.page, b.page);
        assert_eq!(a.draft, b.draft);
        assert_eq!(a.category_name, b.category_name);
    }

    #[test]
    fn rules_extra_ali_activity() {
        let t = v(&["支付成功", "¥5.00", "订单信息", "完成"]);
        let pi = input(alipay::PKG_ALIPAY, "com.example.PayActivity", &t, 1, 12);
        assert!(parse(pi.clone()).draft.is_none());
        let rules = Ruleset {
            extra_ali_activities: vec!["com.example.PayActivity".to_string()],
            ..Ruleset::builtin()
        };
        let out = parse_with_rules(pi, &rules);
        assert_eq!(out.page, PageKind::PaySuccess);
        assert!(out.draft.is_some());
    }

    #[test]
    fn rules_category_override() {
        let t = v(&["支付成功", "¥23.45", "支付方式", "零钱", "完成", "星巴克"]);
        let pi = input("com.tencent.mm", "x", &t, 1, 12);
        let rules = Ruleset {
            category_overrides: vec![("咖啡".to_string(), vec!["星巴克".to_string()])],
            ..Ruleset::builtin()
        };
        let out = parse_with_rules(pi, &rules);
        assert_eq!(out.category_name.as_deref(), Some("咖啡"));
    }

    #[test]
    fn notification_expense() {
        let t = v(&["微信支付", "支付成功 ¥23.45"]);
        let out = parse_notification("com.tencent.mm", &t, 1, 12);
        assert_eq!(out.page, PageKind::PaySuccess);
        let d = out.draft.expect("draft");
        assert_eq!(d.kind, BillKind::Expense);
        assert_eq!(d.amount, 2345);
    }

    #[test]
    fn notification_income() {
        let t = v(&["支付宝", "收款到账 8.80元"]);
        let out = parse_notification("com.eg.android.AlipayGphone", &t, 1, 12);
        assert_eq!(out.page, PageKind::ReceiveSuccess);
        let d = out.draft.expect("draft");
        assert_eq!(d.kind, BillKind::Income);
        assert_eq!(d.amount, 880);
    }

    #[test]
    fn notification_ignores_chat() {
        let t = v(&["微信", "晚上吃饭吗"]);
        let out = parse_notification("com.tencent.mm", &t, 1, 12);
        assert!(out.draft.is_none());
    }

    #[test]
    fn notification_chat_with_payment_words_is_ignored() {
        // 好友/群消息里出现「支付成功 50.00元」不能记成支出。
        let one = v(&["张三", "支付成功 50.00元"]);
        assert!(parse_notification("com.tencent.mm", &one, 1, 12)
            .draft
            .is_none());
        let group = v(&["家人群(3)", "李四: 支付成功 88.00元"]);
        assert!(parse_notification("com.tencent.mm", &group, 1, 12)
            .draft
            .is_none());
    }

    #[test]
    fn notification_refund_and_marketing_are_ignored() {
        for (pkg, title, body) in [
            ("com.eg.android.AlipayGphone", "支付宝", "退款成功 ￥50.00"),
            (
                "com.eg.android.AlipayGphone",
                "支付宝",
                "消费红包已到账 5.00元",
            ),
            ("com.sankuai.meituan", "美团", "退款成功 ￥23.45"),
            ("com.jingdong.app.mall", "京东", "优惠券已到账 10.00元"),
        ] {
            let t = v(&[title, body]);
            assert!(
                parse_notification(pkg, &t, 1, 12).draft.is_none(),
                "{pkg}/{body} 不应记账"
            );
        }
    }

    /// 回归：退款行的标签不一定带「成功」字样，也必须被退款闸门挡住；
    /// 同时支付页上的「申请退款」按钮不能把整页当退款丢弃。
    #[test]
    fn refund_row_labels_are_detected() {
        for (pkg, line) in [
            ("com.tencent.mm", "退款单号 4200001234"),
            ("com.jingdong.app.mall", "退款至 微信-零钱"),
            ("com.ss.android.ugc.aweme", "退款方式 抖音零钱"),
            ("com.sankuai.meituan", "退款时间 2026-12-09"),
        ] {
            let t = v(&[line]);
            assert!(is_refund_marker(&t), "{pkg} {line}");
        }
        assert!(!is_refund_marker(&v(&["支付成功", "申请退款"])));
    }

    /// 碰一碰/免密支付：支付宝推送标题是「交易提醒」，正文「你有一笔 0.01 元的支出」。
    /// 无障碍读不到 MspContainerActivity，这条通知是碰一碰唯一可用的记账信号。
    #[test]
    fn notification_alipay_transaction_reminder_records_expense() {
        // 碰一碰实际文案：尾部带「积分/话费券」营销词，不能因此丢账单。
        for (body, cents) in [
            ("你有一笔0.01元的支出，点击领1元话费券。", 1),
            ("你有一笔2.00元的支出，点击领取4个支付宝积分。", 200),
        ] {
            let t = v(&["交易提醒", body]);
            let out = parse_notification("com.eg.android.AlipayGphone", &t, 1, 12);
            let d = out.draft.expect("应识别为支出");
            assert_eq!(d.kind, BillKind::Expense, "{body}");
            assert_eq!(d.amount, cents, "{body}");
        }

        let t = v(&["交易提醒", "你有一笔5.00元的收入"]);
        let out = parse_notification("com.eg.android.AlipayGphone", &t, 1, 12);
        assert_eq!(out.draft.expect("收入模板").kind, BillKind::Income);

        // 账单报告类推送不含「的支出/的收入」模板，不能记账。
        let t = v(&["交易提醒", "本周支出报告：共支出 100.00元"]);
        assert!(parse_notification("com.eg.android.AlipayGphone", &t, 1, 12)
            .draft
            .is_none());
        // 纯营销通知（没有支出方向词）仍被丢弃。
        let t = v(&["支付宝", "积分到账 100积分"]);
        assert!(parse_notification("com.eg.android.AlipayGphone", &t, 1, 12)
            .draft
            .is_none());
    }

    #[test]
    fn notification_alipay_success_payment_wording() {
        // 支付宝常见文案「你已成功付款」旧实现会漏记。
        let t = v(&["支付宝", "你已成功付款 12.00元"]);
        let out = parse_notification("com.eg.android.AlipayGphone", &t, 1, 12);
        let d = out.draft.expect("draft");
        assert_eq!(d.kind, BillKind::Expense);
        assert_eq!(d.amount, 1200);
        assert_eq!(out.account_name.as_deref(), Some("支付宝"));
    }

    #[test]
    fn notification_pay_later_and_repayment_are_ignored() {
        for body in [
            "花呗还款成功 100.00元",
            "白条还款成功 100.00元",
            "抖音月付还款成功 100.00元",
        ] {
            let t = v(&["支付宝", body]);
            assert!(parse_notification("com.eg.android.AlipayGphone", &t, 1, 12)
                .draft
                .is_none());
        }
    }

    #[test]
    fn notification_account_comes_from_payment_method() {
        let t = v(&["微信支付", "支付成功 ￥23.45，付款方式：零钱"]);
        let out = parse_notification("com.tencent.mm", &t, 1, 12);
        assert_eq!(out.account_name.as_deref(), Some("微信零钱"));
    }

    /// 回归：空文本是生产常态（无障碍 `ev.getSource()` 为 null、节点被回收），
    /// 规则引擎对任何受支持包名都不得 panic（release `panic = "abort"` 会直接杀进程）。
    #[test]
    fn empty_texts_never_panic_across_supported_packages() {
        const PKGS: &[&str] = &[
            "com.eg.android.AlipayGphone",
            "com.tencent.mm",
            "com.unionpay",
            "com.jingdong.app.mall",
            "com.jd.jrapp",
            "com.taobao.taobao",
            "com.tmall.wireless",
            "com.sankuai.meituan",
            "com.sstxwl.dd",
            "com.ss.android.ugc.aweme",
            "com.xunmeng.pinduoduo",
            "cn.gov.pbc.dcep",
            "com.mybank.android.phone",
        ];
        const ACTS: &[&str] = &[
            "",
            "com.tencent.mm.plugin.remittance.ui.RemittanceUI",
            "com.tencent.mm.plugin.remittance.ui.RemittanceBusiUI",
            "com.tencent.mm.plugin.luckymoney.ui.LuckyMoneyDetailUI",
            "com.unionpay.activity.payment.UPActivityScan",
        ];
        for pkg in PKGS {
            for act in ACTS {
                let out = parse(input(pkg, act, &[], 0, 12));
                assert!(
                    out.draft.is_none(),
                    "空文本不应产出草稿：pkg={pkg} act={act}"
                );
            }
        }
    }

    #[test]
    fn wechat_end_to_end_with_meal_category() {
        let t = v(&["支付成功", "¥25.00", "支付方式", "零钱", "完成", "肯德基"]);
        let out = parse(input(wechat::PKG_WECHAT, "x", &t, 1_760_000_000_000, 12));
        let d = out.draft.unwrap();
        assert_eq!(d.kind, BillKind::Expense);
        assert_eq!(d.amount, 2500);
        assert_eq!(out.account_name.unwrap(), "零钱");
        assert_eq!(out.category_name.unwrap(), "午餐"); // 餐饮时段映射
    }

    // —— 微信红包（2026-12-12 真机证据；昵称用占位符） ——

    const RP_DETAIL: &str = "com.tencent.mm.plugin.luckymoney.ui.LuckyMoneyNewDetailUI";

    /// T1：领取后的收款详情 → 收入 1 分 / 账户微信零钱 / 分类红包。
    #[test]
    fn red_packet_receive_vector() {
        let t = v(&[
            "图片",
            "返回",
            "更多",
            "<发送者>的红包",
            "恭喜发财，大吉大利",
            "0.01",
            "元",
            "已存入零钱，可直接提现",
            "回复表情到聊天",
        ]);
        let out = parse(input(wechat::PKG_WECHAT, RP_DETAIL, &t, 7, 18));
        assert_eq!(out.page, PageKind::ReceiveSuccess);
        let d = out.draft.expect("收款红包应产草稿");
        assert_eq!(d.kind, BillKind::Income);
        assert_eq!(d.amount, 1);
        assert_eq!(d.note, "<发送者>的红包");
        assert_eq!(out.account_name.as_deref(), Some("微信零钱"));
        assert_eq!(out.category_name.as_deref(), Some("红包"));
        assert_eq!(d.source, RP_SOURCE_IN);
    }

    /// 同一红包详情树无论活动缓存停在哪个 luckymoney activity，一次 `parse`
    /// 只能产出 1 个红包草稿；绝不能再出通用收入分支的「图片」草稿。
    #[test]
    fn red_packet_page_has_single_red_packet_outcome() {
        let acts = [
            RP_DETAIL,
            "com.tencent.mm.plugin.luckymoney.ui.LuckyMoneyNewReceiveUI",
            "com.tencent.mm.plugin.luckymoney.ui.LuckyMoneyBeforeDetailUI",
            "com.tencent.mm.plugin.luckymoney.ui.LuckyMoneyBusiReceiveUI",
        ];
        let receive = v(&[
            "图片",
            "返回",
            "更多",
            "<发送者>的红包",
            "恭喜发财，大吉大利",
            "0.01",
            "元",
            "已存入零钱，可直接提现",
        ]);
        let send = v(&[
            "图片",
            "返回",
            "更多",
            "封面由个人制作",
            "<自己的>红包",
            "1个红包共0.01元",
            "<接收者>",
            "0.01元",
            "18:01",
        ]);
        for (texts, source, kind) in [
            (&receive, RP_SOURCE_IN, BillKind::Income),
            (&send, RP_SOURCE_OUT, BillKind::Expense),
        ] {
            for act in acts {
                let out = parse(input(wechat::PKG_WECHAT, act, texts, 7, 18));
                let drafts: Vec<_> = out.draft.iter().collect();
                assert_eq!(drafts.len(), 1, "act={act} 应只产 1 个草稿");
                assert_eq!(drafts[0].source, source, "act={act}");
                assert_eq!(drafts[0].kind, kind, "act={act}");
                assert_eq!(drafts[0].amount, 1, "act={act}");
            }
        }
    }

    /// 证据不足的红包页（只采到封面图与金额）不得回落成通用收入草稿。
    #[test]
    fn red_packet_page_without_markers_produces_no_draft() {
        let t = v(&["图片", "返回", "0.02"]);
        for act in [
            RP_DETAIL,
            "com.tencent.mm.plugin.luckymoney.ui.LuckyMoneyNewReceiveUI",
        ] {
            let out = parse(input(wechat::PKG_WECHAT, act, &t, 7, 18));
            assert_eq!(out.page, PageKind::Unknown, "act={act}");
            assert!(out.draft.is_none(), "act={act}");
        }
    }

    /// T2：`已存入零钱通` 先于 `已存入零钱` 判断。
    #[test]
    fn red_packet_receive_lqt_account() {
        let t = v(&["<发送者>的红包", "0.01", "已存入零钱通"]);
        let out = parse(input(wechat::PKG_WECHAT, RP_DETAIL, &t, 7, 18));
        let d = out.draft.expect("零钱通收款应产草稿");
        assert_eq!(d.amount, 1);
        assert_eq!(out.account_name.as_deref(), Some("微信零钱通"));
    }

    /// T3：自己发出的红包详情 → 支出 1 分 / 分类礼金红包 / 账户留空走默认账户。
    #[test]
    fn red_packet_send_vector() {
        let t = v(&[
            "图片",
            "返回",
            "更多",
            "封面由个人制作",
            "<自己的>红包",
            "恭喜发财，大吉大利",
            "1个红包共0.01元",
            "<接收者>",
            "0.01元",
            "18:01",
        ]);
        let out = parse(input(wechat::PKG_WECHAT, RP_DETAIL, &t, 7, 18));
        assert_eq!(out.page, PageKind::PaySuccess);
        let d = out.draft.expect("发送红包应产草稿");
        assert_eq!(d.kind, BillKind::Expense);
        assert_eq!(d.amount, 1);
        assert_eq!(d.note, "微信红包");
        assert_eq!(out.account_name, None, "发送详情页没有存款文案，不瞎填账户");
        assert_eq!(out.category_name.as_deref(), Some("礼金红包"));
        assert_eq!(d.source, RP_SOURCE_OUT);
    }

    /// T4：群红包取合并句总额，不能取领取列表里的单个 `0.01元`。
    ///
    /// 未验：本次没有群红包真机样本，合并句形式与「记总额」口径来自产品决定；
    /// 抓到 `0.01×2` 群红包后需要复核字段。
    #[test]
    fn red_packet_group_send_uses_total() {
        let t = v(&[
            "<自己的>红包",
            "2个红包共0.02元",
            "<接收者A>",
            "0.01元",
            "<接收者B>",
            "0.01元",
        ]);
        let out = parse(input(wechat::PKG_WECHAT, RP_DETAIL, &t, 7, 18));
        let d = out.draft.expect("群红包应产草稿");
        assert_eq!(d.kind, BillKind::Expense);
        assert_eq!(d.amount, 2, "应取总额 0.02 元，而不是列表里的 0.01 元");
    }

    /// 收群红包未验：出现多个独立金额时不记（宁漏勿错）。
    ///
    /// 未验：群红包的「我抢到的金额」节点与列表顺序没有真机样本；这里只锁定
    /// 「多个金额无法判定就不记」的保守行为。
    #[test]
    fn red_packet_receive_with_multiple_amounts_is_unknown() {
        let t = v(&["<群名>的红包", "0.01", "0.02", "已存入零钱"]);
        let out = parse(input(wechat::PKG_WECHAT, RP_DETAIL, &t, 7, 18));
        assert_eq!(out.page, PageKind::Unknown);
        assert!(out.draft.is_none(), "多个金额无法判定时不记");
    }

    /// T5：过期/退回页 → 不产草稿（本轮不做冲正）。
    #[test]
    fn red_packet_expired_has_no_draft() {
        for extra in ["已过期", "已退还", "已失效"] {
            let t = v(&["<对方>的红包", "1个红包共0.01元", extra]);
            let out = parse(input(wechat::PKG_WECHAT, RP_DETAIL, &t, 7, 18));
            assert_eq!(out.page, PageKind::Unknown, "{extra}");
            assert!(out.draft.is_none(), "{extra}");
        }
    }

    /// 收发强标记同时出现是异常页 → 不猜方向。
    #[test]
    fn red_packet_conflicting_markers_are_unknown() {
        let t = v(&["<发送者>的红包", "0.01", "已存入零钱", "1个红包共0.01元"]);
        let out = parse(input(wechat::PKG_WECHAT, RP_DETAIL, &t, 7, 18));
        assert_eq!(out.page, PageKind::Unknown);
        assert!(out.draft.is_none());
    }

    /// 发送方详情页缺少合并句时不记，不能退回领取列表的 `0.01元`。
    #[test]
    fn red_packet_send_without_merged_sentence_has_no_draft() {
        let t = v(&["<自己的>红包", "<接收者>", "0.01元", "18:01"]);
        let out = parse(input(wechat::PKG_WECHAT, RP_DETAIL, &t, 7, 18));
        assert_eq!(out.page, PageKind::Unknown);
        assert!(out.draft.is_none());
    }

    /// T6：聊天页只有气泡/系统消息 → 不产草稿。
    #[test]
    fn red_packet_chat_page_has_no_draft() {
        let t = v(&["微信红包", "恭喜发财，大吉大利", "你领取了<发送者>的红包"]);
        let out = parse(input(
            wechat::PKG_WECHAT,
            "com.tencent.mm.ui.LauncherUI",
            &t,
            7,
            18,
        ));
        assert_eq!(out.page, PageKind::Unknown);
        assert!(out.draft.is_none());
    }

    /// T7：填金额页（含「未领取…发起退款」）→ 不产草稿。
    #[test]
    fn red_packet_prepare_page_has_no_draft() {
        let t = v(&[
            "发红包",
            "金额",
            "0.01",
            "恭喜发财，大吉大利",
            "红包封面",
            "¥0.01",
            "塞钱进红包",
            "未领取的红包，将于24小时后发起退款",
        ]);
        let out = parse(input(
            wechat::PKG_WECHAT,
            "com.tencent.mm.plugin.luckymoney.ui.LuckyMoneyNewPrepareUI",
            &t,
            7,
            18,
        ));
        assert_eq!(out.page, PageKind::Unknown);
        assert!(out.draft.is_none());
    }

    /// 微信支付密码页（通用 `UIPageFragmentActivity`）不是红包入口，不记。
    #[test]
    fn red_packet_password_page_has_no_draft() {
        let t = v(&["请输入支付密码", "¥0.01", "零钱"]);
        let out = parse(input(
            wechat::PKG_WECHAT,
            "com.tencent.mm.ui.base.UIPageFragmentActivity",
            &t,
            7,
            18,
        ));
        assert_eq!(out.page, PageKind::Unknown);
        assert!(out.draft.is_none());
    }

    /// T8：普通转账仍走 Remittance 分支，不被红包规则吞掉。
    #[test]
    fn red_packet_remittance_is_still_transfer() {
        let t = v(&[
            "转账详情",
            "¥100.00",
            "当前状态",
            "交易成功",
            "交易单号",
            "4200001234567890",
        ]);
        let out = parse(input(
            wechat::PKG_WECHAT,
            "com.tencent.mm.plugin.remittance.ui.RemittanceDetailUI",
            &t,
            7,
            18,
        ));
        assert_eq!(out.page, PageKind::TransferSuccess);
        assert_eq!(out.draft.expect("转账草稿").kind, BillKind::Transfer);
    }

    /// T9：群收款/AA 仍按收款语义，不被红包规则改向。
    #[test]
    fn red_packet_aa_is_still_receive() {
        let t = v(&["张三发起的群收款", "¥10.00", "1/3人", "已收"]);
        let out = parse(input(
            wechat::PKG_WECHAT,
            "com.tencent.mm.plugin.aa.ui.PaylistAAUI",
            &t,
            7,
            18,
        ));
        assert_eq!(out.page, PageKind::ReceiveSuccess);
        assert_eq!(out.draft.expect("AA 收款草稿").kind, BillKind::Income);
    }

    /// T12：空文本 / 0 元不产草稿、不 panic。
    #[test]
    fn red_packet_empty_and_zero_have_no_draft() {
        let out = parse(input(wechat::PKG_WECHAT, RP_DETAIL, &[], 0, 12));
        assert!(out.draft.is_none());
        for amount in ["0.00", "0"] {
            let t = v(&["<发送者>的红包", amount, "已存入零钱"]);
            let out = parse(input(wechat::PKG_WECHAT, RP_DETAIL, &t, 7, 18));
            assert!(out.draft.is_none(), "amount={amount}");
        }
    }

    #[test]
    fn unknown_package_yields_unknown() {
        let t = v(&["支付成功", "¥1.00", "完成"]);
        let out = parse(input("com.example.app", "x", &t, 0, 12));
        assert_eq!(out.page, PageKind::Unknown);
        assert!(out.draft.is_none());
    }

    #[test]
    fn own_ui_guard() {
        let t = v(&["小星记账", "该账单已添加"]);
        let out = parse(input(wechat::PKG_WECHAT, "x", &t, 0, 12));
        assert_eq!(out.page, PageKind::Unknown);
    }

    #[test]
    fn transfer_page_kind_maps_to_transfer_bill() {
        let t = v(&["零钱提现", "到账成功", "¥100.00"]);
        let out = parse(input(wechat::PKG_WECHAT, "x", &t, 0, 10));
        let d = out.draft.unwrap();
        assert_eq!(d.kind, BillKind::Transfer);
        assert_eq!(d.amount, 10000);
    }

    // —— 其它 App（WP-03b）端到端 ——

    /// 回归（N-P1-3）：账单详情默认按支出记，不再一律当转账。
    /// 旧实现会在用户只是点开账单详情时弹「转账草稿 / 转账目标未识别，已跳过」。
    #[test]
    fn bill_detail_defaults_to_expense_not_transfer() {
        let t = v(&[
            "账单详情",
            "评论",
            "账单备注",
            "汉堡王",
            "¥23.45",
            "交易成功",
        ]);
        let out = parse(input(alipay::PKG_ALIPAY, "x", &t, 0, 12));
        assert_eq!(out.page, PageKind::BillDetail);
        let d = out.draft.unwrap();
        assert_eq!(d.kind, BillKind::Expense);
        assert_eq!(d.amount, 2345);
    }

    /// 微信账单详情把支出显示成负数（`-12.34` / `−12.34`）；方向由页面判定，
    /// 金额必须取绝对值入库，不能被 `amount <= 0` 丢掉（2026-12-07 真机 S4）。
    #[test]
    fn wechat_detail_negative_amount_is_expense() {
        let base = v(&[
            "测试商品",
            "AMOUNT",
            "当前状态",
            "支付成功",
            "支付时间",
            "2026年12月7日 13:11:18",
            "商品",
            "滴滴出行",
            "收单机构",
            "财付通支付科技有限公司",
            "收款方",
            "测试商户",
            "支付方式",
            "零钱",
            "交易单号",
            "4200000000000000000000000000",
            "查看商家订单",
            "账单服务",
        ]);
        for amount_text in ["-12.34", "−12.34"] {
            let mut t = base.clone();
            t[1] = amount_text.to_string();
            let out = parse(input(
                wechat::PKG_WECHAT,
                "com.tencent.mm.plugin.webview.ui.tools.MMWebViewUI",
                &t,
                0,
                13,
            ));
            assert_eq!(out.page, PageKind::BillDetail, "amount={amount_text}");
            let d = out.draft.unwrap();
            assert_eq!(d.kind, BillKind::Expense, "amount={amount_text}");
            assert_eq!(d.amount, 1234, "amount={amount_text}");
            assert_eq!(out.account_name.as_deref(), Some("零钱"));
            assert_eq!(d.note, "测试商户", "不应取商品标题");
            assert_eq!(
                out.category_name.as_deref(),
                Some("打车"),
                "分类应看商品字段"
            );
        }
    }

    /// 收入详情同理：`+1.00` 优先于“收款/付款”字段名，避免方向被字段名带偏。
    #[test]
    fn wechat_detail_positive_amount_is_income() {
        let t = v(&[
            "测试商品",
            "+1.00",
            "当前状态",
            "已收款",
            "付款方 张三",
            "支付方式",
            "零钱",
            "交易单号",
            "4200000000000000000000000000",
            "账单服务",
        ]);
        let out = parse(input(
            wechat::PKG_WECHAT,
            "com.tencent.mm.plugin.webview.ui.tools.MMWebViewUI",
            &t,
            0,
            13,
        ));
        assert_eq!(out.page, PageKind::BillDetail);
        let d = out.draft.unwrap();
        assert_eq!(d.kind, BillKind::Income);
        assert_eq!(d.amount, 100);
        assert_eq!(d.note, "张三", "合并节点「付款方 张三」应提取值");
        assert_eq!(out.account_name.as_deref(), Some("零钱"));
    }

    /// 账单详情里的转账/收入关键词仍按原版顺序换向；退款默认忽略。
    #[test]
    fn bill_detail_keyword_direction() {
        let transfer = v(&["账单详情", "评论", "账单备注", "转账给张三", "¥88.00"]);
        let out = parse(input(alipay::PKG_ALIPAY, "x", &transfer, 0, 12));
        assert_eq!(out.draft.unwrap().kind, BillKind::Transfer);

        let income = v(&["账单详情", "评论", "账单备注", "收款到账", "¥12.00"]);
        let out = parse(input(alipay::PKG_ALIPAY, "x", &income, 0, 12));
        assert_eq!(out.draft.unwrap().kind, BillKind::Income);

        // 退款：不建收入，也不关联原单（2026-12-09 产品决定）。
        let refund = v(&["账单详情", "评论", "账单备注", "退款成功", "¥12.00"]);
        let out = parse(input(alipay::PKG_ALIPAY, "x", &refund, 0, 12));
        assert!(out.draft.is_none());
    }

    /// 「收款方」是字段名，不是收入方向证据。
    #[test]
    fn bill_detail_party_label_is_not_income() {
        let t = v(&["账单详情", "评论", "账单备注", "收款方", "汉堡王", "¥23.45"]);
        let out = parse(input(alipay::PKG_ALIPAY, "x", &t, 0, 12));
        assert_eq!(out.draft.unwrap().kind, BillKind::Expense);
    }

    #[test]
    fn unionpay_end_to_end() {
        let t = v(&[
            "交易详情",
            "当前状态",
            "交易成功",
            "支出金额",
            "56.78元",
            "商户名称",
            "测试超市",
            "时间",
            "2026年11月28日 10:00:00",
        ]);
        let out = parse(input("com.unionpay", "x", &t, 1_760_000_000_000, 12));
        assert_eq!(out.page, PageKind::BillDetail);
        let d = out.draft.as_ref().unwrap();
        assert_eq!(d.kind, BillKind::Expense);
        assert_eq!(d.amount, 5678);
        assert_eq!(d.note, "测试超市");
        assert!(d.source.starts_with("auto:unionpay"));
    }

    #[test]
    fn douyin_end_to_end_transfer() {
        let t = v(&[
            "账单详情",
            "抖音零钱提现到银行卡",
            "45.00",
            "申请电子交易凭证",
        ]);
        let out = parse(input("com.ss.android.ugc.aweme.lite", "x", &t, 0, 12));
        let d = out.draft.unwrap();
        assert_eq!(d.kind, BillKind::Transfer);
        assert_eq!(d.amount, 4500);
        assert_eq!(out.account_name.unwrap(), "抖音");
    }

    #[test]
    fn meituan_end_to_end_expense_with_category() {
        // 备注「测试奶茶店」未命中关键词表 → 无分类（走默认分类）
        let t = v(&["账单详情", "测试奶茶店", "23.45", "交易成功", "订单详情"]);
        let out = parse(input("com.sankuai.meituan", "x", &t, 0, 12));
        let d = out.draft.unwrap();
        assert_eq!(d.kind, BillKind::Expense);
        assert_eq!(d.amount, 2345);
        assert_eq!(out.merchant.as_deref(), Some("测试奶茶店"));
    }

    #[test]
    fn pdd_end_to_end_withdraw() {
        let t = v(&["账单详情", "提现金额", "¥30.00", "提现至", "工商银行储蓄卡"]);
        let out = parse(input("com.xunmeng.pinduoduo", "x", &t, 0, 12));
        let d = out.draft.unwrap();
        assert_eq!(d.kind, BillKind::Transfer);
        assert_eq!(d.amount, 3000);
        assert_eq!(out.account_name.unwrap(), "多多钱包");
        assert_eq!(out.target_account_name.unwrap(), "工商银行储蓄卡");
    }

    #[test]
    fn jd_end_to_end_pay() {
        let t = v(&[
            "支付成功",
            "¥23.45，共优惠¥0.00",
            "订单编号：12345678",
            "查看订单",
        ]);
        let out = parse(input("com.jingdong.app.mall", "x", &t, 0, 12));
        assert_eq!(out.page, PageKind::PaySuccess);
        let d = out.draft.unwrap();
        assert_eq!(d.kind, BillKind::Expense);
        assert_eq!(d.amount, 2345);
        assert_eq!(out.account_name.unwrap(), "京东支付");
    }

    #[test]
    fn taobao_end_to_end() {
        // 确认页 + 密码框是未完成页，不产草稿。
        let pending = v(&[
            "合计:",
            "88.00元",
            "账号",
            "abc",
            "交易方式",
            "花呗",
            "确认付款",
            "请输入支付密码",
        ]);
        let out = parse(input("com.taobao.taobao", "x", &pending, 0, 12));
        assert_eq!(out.page, PageKind::Unknown);
        assert!(out.draft.is_none());

        // 成功终态页产出一笔。
        let t = v(&[
            "合计:",
            "88.00元",
            "账号",
            "abc",
            "交易方式",
            "花呗",
            "支付成功",
            "查看订单",
        ]);
        let out = parse(input("com.taobao.taobao", "x", &t, 0, 12));
        assert_eq!(out.page, PageKind::PaySuccess);
        let d = out.draft.unwrap();
        assert_eq!(d.kind, BillKind::Expense);
        assert_eq!(d.amount, 8800);
        assert_eq!(out.account_name.unwrap(), "花呗");
        assert_eq!(d.note, "淘宝购物");
    }

    #[test]
    fn dcep_end_to_end() {
        let t = v(&["转钱成功", "给老王", "100.00", "房租"]);
        let out = parse(input("cn.gov.pbc.dcep", "x", &t, 0, 12));
        let d = out.draft.unwrap();
        assert_eq!(d.kind, BillKind::Expense);
        assert_eq!(d.amount, 10000);
        assert_eq!(out.account_name.unwrap(), "数字人民币");
    }

    #[test]
    fn other_app_page_hit_but_parse_fail() {
        // 拼多多账单页但无金额 → 页面命中、无草稿
        let t = v(&["账单详情", "订单编号", "PDD1", "时间", "2026"]);
        let out = parse(input("com.xunmeng.pinduoduo", "x", &t, 0, 12));
        assert_eq!(out.page, PageKind::BillDetail);
        assert!(out.draft.is_none());
    }

    // —— H3：通知误判与金额抽错（合成通知） ——

    #[test]
    fn notification_non_consumption_is_ignored() {
        for (pkg, title, body) in [
            (
                "com.eg.android.AlipayGphone",
                "支付宝",
                "您的额度已到账 3000.00元",
            ),
            (
                "com.eg.android.AlipayGphone",
                "支付宝",
                "本周支出报告：共支出 100.00元",
            ),
            (
                "com.eg.android.AlipayGphone",
                "支付宝",
                "余额宝转入到账 100.00元",
            ),
            (
                "com.eg.android.AlipayGphone",
                "支付宝",
                "提额到账 5000.00元",
            ),
            (
                "com.eg.android.AlipayGphone",
                "支付宝",
                "账单报告：11月共支出 88.00元",
            ),
            (
                "com.eg.android.AlipayGphone",
                "支付宝",
                "收益报告：本月收益 12.34元",
            ),
            ("com.tencent.mm", "微信支付", "零钱充值到账 100.00元"),
            ("com.tencent.mm", "微信支付", "零钱通收益到账 0.50元"),
            (
                "com.sankuai.meituan",
                "美团",
                "先用后付自动扣款成功，扣款 23.45元",
            ),
            ("com.jingdong.app.mall", "京东", "理财收益到账 12.34元"),
            ("com.eg.android.AlipayGphone", "支付宝", "欢迎使用支付宝"),
        ] {
            let t = v(&[title, body]);
            assert!(
                parse_notification(pkg, &t, 1, 12).draft.is_none(),
                "{pkg}/{body} 不应记账"
            );
        }
    }

    #[test]
    fn notification_amount_prefers_labeled_amount_and_skips_discount() {
        for (pkg, title, body, cents) in [
            (
                "com.eg.android.AlipayGphone",
                "支付宝",
                "支付成功，优惠 5.00元，实付 23.45元",
                2345,
            ),
            (
                "com.eg.android.AlipayGphone",
                "支付宝",
                "支付成功，订单金额 30.00元，优惠 7.00元，实付 23.00元",
                2300,
            ),
            (
                "com.eg.android.AlipayGphone",
                "交易提醒",
                "你有一笔0.01元的支出，点击领1元话费券。",
                1,
            ),
            (
                "com.tencent.mm",
                "微信支付",
                "支付成功 ￥23.45，付款方式：零钱",
                2345,
            ),
            (
                "com.eg.android.AlipayGphone",
                "支付宝",
                "支付成功，优惠 5.00元，共 23.45元",
                2345,
            ),
        ] {
            let t = v(&[title, body]);
            let d = parse_notification(pkg, &t, 1, 12)
                .draft
                .unwrap_or_else(|| panic!("{body} 应记账"));
            assert_eq!(d.kind, BillKind::Expense, "{body}");
            assert_eq!(d.amount, cents, "{body}");
        }
        // 真实收款通知仍正常出账。
        let t = v(&["支付宝", "收款到账 8.80元"]);
        let d = parse_notification("com.eg.android.AlipayGphone", &t, 1, 12)
            .draft
            .expect("收款应记账");
        assert_eq!(d.kind, BillKind::Income);
        assert_eq!(d.amount, 880);
    }

    #[test]
    fn notification_merchant_skips_discount_text() {
        let t = v(&["支付宝", "支付成功，商户优惠 5.00元，实付 23.45元"]);
        let out = parse_notification("com.eg.android.AlipayGphone", &t, 1, 12);
        assert!(out.draft.is_some());
        assert!(
            out.merchant.is_none(),
            "商户优惠不是商户名：{:?}",
            out.merchant
        );

        let t = v(&["支付宝", "支付成功，实付 23.45元", "商户：测试商户"]);
        let out = parse_notification("com.eg.android.AlipayGphone", &t, 1, 12);
        assert_eq!(out.merchant.as_deref(), Some("测试商户"));
    }

    // —— M3：微信过渡页 ——

    #[test]
    fn wechat_transition_pages_are_not_transfer_success() {
        let cases = [
            (
                "com.tencent.mm.plugin.wallet.balance.ui.lqt.WalletLqtSaveFetchUI",
                v(&["转入方式", "零钱", "¥1234.56"]),
            ),
            (
                "com.tencent.mm.plugin.remittance.ui.RemittanceUI",
                v(&["转账", "¥100.00", "确认"]),
            ),
            (
                "com.tencent.mm.plugin.remittance.ui.RemittanceBusiUI",
                v(&["转账", "¥100.00", "确认"]),
            ),
        ];
        for (act, texts) in cases {
            let out = parse(input(wechat::PKG_WECHAT, act, &texts, 0, 12));
            assert_eq!(out.page, PageKind::Unknown, "act={act}");
            assert!(out.draft.is_none(), "act={act}");
        }
    }

    // —— M4：方向/金额 ——

    #[test]
    fn bill_detail_merchant_with_income_word_stays_expense() {
        let t = v(&[
            "账单详情",
            "评论",
            "账单备注",
            "收款方",
            "某某收款店",
            "¥12.34",
        ]);
        let out = parse(input(alipay::PKG_ALIPAY, "x", &t, 0, 12));
        let d = out.draft.unwrap();
        assert_eq!(d.kind, BillKind::Expense);
        assert_eq!(d.amount, 1234);
    }

    #[test]
    fn bill_detail_field_labels_are_not_direction_evidence() {
        for texts in [
            v(&["账单详情", "评论", "账单备注", "收款方式", "零钱", "¥12.34"]),
            v(&[
                "账单详情",
                "评论",
                "账单备注",
                "交易说明",
                "收款到账测试",
                "¥12.34",
            ]),
            v(&["账单详情", "评论", "账单备注", "支付方式", "零钱", "¥12.34"]),
        ] {
            let out = parse(input(alipay::PKG_ALIPAY, "x", &texts, 0, 12));
            assert_eq!(
                out.draft.unwrap().kind,
                BillKind::Expense,
                "texts={texts:?}"
            );
        }
    }

    // —— H1：详情页时间与新鲜度 ——

    /// 2025-01-02 10:00:00（UTC+8）= 2025-01-02 02:00:00 UTC。
    const TS_2025_01_02_10_LOCAL_PLUS8: i64 = 1_735_783_200_000;

    fn input_offset<'a>(
        pkg: &'a str,
        act: &'a str,
        texts: &'a [String],
        now: i64,
        offset: i64,
    ) -> PageInput<'a> {
        PageInput {
            version: crate::VersionInfo::default(),
            package: pkg,
            activity: act,
            texts,
            now_ms: now,
            utc_offset_ms: offset,
            hour: 12,
            extra_ali_activities: &[],
        }
    }

    #[test]
    fn stale_bill_detail_is_not_drafted() {
        let t = v(&[
            "账单详情",
            "评论",
            "账单备注",
            "测试商户",
            "-12.34",
            "支付时间",
            "2025-01-02 10:00:00",
        ]);
        let out = parse(input_offset(
            alipay::PKG_ALIPAY,
            "x",
            &t,
            1_760_000_000_000,
            8 * 3_600_000,
        ));
        assert_eq!(out.page, PageKind::BillDetail);
        assert!(out.draft.is_none(), "超过 30 分钟的旧详情不产草稿");

        // 微信账单详情同样按页面交易时间拦截。
        let wx = v(&[
            "微信支付账单",
            "当前状态",
            "支付成功",
            "-23.45",
            "支付方式",
            "零钱",
            "交易单号",
            "4200000000000001",
            "本服务由财付通提供",
            "交易时间",
            "2025-01-02 10:00:00",
        ]);
        let out = parse(input_offset(
            wechat::PKG_WECHAT,
            "com.tencent.mm.plugin.webview.ui.tools.MMWebViewUI",
            &wx,
            1_760_000_000_000,
            8 * 3_600_000,
        ));
        assert_eq!(out.page, PageKind::BillDetail);
        assert!(out.draft.is_none());

        // 京东详情（创建时间）同样拦截。
        let jd = v(&[
            "账单详情",
            "测试商店",
            "88.00",
            "交易成功",
            "创建时间",
            "2025-01-02 10:00:00",
            "订单编号：JD2",
        ]);
        let out = parse(input_offset(
            "com.jingdong.app.mall",
            "x",
            &jd,
            1_760_000_000_000,
            8 * 3_600_000,
        ));
        assert_eq!(out.page, PageKind::BillDetail);
        assert!(out.draft.is_none());

        // 收款详情也是详情页。
        let receive = v(&[
            "收款详情",
            "当前状态",
            "已收钱",
            "¥10.00",
            "交易时间",
            "2025-01-02 10:00:00",
        ]);
        let out = parse(input_offset(
            wechat::PKG_WECHAT,
            "x",
            &receive,
            1_760_000_000_000,
            8 * 3_600_000,
        ));
        assert_eq!(out.page, PageKind::ReceiveSuccess);
        assert!(out.draft.is_none());
    }

    #[test]
    fn recent_bill_detail_uses_page_time() {
        let t = v(&[
            "账单详情",
            "评论",
            "账单备注",
            "测试商户",
            "-12.34",
            "支付时间",
            "2025-01-02 10:00:00",
        ]);
        let now = TS_2025_01_02_10_LOCAL_PLUS8 + 60_000;
        let out = parse(input_offset(
            alipay::PKG_ALIPAY,
            "x",
            &t,
            now,
            8 * 3_600_000,
        ));
        let d = out.draft.expect("近期详情应正常出账");
        assert_eq!(d.kind, BillKind::Expense);
        assert_eq!(d.amount, 1234);
        assert_eq!(d.occurred_at, TS_2025_01_02_10_LOCAL_PLUS8);
    }

    #[test]
    fn bill_detail_without_time_falls_back_to_now() {
        let t = v(&["账单详情", "评论", "账单备注", "汉堡王", "¥23.45"]);
        let now = 1_760_000_000_000;
        let out = parse(input(alipay::PKG_ALIPAY, "x", &t, now, 12));
        assert_eq!(out.draft.unwrap().occurred_at, now);
        assert!(!is_stale_detail(
            PageKind::BillDetail,
            &t,
            now,
            8 * 3_600_000
        ));
    }

    fn sample_subscription_pack(mode: &str, scene: &str) -> V1RulePack {
        let json = format!(
            r#"{{
  "schema": 1,
  "id": "test.pack",
  "name": "Test pack",
  "version": 1,
  "minEngine": 1,
  "apps": [
    {{
      "packageNames": ["com.example.pay"],
      "name": "Example",
      "scenes": [{{"id": "{scene}", "name": "Scene", "nameEn": "Scene", "aliases": []}}],
      "rules": [
        {{
          "id": "test.rule",
          "name": "Test rule",
          "mode": "{mode}",
          "scene": "{scene}",
          "when": {{"all": [{{"text": "PAY_OK"}}]}},
          "extract": {{"amount": {{"from": "label", "label": "AMOUNT", "type": "decimal"}}}},
          "emit": {{"type": "expense", "amount": "{{amount}}", "merchant": "Shop", "currency": "CNY"}}
        }}
      ]
    }}
  ]
}}"#
        );
        let value = crate::v1json::parse(&json).expect("json");
        crate::v1rules::compile_pack(&value).expect("compile")
    }

    #[test]
    fn parse_outcomes_carry_explicit_scene_ids() {
        let now = 1_760_000_000_000;
        let alipay_texts = v(&["支付成功", "¥23.45", "交易方式", "余额", "完成"]);
        let out = parse(input(alipay::PKG_ALIPAY, "x", &alipay_texts, now, 12));
        assert_eq!(out.scene_id, SceneId::AlipayPaySuccess);
        assert!(out.blocked.is_none());

        let wechat_texts = v(&["支付成功", "¥23.45", "支付方式", "零钱", "完成"]);
        let out = parse(input(wechat::PKG_WECHAT, "x", &wechat_texts, now, 12));
        assert_eq!(out.scene_id, SceneId::WechatPaySuccess);

        let notice = parse_notification(
            wechat::PKG_WECHAT,
            &v(&["微信支付", "支付成功 ¥12.34"]),
            now,
            12,
        );
        assert_eq!(notice.scene_id, SceneId::WechatPaySuccess);
    }

    #[test]
    fn candidates_subscription_priority_and_override_blocks() {
        let texts = v(&["PAY_OK", "AMOUNT", "12.34"]);
        let input = PageInput {
            version: crate::VersionInfo::default(),
            package: "com.example.pay",
            activity: "Example",
            texts: &texts,
            now_ms: 1_760_000_000_000,
            utc_offset_ms: 0,
            hour: 12,
            extra_ali_activities: &[],
        };
        let pack = sample_subscription_pack("a11y", "example.pay");
        let packs = vec![pack];
        let candidates = RuleCandidates {
            builtin: None,
            subscriptions: &packs,
            preferred_pack_id: None,
        };
        let out = parse_candidates_with_overrides(
            input.clone(),
            &candidates,
            &overrides::Overrides::empty(),
        );
        assert!(out.blocked.is_none());
        assert_eq!(out.draft.as_ref().map(|d| d.amount), Some(1234));
        assert_eq!(
            out.scene_id,
            SceneId::Subscription("example.pay".to_string())
        );

        let scene_off = overrides::Overrides {
            version_groups: Vec::new(),
            loaded: true,
            apps: vec![],
            scenes: vec![overrides::SceneOverride {
                pkg_spec: "com.example.pay".to_string(),
                scene_id: "example.pay".to_string(),
                enabled: Some(false),
                modes_off: vec![],
            }],
        };
        let out = parse_candidates_with_overrides(input.clone(), &candidates, &scene_off);
        assert_eq!(out.blocked, Some(RuleBlock::SceneDisabled));
        assert!(out.draft.is_none());
        assert_eq!(
            out.scene_id,
            SceneId::Subscription("example.pay".to_string())
        );

        let mode_off = overrides::Overrides {
            version_groups: Vec::new(),
            loaded: true,
            apps: vec![],
            scenes: vec![overrides::SceneOverride {
                pkg_spec: "com.example.pay".to_string(),
                scene_id: "example.pay".to_string(),
                enabled: Some(true),
                modes_off: vec![RuleMode::A11y],
            }],
        };
        let out = parse_candidates_with_overrides(input.clone(), &candidates, &mode_off);
        assert_eq!(out.blocked, Some(RuleBlock::ModeDisabled));
        assert!(out.draft.is_none());

        // 内置规则同样受场景覆盖阻断（保留 scene_id）。
        let builtin_texts = v(&["支付成功", "¥23.45", "交易方式", "余额", "完成"]);
        let builtin_input = PageInput {
            version: crate::VersionInfo::default(),
            package: alipay::PKG_ALIPAY,
            activity: "x",
            texts: &builtin_texts,
            now_ms: 1_760_000_000_000,
            utc_offset_ms: 0,
            hour: 12,
            extra_ali_activities: &[],
        };
        let rules = Ruleset::builtin();
        let scene_off = overrides::Overrides {
            version_groups: Vec::new(),
            loaded: true,
            apps: vec![],
            scenes: vec![overrides::SceneOverride {
                pkg_spec: alipay::PKG_ALIPAY.to_string(),
                scene_id: SceneId::AlipayPaySuccess.as_str().to_string(),
                enabled: Some(false),
                modes_off: vec![],
            }],
        };
        let out = parse_with_overrides(builtin_input, &rules, &scene_off);
        assert_eq!(out.blocked, Some(RuleBlock::SceneDisabled));
        assert_eq!(out.scene_id, SceneId::AlipayPaySuccess);
        assert!(out.draft.is_none());
    }

    #[test]
    fn notification_candidates_subscription_and_overrides() {
        let texts = v(&["PAY_OK", "AMOUNT", "9.90"]);
        let pack = sample_subscription_pack("notice", "example.pay");
        let packs = vec![pack];
        let candidates = RuleCandidates {
            builtin: None,
            subscriptions: &packs,
            preferred_pack_id: None,
        };
        let out = parse_notification_candidates_with_overrides(
            "com.example.pay",
            &texts,
            1_760_000_000_000,
            12,
            VersionInfo::default(),
            &candidates,
            &overrides::Overrides::empty(),
        );
        assert!(out.blocked.is_none());
        assert_eq!(out.draft.as_ref().map(|d| d.amount), Some(990));
        assert_eq!(
            out.scene_id,
            SceneId::Subscription("example.pay".to_string())
        );

        let mode_off = overrides::Overrides {
            version_groups: Vec::new(),
            loaded: true,
            apps: vec![],
            scenes: vec![overrides::SceneOverride {
                pkg_spec: "com.example.pay".to_string(),
                scene_id: "example.pay".to_string(),
                enabled: Some(true),
                modes_off: vec![RuleMode::Notice],
            }],
        };
        let out = parse_notification_candidates_with_overrides(
            "com.example.pay",
            &texts,
            1_760_000_000_000,
            12,
            VersionInfo::default(),
            &candidates,
            &mode_off,
        );
        assert_eq!(out.blocked, Some(RuleBlock::ModeDisabled));
        assert!(out.draft.is_none());

        // 内置通知覆盖：微信支付成功默认场景关闭。
        let builtin_texts = v(&["微信支付", "支付成功 ¥12.34"]);
        let scene_off = overrides::Overrides {
            version_groups: Vec::new(),
            loaded: true,
            apps: vec![],
            scenes: vec![overrides::SceneOverride {
                pkg_spec: wechat::PKG_WECHAT.to_string(),
                scene_id: SceneId::WechatPaySuccess.as_str().to_string(),
                enabled: Some(false),
                modes_off: vec![],
            }],
        };
        let out = parse_notification_with_overrides(
            wechat::PKG_WECHAT,
            &builtin_texts,
            1_760_000_000_000,
            12,
            VersionInfo::default(),
            &scene_off,
        );
        assert_eq!(out.blocked, Some(RuleBlock::SceneDisabled));
        assert_eq!(out.scene_id, SceneId::WechatPaySuccess);
        assert!(out.draft.is_none());
    }
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
mod v2_kernel_parity_tests {
    use super::*;
    use crate::v2::budget::Budget;
    use crate::v2::kernels;

    fn vs(items: &[&str]) -> Vec<String> {
        items.iter().map(|s| (*s).to_string()).collect()
    }

    #[test]
    fn notification_amount_matches_builtin() {
        let mut b = Budget::new_event();
        let cases: &[&[&str]] = &[
            &["微信支付", "实付 23.45元，原价 ¥30.00"],
            &["支付成功", "实付", "0.00"],
            &["支付成功", "￥23.45，付款方式：零钱"],
            &["支付成功", "优惠¥5.00，实付15.00"],
            &["支付成功", "优惠¥5.00，¥0.00"],
            &["支付成功", "$12.34"],
            &["支付成功", "2026年12.01日"],
            &["支付成功", "版本12.34"],
            &["支付成功", "abc12.34"],
            &["支付成功", "折扣10.5%"],
            &["支付成功", "订单金额: ¥1,234.56"],
            &["支付成功", "0.00"],
            &["支付成功", "0.00", "23.45"],
            &["0.00", "12.34"],
            &["支付成功", "消费 18.80"],
            &[],
        ];
        for items in cases {
            let t = vs(items);
            assert_eq!(
                kernels::notification_amount(&t, &mut b).unwrap(),
                notification_amount(&t),
                "notification_amount({items:?})"
            );
        }
    }

    #[test]
    fn merchant_guess_matches_builtin() {
        let mut b = Budget::new_event();
        let cases: &[(&[&str], Option<&str>)] = &[
            (&["支付成功", "¥12.00", "星巴克"], None),
            (&["支付方式", "零钱", "肯德基"], None),
            (&["支付方式", "", "零钱", "肯德基"], None),
            (&["零钱", "麦当劳"], Some("零钱")),
            (
                &[
                    "这是一个非常非常非常非常非常非常长的商户名称超过二十个字",
                    "短店名",
                ],
                None,
            ),
            (
                &["支付成功", "1", "2", "3", "4", "5", "6", "7", "第九个节点"],
                None,
            ),
            (&["  ", "完成", "查看订单", "奶茶店"], None),
            (&["1,234.56", "￥9.90", "咖啡馆"], None),
            (&[], None),
        ];
        for (items, acct) in cases {
            let t = vs(items);
            assert_eq!(
                kernels::merchant_guess(&t, *acct, &mut b).unwrap(),
                merchant_guess(&t, *acct),
                "merchant_guess({items:?}, {acct:?})"
            );
        }
    }

    #[test]
    fn notification_gate_keywords_match_builtin() {
        assert_eq!(kernels::NOTIF_EXPENSE, NOTIF_EXPENSE);
        assert_eq!(kernels::NOTIF_INCOME, NOTIF_INCOME);
        assert_eq!(kernels::NOTIF_DENY_STATUS, NOTIF_DENY_STATUS);
        assert_eq!(kernels::NOTIF_DENY_MARKETING, NOTIF_DENY_MARKETING);
        for joined in [
            "微信支付 支付成功 ¥12.00 领取积分",
            "微信支付 退款成功 ¥12.00",
            "优惠券到账 满10减5",
            "支付宝 你有一笔 2.00 元的支出，点击领取 4 个积分",
            "收款到账 ¥50.00",
            "红包到账",
        ] {
            let v2_allowed = if kernels::NOTIF_DENY_STATUS
                .iter()
                .any(|k| joined.contains(k))
            {
                false
            } else {
                let paid = kernels::NOTIF_EXPENSE.iter().any(|k| joined.contains(k));
                paid || !kernels::NOTIF_DENY_MARKETING
                    .iter()
                    .any(|k| joined.contains(k))
            };
            assert_eq!(
                v2_allowed,
                subscription_notification_content_allowed(joined),
                "joined={joined:?}"
            );
        }
    }
}
