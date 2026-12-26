//! rstar-autoparse — 自动记账规则引擎。
//!
//! 纯函数库：输入（包名、activity、页面文本列表、时间上下文）→ 输出页面识别结果与账单草稿。
//! 规则规格见 docs/research/app-autoparser.md；映射表与判定函数移植自原 App `a4/` 与 `utils/e`。
//! 引擎零 IO：账户/分类映射经调用方注入（`MappingStore` trait），去重由存储层做。

use rstar_core::{DraftBill, TimestampMs};

pub mod catalog;
mod common;
mod mapping;
pub mod ocr;
pub mod overrides;
pub mod source_priority;
pub mod v1json;
pub mod v1rules;
pub(crate) mod v2;
pub mod v2compile;
pub mod v2schema;

pub use catalog::{RuleMode, SceneId};
pub use v1rules::V1RulePack;

pub use common::{
    dedup_identity, find_order_id, find_strong_order_id, fingerprint, is_amount_text,
    is_noise_token, is_own_ui, is_red_packet_source, is_refund_marker, page_kind_name,
    parse_amount, same_page, DEDUP_AMOUNT_SLACK_CENTS, DEDUP_WINDOW_MS, RP_SOURCE_IN,
    RP_SOURCE_OUT,
};
pub use mapping::{
    category_for, clean_account_name, expense_category, income_category, is_meal_category,
    meal_category_by_hour,
};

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
/// 只承载兼容覆盖项（额外支付宝 activity 与分类关键词）；规则命中由 v1/v2
/// 订阅包承担。空 `Ruleset` 不提供任何解析规则。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Ruleset {
    /// 额外的支付宝可记录 activity（与内置名单并集）。
    pub extra_ali_activities: Vec<String>,
    /// 分类覆盖：`(分类名, 关键词列表)`；按文件顺序先匹配先得。
    pub category_overrides: Vec<(String, Vec<String>)>,
}

impl Ruleset {
    /// 空覆盖兼容别名。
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

/// 候选来源：兼容覆盖层与启用订阅包。
pub struct RuleCandidates<'a> {
    /// 兼容覆盖层（`None` = 无覆盖）。
    pub compat_rules: Option<&'a Ruleset>,
    /// 启用订阅的已编译规则包。
    pub subscriptions: &'a [V1RulePack],
    /// 当前事件包名对应的有效首选 pack id（ADR-0100 覆盖层，仅重排候选顺序）。
    pub preferred_pack_id: Option<&'a str>,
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

const ACCOUNT_HINT_KEEP_PACKAGES: [&str; 3] = [
    "com.eg.android.AlipayGphone",
    "com.mybank.android.phone",
    "com.tencent.mm",
];

fn keeps_account_hint_on_detail_gate(package: &str) -> bool {
    ACCOUNT_HINT_KEEP_PACKAGES.contains(&package)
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
        merge_extra_ali_activities(input.extra_ali_activities, candidates.compat_rules);
    let cat_overrides = flatten_category_overrides(candidates.compat_rules);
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
                    // ADR-0104 单一后置硬闸门：提交前先于场景/方式覆盖，清草稿并按包白名单处理 hints。
                    let keep_account = keeps_account_hint_on_detail_gate(package);
                    let detail_like = r.page == PageKind::BillDetail
                        || common::has_contains(input.texts, "收款详情");
                    let detail_stale = (keep_account && detail_like
                        || !keep_account && r.page == PageKind::BillDetail)
                        && is_detail_stale_by_time(input.texts, input.now_ms, input.utc_offset_ms);
                    let refund_ignored = keep_account
                        && r.page == PageKind::BillDetail
                        && common::is_refund_marker(input.texts);
                    if detail_stale || refund_ignored {
                        r.draft = None;
                        r.target_account_name = None;
                        r.category_name = None;
                        r.merchant = None;
                        r.order_id = None;
                        if !keep_account {
                            r.account_name = None;
                        }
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
                                reason_code: Some(if detail_stale {
                                    v2::ReasonCode::DetailStale
                                } else {
                                    v2::ReasonCode::IgnoredPage
                                }),
                                reason_text: (!detail_stale).then(|| "refund_marker".to_string()),
                                budget_exceeded: budget.exceeded_any,
                            },
                        );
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

    (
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
    )
}

/// a11y 候选解析：兼容覆盖注入订阅包求值，并应用场景/方式覆盖（ADR-0082）。
pub fn parse_candidates_with_overrides(
    input: PageInput<'_>,
    candidates: &RuleCandidates<'_>,
    overrides: &overrides::Overrides,
) -> ParseOutcome {
    parse_a11y_candidates_with_diag(input, candidates, overrides).0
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
    let cat_overrides = flatten_category_overrides(candidates.compat_rules);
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
                    // category_overrides 仅在 v2 notice 命中且 draft 非空时应用（不影响 v1 订阅）。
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

    (
        unknown(),
        V2EventDiag {
            outcome: "no_match",
            matched_pack_id: None,
            matched_rule_id: None,
            scene_id: None,
            page: PageKind::Unknown,
            blocked: None,
            version_unknown: false,
            reason_code: if gate_blocked {
                Some(v2::ReasonCode::NotificationGate)
            } else {
                last_reason_code.or(Some(v2::ReasonCode::NoRuleMatched))
            },
            reason_text: if !gate_blocked {
                last_reason_text
            } else {
                None
            },
            budget_exceeded: budget.exceeded_any,
        },
    )
}

/// 通知候选解析：兼容覆盖注入订阅包求值，并应用场景/方式覆盖（ADR-0082）。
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

/// 通知支出方向关键词（内容闸门与 v2 kernel 共用口径）。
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
const NOTIF_DENY_MARKETING: &[&str] = &["优惠券", "消费券", "红包", "立减", "满减", "抽奖", "积分"];

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used, clippy::expect_used)] // 测试断言允许 unwrap/expect
    use super::*;

    fn v(items: &[&str]) -> Vec<String> {
        items.iter().map(|s| s.to_string()).collect()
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
            compat_rules: None,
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
    }

    #[test]
    fn notification_candidates_subscription_and_overrides() {
        let texts = v(&["PAY_OK", "AMOUNT", "9.90"]);
        let pack = sample_subscription_pack("notice", "example.pay");
        let packs = vec![pack];
        let candidates = RuleCandidates {
            compat_rules: None,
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
    }

    #[test]
    fn notification_gate_reason_wins_without_subscriptions_or_match() {
        // 零订阅、零命中且通知内容闸门阻断：诊断必须保留 NotificationGate，且不造草稿。
        let candidates = RuleCandidates {
            compat_rules: None,
            subscriptions: &[],
            preferred_pack_id: None,
        };
        for texts in [
            v(&["微信支付", "退款成功", "¥12.00"]),
            v(&["支付宝", "优惠券到账", "满10减5"]),
        ] {
            let (out, diag) = parse_notification_candidates_with_diag(
                "com.tencent.mm",
                &texts,
                1_760_000_000_000,
                12,
                VersionInfo::default(),
                &candidates,
                &overrides::Overrides::empty(),
            );
            assert_eq!(out.page, PageKind::Unknown);
            assert!(out.draft.is_none());
            assert_eq!(diag.reason_code, Some(v2::ReasonCode::NotificationGate));
            assert!(diag.reason_text.is_none());
            assert_eq!(diag.matched_pack_id, None);
            assert_eq!(diag.matched_rule_id, None);
        }
    }
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
mod v2_kernel_parity_tests {
    use super::*;
    use crate::v2::kernels;

    #[test]
    fn notification_gate_keywords_match_v2_kernel() {
        assert_eq!(kernels::NOTIF_EXPENSE, NOTIF_EXPENSE);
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
