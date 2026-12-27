//! 库内 `simulate` 内部语义与闸门优先级回归（含 `simulate-cases.json` runner）。
//!
//! 承载公共 `ParseOutcome` / `OcrOutcome` 无法直接区分的断言：
//! - a11y 单一后置硬闸门先判 `detail_stale` 再判退款，且优先于 `apply_override_block`；
//! - `validate stop` 先于命中与后置闸门执行；
//! - OCR 版本前探针、几何阅读序与 `anchor.at` 过滤后序列下标；
//! - OCR 13 变体 `reasonCode` / `ocr:<Variant>` 令牌（`reasonText: null`）/ 非金额 `extract_ambiguous`；
//! - 三级 `Budget` 单事件唯一传递与跨包/规则/全局预算边界。

#![allow(clippy::unwrap_used)]
#![allow(clippy::expect_used)]

use std::collections::{BTreeMap, BTreeSet};
use std::fs;

use rstar_core::BillKind;

use crate::catalog::RuleMode;
use crate::ocr::{eval_ocr_candidates_internal, OcrCandidates, OcrInput, OcrLine, OcrParseError};
use crate::overrides::{AppOverride, Overrides, SceneOverride, VersionGroupOverride};
use crate::v1json::{self, JsonValue};
use crate::v1rules::{compile_pack, V1RulePack};

// `i32::MAX / 4`; literal avoids `as` while `From` is not const-stable here.
const COORD_CLAMP: i64 = 536_870_911;
use crate::v2::budget::ReasonCode;
use crate::{
    parse_a11y_candidates_with_diag, parse_notification_candidates_with_diag, PageInput, PageKind,
    RuleCandidates, Ruleset, VersionInfo,
};

fn pack_from_json(json: &str) -> V1RulePack {
    compile_pack(&v1json::parse(json).unwrap()).unwrap()
}

fn page_input<'a>(package: &'a str, texts: &'a [String], now_ms: i64) -> PageInput<'a> {
    PageInput {
        package,
        activity: "",
        texts,
        now_ms,
        utc_offset_ms: 28_800_000,
        hour: 12,
        version: VersionInfo::default(),
        extra_ali_activities: &[],
    }
}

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
fn v2_simulate_parity_validate_stop_runs_before_post_gate() {
    let pack = pack_from_json(
        r#"{
          "schema": 2, "id": "sub.stage1", "name": "S1", "version": 1, "minEngine": 2,
          "apps": [{
            "packageNames": ["com.tencent.mm"],
            "scenes": [{ "id": "s1", "name": "S1" }],
            "rules": [{
              "id": "r_stop", "mode": "a11y", "scene": "s1",
              "when": {},
              "steps": [{
                "op": "validate",
                "checks": [{ "kind": "present", "cond": { "source": "a11y.texts", "op": "contains", "text": "绝不命中" } }],
                "onFail": "stop",
                "reason": "不应执行"
              }],
              "emit": { "type": "expense", "empty": true }
            }]
          }]
        }"#,
    );
    let subs = [pack];
    let cands = RuleCandidates {
        compat_rules: None,
        subscriptions: &subs,
        preferred_pack_id: None,
    };

    // 同时命中 收款详情 + 过旧时间 + 退款强标记：规则内 validate stop 先发生。
    let texts = vec![
        "收款详情".to_string(),
        "支付时间 2026-01-01 00:00:00".to_string(),
        "已全额退款".to_string(),
    ];
    let now_ms = 1_767_225_600_000 + 3_600_000;
    let (out, diag) = parse_a11y_candidates_with_diag(
        page_input("com.tencent.mm", &texts, now_ms),
        &cands,
        &Overrides::empty(),
    );
    assert_eq!(out.page, PageKind::Unknown);
    assert!(out.draft.is_none());
    assert!(out.blocked.is_none());
    assert_eq!(diag.outcome, "stopped");
    assert_eq!(diag.matched_pack_id.as_deref(), Some("sub.stage1"));
    assert_eq!(diag.matched_rule_id.as_deref(), Some("r_stop"));
    assert_eq!(diag.reason_code, Some(ReasonCode::StoppedByRule));
    assert_eq!(diag.reason_text.as_deref(), Some("不应执行"));

    // 仅命中 收款详情 + 退款强标记同样先走到 validate stop。
    let refund_only = vec!["收款详情".to_string(), "已全额退款".to_string()];
    let (_, diag_rf) = parse_a11y_candidates_with_diag(
        page_input("com.tencent.mm", &refund_only, now_ms),
        &cands,
        &Overrides::empty(),
    );
    assert_eq!(diag_rf.outcome, "stopped");
    assert_eq!(diag_rf.reason_code, Some(ReasonCode::StoppedByRule));
    assert_eq!(diag_rf.reason_text.as_deref(), Some("不应执行"));

    // 无 收款详情 时 validate stop 正常执行并返回 stopped
    let normal_texts = vec!["支付成功".to_string(), "¥12.00".to_string()];
    let (out_stop, diag_stop) = parse_a11y_candidates_with_diag(
        page_input("com.tencent.mm", &normal_texts, now_ms),
        &cands,
        &Overrides::empty(),
    );
    assert_eq!(out_stop.page, PageKind::Unknown);
    assert_eq!(diag_stop.outcome, "stopped");
    assert_eq!(diag_stop.reason_code, Some(ReasonCode::StoppedByRule));
    assert_eq!(diag_stop.reason_text.as_deref(), Some("不应执行"));
}

#[test]
fn v2_simulate_parity_post_gate_stale_and_refund_override_block_priority() {
    let pack = pack_from_json(
        r#"{
          "schema": 2, "id": "sub.stage2", "name": "S2", "version": 1, "minEngine": 2,
          "apps": [{
            "packageNames": ["com.tencent.mm"],
            "scenes": [{ "id": "wechat.bill_detail", "name": "BD" }],
            "rules": [{
              "id": "r_bd", "mode": "a11y", "scene": "wechat.bill_detail",
              "when": { "source": "a11y.texts", "op": "contains", "text": "账单明细" },
              "steps": [
                { "op": "extract", "as": "amt", "source": "a11y.texts", "kind": "builtinMoney" }
              ],
              "emit": {
                "type": "expense",
                "pageKind": "BillDetail",
                "amount": "{amt}",
                "merchant": "测试商户",
                "accountFrom": "零钱"
              }
            }]
          }]
        }"#,
    );
    let subs = [pack];
    let cands = RuleCandidates {
        compat_rules: None,
        subscriptions: &subs,
        preferred_pack_id: None,
    };
    let ov_disabled = Overrides {
        loaded: true,
        apps: Vec::new(),
        scenes: vec![SceneOverride {
            pkg_spec: "com.tencent.mm".into(),
            scene_id: "wechat.bill_detail".into(),
            enabled: Some(false),
            modes_off: Vec::new(),
        }],
        version_groups: Vec::new(),
    };
    let now_ms = 1_767_225_600_000 + 3_600_000;

    // 后置闸门双命中（过旧 + 退款）且场景被禁用：detail_stale 优先于 refund 和 apply_override_block。
    let stale_refund = vec![
        "账单明细".to_string(),
        "¥20.00".to_string(),
        "支付时间 2026-01-01 00:00:00".to_string(),
        "已全额退款".to_string(),
    ];
    let (out, diag) = parse_a11y_candidates_with_diag(
        page_input("com.tencent.mm", &stale_refund, now_ms),
        &cands,
        &ov_disabled,
    );
    assert_eq!(out.page, PageKind::BillDetail);
    assert!(out.draft.is_none());
    assert!(out.blocked.is_none());
    assert!(out.merchant.is_none());
    assert_eq!(out.account_name.as_deref(), Some("零钱"));
    assert_eq!(diag.outcome, "matched");
    assert_eq!(diag.reason_code, Some(ReasonCode::DetailStale));
    assert_eq!(diag.reason_text, None);

    // 后置闸门仅退款且场景被禁用：ignored_page / refund_marker 优先于 override block。
    let refund_only = vec![
        "账单明细".to_string(),
        "¥20.00".to_string(),
        "已全额退款".to_string(),
    ];
    let (out_rf, diag_rf) = parse_a11y_candidates_with_diag(
        page_input("com.tencent.mm", &refund_only, now_ms),
        &cands,
        &ov_disabled,
    );
    assert_eq!(out_rf.page, PageKind::BillDetail);
    assert!(out_rf.draft.is_none());
    assert!(out_rf.blocked.is_none());
    assert!(out_rf.merchant.is_none());
    assert_eq!(out_rf.account_name.as_deref(), Some("零钱"));
    assert_eq!(diag_rf.outcome, "matched");
    assert_eq!(diag_rf.reason_code, Some(ReasonCode::IgnoredPage));
    assert_eq!(diag_rf.reason_text.as_deref(), Some("refund_marker"));

    // 未命中后置闸门时正常执行 apply_override_block -> blocked / scene_disabled。
    let clean = vec!["账单明细".to_string(), "¥20.00".to_string()];
    let (out_blk, diag_blk) = parse_a11y_candidates_with_diag(
        page_input("com.tencent.mm", &clean, now_ms),
        &cands,
        &ov_disabled,
    );
    assert!(out_blk.draft.is_none());
    assert_eq!(out_blk.blocked, Some(crate::RuleBlock::SceneDisabled));
    assert_eq!(diag_blk.outcome, "blocked");
    assert_eq!(diag_blk.reason_code, Some(ReasonCode::SceneDisabled));
}

#[test]
fn v2_simulate_parity_ocr_tokens_aggregation_and_non_amount_ambiguity() {
    // 非金额字段 extract_ambiguous -> OCR NoRule（绝不映射 MultipleAmounts），reasonCode=extract_ambiguous
    let pack_amb = pack_from_json(
        r#"{
          "schema": 2, "id": "sub.ocr.amb", "name": "AMB", "version": 1, "minEngine": 2,
          "apps": [{
            "packageNames": ["com.tencent.mm"],
            "scenes": [{ "id": "s_ocr", "name": "OCR" }],
            "rules": [{
              "id": "r1", "mode": "ocr", "scene": "s_ocr",
              "when": {},
              "steps": [
                { "op": "select", "as": "ln", "source": "ocr.lines", "anchor": { "ocr": "sameRowRight", "ref": 0 } },
                { "op": "extract", "as": "ord", "source": "value:ln", "kind": "digits", "params": { "minLen": 4, "maxLen": 16 }, "onMultiple": "reject", "required": true }
              ],
              "emit": { "type": "expense", "empty": true, "currency": "CNY", "timeFallback": "reject", "orderId": "{ord}" }
            }]
          }]
        }"#,
    );
    let lines_two_orders = vec![
        mk_line("交易单号", 0, 0, 80, 20, 900),
        mk_line("111122223333 和 444455556666", 100, 0, 320, 20, 900),
    ];
    let subs = [pack_amb];
    let cands = OcrCandidates {
        subscriptions: &subs,
        preferred_pack_id: None,
    };
    let input = OcrInput {
        package: "com.tencent.mm",
        version: VersionInfo::default(),
        lines: &lines_two_orders,
        now_ms: 1_760_000_000_000,
        utc_offset_ms: 28_800_000,
        hour: 10,
    };
    let (res, meta) = eval_ocr_candidates_internal(&input, &cands, &Overrides::empty());
    assert_eq!(res.unwrap_err(), OcrParseError::NoRule);
    assert_eq!(meta.ocr_error, Some(OcrParseError::NoRule));
    assert_eq!(meta.reason_code, Some(ReasonCode::ExtractAmbiguous));

    // validate stop + ocr:FailedPage 令牌 -> Err(FailedPage), reasonCode=stopped_by_rule, reasonText=null
    let pack_stop_tok = pack_from_json(
        r#"{
          "schema": 2, "id": "sub.ocr.stop", "name": "ST", "version": 1, "minEngine": 2,
          "apps": [{
            "packageNames": ["com.tencent.mm"],
            "scenes": [{ "id": "s_ocr", "name": "OCR" }],
            "rules": [
              {
                "id": "r_stop", "mode": "ocr", "scene": "s_ocr",
                "when": {},
                "steps": [{
                  "op": "validate",
                  "checks": [{ "kind": "present", "cond": { "source": "ocr.lines", "op": "contains", "text": "不会出现" } }],
                  "onFail": "stop",
                  "reason": "ocr:FailedPage"
                }],
                "emit": { "type": "expense", "empty": true, "currency": "CNY", "timeFallback": "reject" }
              },
              {
                "id": "r_next", "mode": "ocr", "scene": "s_ocr",
                "when": {},
                "steps": [],
                "emit": { "type": "expense", "empty": true, "currency": "CNY", "timeFallback": "reject" }
              }
            ]
          }]
        }"#,
    );
    let subs_tok = [pack_stop_tok];
    let cands_tok = OcrCandidates {
        subscriptions: &subs_tok,
        preferred_pack_id: None,
    };
    let (res_tok, meta_tok) = eval_ocr_candidates_internal(&input, &cands_tok, &Overrides::empty());
    assert_eq!(res_tok.unwrap_err(), OcrParseError::FailedPage);
    assert_eq!(meta_tok.outcome, "stopped");
    assert_eq!(meta_tok.ocr_error, Some(OcrParseError::FailedPage));
    assert_eq!(meta_tok.reason_code, Some(ReasonCode::StoppedByRule));
    assert_eq!(meta_tok.reason_text, None);

    // 禁用覆盖下返回小写 mode_disabled 且不切源
    let pack_blk = pack_from_json(
        r#"{
          "schema": 2, "id": "sub.ocr.blk", "name": "BLK", "version": 1, "minEngine": 2,
          "apps": [{
            "packageNames": ["com.tencent.mm"],
            "scenes": [{ "id": "s_blk", "name": "B" }],
            "rules": [{
              "id": "r_blk", "mode": "ocr", "scene": "s_blk",
              "when": {},
              "steps": [],
              "emit": { "type": "expense", "empty": true, "currency": "CNY", "timeFallback": "reject" }
            }]
          }]
        }"#,
    );
    let subs_blk = [pack_blk];
    let cands_blk = OcrCandidates {
        subscriptions: &subs_blk,
        preferred_pack_id: None,
    };
    let ov_mode_off = Overrides {
        loaded: true,
        apps: Vec::new(),
        scenes: vec![SceneOverride {
            pkg_spec: "com.tencent.mm".into(),
            scene_id: "s_blk".into(),
            enabled: Some(true),
            modes_off: vec![RuleMode::Ocr],
        }],
        version_groups: Vec::new(),
    };
    let (res_blk, meta_blk) = eval_ocr_candidates_internal(&input, &cands_blk, &ov_mode_off);
    assert_eq!(res_blk.unwrap_err(), OcrParseError::ModeDisabled);
    assert_eq!(meta_blk.outcome, "blocked");
    assert_eq!(meta_blk.reason_code, Some(ReasonCode::ModeDisabled));
    assert_eq!(
        crate::v2::ocr_error_diag_name(meta_blk.ocr_error.unwrap()),
        "mode_disabled"
    );
}

#[test]
fn v2_simulate_parity_notice_category_override_and_stop() {
    let pack = pack_from_json(
        r#"{
          "schema": 2, "id": "sub.notice.stop", "name": "NS", "version": 1, "minEngine": 2,
          "apps": [{
            "packageNames": ["com.tencent.mm"],
            "scenes": [{ "id": "wechat.pay_success", "name": "PS" }],
            "rules": [{
              "id": "r_n_stop", "mode": "notice", "scene": "wechat.pay_success",
              "when": { "source": "notice.texts", "op": "contains", "text": "阻断通知" },
              "steps": [{
                "op": "validate",
                "checks": [{ "kind": "present", "cond": { "source": "notice.texts", "op": "contains", "text": "不会出现" } }],
                "onFail": "stop",
                "reason": "通知阻断"
              }],
              "emit": { "type": "expense", "empty": true }
            }]
          }]
        }"#,
    );
    let rules = Ruleset {
        extra_ali_activities: Vec::new(),
        category_overrides: vec![("咖啡".into(), vec!["星巴克".into()])],
    };
    // 零订阅时兼容覆盖不含任何规则，公告文案不得产出草稿（ADR-0101）。
    let texts = vec![
        "微信支付".to_string(),
        "阻断通知 支付成功 12.00元".to_string(),
    ];
    let cands_no_sub = RuleCandidates {
        compat_rules: Some(&rules),
        subscriptions: &[],
        preferred_pack_id: None,
    };
    let (no_sub_out, no_sub_diag) = parse_notification_candidates_with_diag(
        "com.tencent.mm",
        &texts,
        1_760_000_000_000,
        12,
        VersionInfo::default(),
        &cands_no_sub,
        &Overrides::empty(),
    );
    assert_eq!(no_sub_out.page, PageKind::Unknown);
    assert!(no_sub_out.draft.is_none());
    assert_eq!(no_sub_diag.outcome, "no_match");
    assert_eq!(no_sub_diag.reason_code, Some(ReasonCode::NoRuleMatched));

    // 接入 v2 stop 包后必须返回 stopped，不得静默落成普通无规则。
    let subs = [pack];
    let cands = RuleCandidates {
        compat_rules: Some(&rules),
        subscriptions: &subs,
        preferred_pack_id: None,
    };
    let (out, diag) = parse_notification_candidates_with_diag(
        "com.tencent.mm",
        &texts,
        1_760_000_000_000,
        12,
        VersionInfo::default(),
        &cands,
        &Overrides::empty(),
    );
    assert_eq!(out.page, PageKind::Unknown);
    assert!(out.draft.is_none());
    assert_eq!(diag.outcome, "stopped");
    assert_eq!(diag.reason_code, Some(ReasonCode::StoppedByRule));
    assert_eq!(diag.reason_text.as_deref(), Some("通知阻断"));
}

#[test]
fn v2_simulate_parity_extra_activities_over_256_isolated_fail_closed() {
    let pack = pack_from_json(
        r#"{
          "schema": 2, "id": "sub.extra257", "name": "E", "version": 1, "minEngine": 2,
          "apps": [{
            "packageNames": ["com.eg.android.AlipayGphone"],
            "scenes": [{ "id": "s1", "name": "S1" }],
            "rules": [
              {
                "id": "r_dyn", "mode": "a11y", "scene": "s1",
                "when": { "source": "a11y.activity", "op": "in", "values": { "source": "a11y.extraActivities" } },
                "steps": [{ "op": "extract", "as": "amt", "source": "a11y.texts", "kind": "builtinMoney" }],
                "emit": { "type": "expense", "amount": "{amt}" }
              }
            ]
          }]
        }"#,
    );
    let subs = [pack];
    let rules = Ruleset {
        extra_ali_activities: (0..257).map(|i| format!("com.ali.Extra{i}")).collect(),
        category_overrides: Vec::new(),
    };
    let cands = RuleCandidates {
        compat_rules: Some(&rules),
        subscriptions: &subs,
        preferred_pack_id: None,
    };
    let texts = vec!["普通页面".to_string()];
    let (_, diag) = parse_a11y_candidates_with_diag(
        page_input("com.eg.android.AlipayGphone", &texts, 1_760_000_000_000),
        &cands,
        &Overrides::empty(),
    );
    assert!(diag.budget_exceeded);
    assert_eq!(diag.reason_code, Some(ReasonCode::BudgetExceeded));
}

#[test]
fn v2_simulate_parity_ocr_subscription_error_priority_b3() {
    // 1. 单一订阅 v2 pack：OCR 多金额歧义 → MultipleAmounts（ExtractAmbiguous）
    let pack_multi = pack_from_json(
        r#"{
          "schema": 2, "id": "sub.ocr.b3.multi", "name": "M", "version": 1, "minEngine": 2,
          "apps": [{
            "packageNames": ["com.tencent.mm"],
            "scenes": [{ "id": "s_ocr", "name": "OCR" }],
            "rules": [{
              "id": "r_m", "mode": "ocr", "scene": "s_ocr",
              "when": {},
              "steps": [
                { "op": "extract", "as": "amt", "source": "ocr.lines", "kind": "standaloneAmount" }
              ],
              "emit": { "type": "expense", "amount": "{amt.cents}", "currency": "CNY", "timeFallback": "reject" }
            }]
          }]
        }"#,
    );
    let lines_multi_failed = vec![
        mk_line("账单详情", 0, 0, 100, 20, 900),
        mk_line("支付失败", 0, 30, 100, 50, 900),
        mk_line("¥12.00", 0, 60, 100, 80, 900),
        mk_line("¥99.00", 0, 90, 100, 110, 900),
    ];
    let subs_m = [pack_multi];
    let cands_m = OcrCandidates {
        subscriptions: &subs_m,
        preferred_pack_id: None,
    };
    let in_m = OcrInput {
        package: "com.tencent.mm",
        version: VersionInfo::default(),
        lines: &lines_multi_failed,
        now_ms: 1_760_000_000_000,
        utc_offset_ms: 28_800_000,
        hour: 10,
    };
    let (res_m, meta_m) = eval_ocr_candidates_internal(&in_m, &cands_m, &Overrides::empty());
    assert_eq!(res_m.unwrap_err(), OcrParseError::MultipleAmounts);
    assert_eq!(meta_m.ocr_error, Some(OcrParseError::MultipleAmounts));
    assert_eq!(meta_m.reason_code, Some(ReasonCode::ExtractAmbiguous));

    // 2. 单一订阅 v2 pack：validate 失败 NoAmount → 保留 NoAmount（ValidationFailed）
    let pack_no_amt = pack_from_json(
        r#"{
          "schema": 2, "id": "sub.ocr.b3.noamt", "name": "NA", "version": 1, "minEngine": 2,
          "apps": [{
            "packageNames": ["com.tencent.mm"],
            "scenes": [{ "id": "s_ocr", "name": "OCR" }],
            "rules": [{
              "id": "r_na", "mode": "ocr", "scene": "s_ocr",
              "when": {},
              "steps": [{
                "op": "validate",
                "checks": [{ "kind": "present", "cond": { "source": "ocr.lines", "op": "contains", "text": "永不出现" } }],
                "onFail": "continue",
                "reason": "ocr:NoAmount"
              }],
              "emit": { "type": "expense", "empty": true, "currency": "CNY", "timeFallback": "reject" }
            }]
          }]
        }"#,
    );
    let lines_cur_amb = vec![
        mk_line("支付成功", 0, 0, 100, 20, 900),
        mk_line("当前状态", 0, 30, 100, 50, 900),
        mk_line("支付时间 2026-01-02 10:00:00", 0, 60, 220, 80, 900),
        mk_line("$12.00", 0, 90, 100, 110, 900),
    ];
    let subs_na = [pack_no_amt];
    let cands_na = OcrCandidates {
        subscriptions: &subs_na,
        preferred_pack_id: None,
    };
    let in_na = OcrInput {
        package: "com.tencent.mm",
        version: VersionInfo::default(),
        lines: &lines_cur_amb,
        now_ms: 1_760_000_000_000,
        utc_offset_ms: 28_800_000,
        hour: 10,
    };
    let (res_na, meta_na) = eval_ocr_candidates_internal(&in_na, &cands_na, &Overrides::empty());
    assert_eq!(res_na.unwrap_err(), OcrParseError::NoAmount);
    assert_eq!(meta_na.ocr_error, Some(OcrParseError::NoAmount));
    assert_eq!(meta_na.reason_code, Some(ReasonCode::ValidationFailed));
}

#[test]
fn v2_simulate_parity_ocr_priority6_first_failure_wins_same_and_cross_pack_b4() {
    let lines = vec![
        mk_line("交易单号", 0, 0, 80, 20, 900),
        mk_line("111122223333 和 444455556666", 100, 0, 320, 20, 900),
    ];
    let input = OcrInput {
        package: "com.tencent.mm",
        version: VersionInfo::default(),
        lines: &lines,
        now_ms: 1_760_000_000_000,
        utc_offset_ms: 28_800_000,
        hour: 10,
    };

    // 同包：规则 1 非金额 extract_ambiguous -> 规则 2 selector_missing => 保留首个 ExtractAmbiguous
    let same_pack = pack_from_json(
        r#"{
          "schema": 2, "id": "sub.ocr.b4.same", "name": "S", "version": 1, "minEngine": 2,
          "apps": [{
            "packageNames": ["com.tencent.mm"],
            "scenes": [{ "id": "s_ocr", "name": "OCR" }],
            "rules": [
              {
                "id": "r1_amb", "mode": "ocr", "scene": "s_ocr",
                "when": {},
                "steps": [
                  { "op": "select", "as": "ln", "source": "ocr.lines", "anchor": { "ocr": "sameRowRight", "ref": 0 } },
                  { "op": "extract", "as": "ord", "source": "value:ln", "kind": "digits", "params": { "minLen": 4, "maxLen": 16 }, "onMultiple": "reject", "required": true }
                ],
                "emit": { "type": "expense", "empty": true, "currency": "CNY", "timeFallback": "reject", "orderId": "{ord}" }
              },
              {
                "id": "r2_sel_miss", "mode": "ocr", "scene": "s_ocr",
                "when": {},
                "steps": [
                  { "op": "select", "as": "miss", "source": "ocr.lines", "anchor": { "at": 99 }, "required": true }
                ],
                "emit": { "type": "expense", "empty": true, "currency": "CNY", "timeFallback": "reject" }
              }
            ]
          }]
        }"#,
    );
    let subs_same = [same_pack];
    let cands_same = OcrCandidates {
        subscriptions: &subs_same,
        preferred_pack_id: None,
    };
    let (res_s, meta_s) = eval_ocr_candidates_internal(&input, &cands_same, &Overrides::empty());
    assert_eq!(res_s.unwrap_err(), OcrParseError::NoRule);
    assert_eq!(meta_s.reason_code, Some(ReasonCode::ExtractAmbiguous));

    // 跨包：pack1 非金额 extract_ambiguous -> pack2 selector_missing => 保留首个 ExtractAmbiguous
    let pack1 = pack_from_json(
        r#"{
          "schema": 2, "id": "sub.ocr.b4.p1", "name": "P1", "version": 1, "minEngine": 2,
          "apps": [{
            "packageNames": ["com.tencent.mm"],
            "scenes": [{ "id": "s_ocr", "name": "OCR" }],
            "rules": [{
              "id": "r1", "mode": "ocr", "scene": "s_ocr",
              "when": {},
              "steps": [
                { "op": "select", "as": "ln", "source": "ocr.lines", "anchor": { "ocr": "sameRowRight", "ref": 0 } },
                { "op": "extract", "as": "ord", "source": "value:ln", "kind": "digits", "params": { "minLen": 4, "maxLen": 16 }, "onMultiple": "reject", "required": true }
              ],
              "emit": { "type": "expense", "empty": true, "currency": "CNY", "timeFallback": "reject", "orderId": "{ord}" }
            }]
          }]
        }"#,
    );
    let pack2 = pack_from_json(
        r#"{
          "schema": 2, "id": "sub.ocr.b4.p2", "name": "P2", "version": 1, "minEngine": 2,
          "apps": [{
            "packageNames": ["com.tencent.mm"],
            "scenes": [{ "id": "s_ocr", "name": "OCR" }],
            "rules": [{
              "id": "r2", "mode": "ocr", "scene": "s_ocr",
              "when": {},
              "steps": [
                { "op": "select", "as": "miss", "source": "ocr.lines", "anchor": { "at": 99 }, "required": true }
              ],
              "emit": { "type": "expense", "empty": true, "currency": "CNY", "timeFallback": "reject" }
            }]
          }]
        }"#,
    );
    let subs_cross = [pack1, pack2];
    let cands_cross = OcrCandidates {
        subscriptions: &subs_cross,
        preferred_pack_id: Some("sub.ocr.b4.p1"),
    };
    let (res_c, meta_c) = eval_ocr_candidates_internal(&input, &cands_cross, &Overrides::empty());
    assert_eq!(res_c.unwrap_err(), OcrParseError::NoRule);
    assert_eq!(meta_c.reason_code, Some(ReasonCode::ExtractAmbiguous));
}

#[test]
fn v2_simulate_parity_cross_pack_event_budget_exhausted_skips_rest_b1_b5() {
    fn build_heavy_pack(id: &str, mode: &str, src: &str) -> V1RulePack {
        let mut atoms = Vec::with_capacity(16);
        for _ in 0..15 {
            atoms.push(format!(
                r#"{{ "source": "{src}", "op": "contains", "text": "HIT_MARKER" }}"#
            ));
        }
        atoms.push(format!(
            r#"{{ "source": "{src}", "op": "absentContains", "text": "HIT_MARKER" }}"#
        ));
        let all_json = atoms.join(",");
        let mut rules = Vec::with_capacity(10);
        for ri in 0..10 {
            rules.push(format!(
                r#"{{ "id": "r{ri}", "mode": "{mode}", "scene": "s1", "when": {{ "all": [{all_json}] }}, "steps": [], "emit": {{ "type": "expense", "empty": true }} }}"#
            ));
        }
        let json = format!(
            r#"{{
              "schema": 2, "id": "{id}", "name": "{id}", "version": 1, "minEngine": 2,
              "apps": [{{
                "packageNames": ["com.tencent.mm"],
                "scenes": [{{ "id": "s1", "name": "S1" }}],
                "rules": [{}]
              }}]
            }}"#,
            rules.join(",")
        );
        pack_from_json(&json)
    }

    // 1. 直接验证单 Budget：begin_pack 重置 pack_used，event_used 跨包单调累加至 470_400（5 × 94_080），第 6 包触发 Event 耗尽
    let packs: Vec<V1RulePack> = (0..6)
        .map(|i| build_heavy_pack(&format!("sub.heavy.a.{i}"), "a11y", "a11y.texts"))
        .collect();
    let mut a11y_texts: Vec<String> = (0..587).map(|i| format!("噪声{i}")).collect();
    a11y_texts.push("HIT_MARKER".into());
    // 叠加典型支付成功文本（历史 parity：耗尽后即使页面看似支付成功也不得回退造草稿）
    a11y_texts[0] = "支付成功".into();
    a11y_texts[1] = "完成".into();
    a11y_texts[2] = "¥25.00".into();

    let mut b = crate::v2::Budget::new_event();
    let pi = page_input("com.tencent.mm", &a11y_texts, 1_760_000_000_000);
    for (i, p) in packs.iter().take(5).enumerate() {
        b.begin_pack();
        assert_eq!(b.pack_used, 0);
        let (out, tr) = crate::v2::eval_a11y_with_trace(
            p.v2.as_deref().unwrap(),
            &pi,
            &[],
            &Overrides::empty(),
            &mut b,
        );
        assert_eq!(out, crate::v2::EvalOutcome::Continue);
        assert_eq!(b.pack_used, 94_080);
        assert_eq!(b.event_used, (i as u32 + 1) * 94_080);
        assert!(!b.exceeded_any);
        assert!(tr
            .diag_events
            .iter()
            .all(|e| e.budget_scope != Some(crate::v2::BudgetScope::Event)));
    }
    b.begin_pack();
    assert_eq!(b.pack_used, 0);
    let (_, tr6) = crate::v2::eval_a11y_with_trace(
        packs[5].v2.as_deref().unwrap(),
        &pi,
        &[],
        &Overrides::empty(),
        &mut b,
    );
    assert!(b.exceeded_any);
    assert!(tr6
        .diag_events
        .iter()
        .any(|e| e.budget_scope == Some(crate::v2::BudgetScope::Event)));

    // 2. B1 公共入口验证（a11y）：Event 耗尽后跳过余下包，候选入口不产草稿、不回退任何规则来源。
    let compat = Ruleset::builtin();
    let cands_no_sub = RuleCandidates {
        compat_rules: Some(&compat),
        subscriptions: &[],
        preferred_pack_id: None,
    };
    let (out_no_sub, diag_no_sub) =
        parse_a11y_candidates_with_diag(pi, &cands_no_sub, &Overrides::empty());
    assert_eq!(out_no_sub.page, PageKind::Unknown);
    assert!(out_no_sub.draft.is_none());
    assert_eq!(diag_no_sub.reason_code, Some(ReasonCode::NoRuleMatched));
    let cands_a11y = RuleCandidates {
        compat_rules: Some(&compat),
        subscriptions: &packs,
        preferred_pack_id: None,
    };
    let (out_a, diag_a) = parse_a11y_candidates_with_diag(
        page_input("com.tencent.mm", &a11y_texts, 1_760_000_000_000),
        &cands_a11y,
        &Overrides::empty(),
    );
    assert_eq!(out_a.page, PageKind::Unknown);
    assert!(out_a.draft.is_none());
    assert!(diag_a.budget_exceeded);
    assert_eq!(diag_a.reason_code, Some(ReasonCode::BudgetExceeded));

    // 3. B1 公共入口验证（notice）：Event 耗尽后跳过余下包，候选入口不产草稿、不回退任何规则来源。
    let n_packs: Vec<V1RulePack> = (0..6)
        .map(|i| build_heavy_pack(&format!("sub.heavy.n.{i}"), "notice", "notice.texts"))
        .collect();
    let mut n_texts: Vec<String> = (0..587).map(|i| format!("噪声{i}")).collect();
    n_texts[0] = "微信支付".into();
    n_texts[1] = "支付成功 12.00元".into();
    n_texts.push("HIT_MARKER".into());

    let (out_no_sub, diag_no_sub) = parse_notification_candidates_with_diag(
        "com.tencent.mm",
        &n_texts,
        1_760_000_000_000,
        12,
        VersionInfo::default(),
        &cands_no_sub,
        &Overrides::empty(),
    );
    assert_eq!(out_no_sub.page, PageKind::Unknown);
    assert!(out_no_sub.draft.is_none());
    assert_eq!(diag_no_sub.reason_code, Some(ReasonCode::NoRuleMatched));
    let cands_n = RuleCandidates {
        compat_rules: Some(&compat),
        subscriptions: &n_packs,
        preferred_pack_id: None,
    };
    let (out_n, diag_n) = parse_notification_candidates_with_diag(
        "com.tencent.mm",
        &n_texts,
        1_760_000_000_000,
        12,
        VersionInfo::default(),
        &cands_n,
        &Overrides::empty(),
    );
    assert_eq!(out_n.page, PageKind::Unknown);
    assert!(out_n.draft.is_none());
    assert!(diag_n.budget_exceeded);
    assert_eq!(diag_n.reason_code, Some(ReasonCode::BudgetExceeded));
}

fn sim_json_str(value: &str) -> JsonValue {
    JsonValue::String(value.to_string())
}

fn sim_json_opt(value: Option<&str>) -> JsonValue {
    value.map_or(JsonValue::Null, sim_json_str)
}

fn sim_json_hint(value: Option<&str>) -> JsonValue {
    match value {
        Some(text) if !text.is_empty() => sim_json_str(text),
        _ => JsonValue::Null,
    }
}

fn sim_json_num(value: i64) -> JsonValue {
    JsonValue::Number(value.to_string())
}

fn sim_json_obj(entries: Vec<(&str, JsonValue)>) -> JsonValue {
    JsonValue::Object(
        entries
            .into_iter()
            .map(|(key, value)| (key.to_string(), value))
            .collect(),
    )
}

fn sim_page_name(outcome: &str, page: PageKind) -> &'static str {
    match page {
        PageKind::PaySuccess => "PaySuccess",
        PageKind::ReceiveSuccess => "ReceiveSuccess",
        PageKind::TransferSuccess => "TransferSuccess",
        PageKind::BillDetail => "BillDetail",
        PageKind::Unknown if outcome == "matched" || outcome == "blocked" => "Unknown",
        PageKind::Unknown => "None",
    }
}

fn sim_draft_json(out: &crate::ParseOutcome, currency: Option<&str>) -> JsonValue {
    let Some(draft) = out.draft.as_ref() else {
        return JsonValue::Null;
    };
    let kind = match draft.kind {
        BillKind::Expense => "expense",
        BillKind::Income => "income",
        BillKind::Transfer => "transfer",
    };
    sim_json_obj(vec![
        ("kind", sim_json_str(kind)),
        ("amountCents", sim_json_num(draft.amount)),
        ("occurredAtMs", sim_json_num(draft.occurred_at)),
        ("note", sim_json_str(&draft.note)),
        (
            "merchant",
            sim_json_str(out.merchant.as_deref().unwrap_or("")),
        ),
        (
            "accountName",
            sim_json_str(out.account_name.as_deref().unwrap_or("")),
        ),
        (
            "targetAccountName",
            sim_json_str(out.target_account_name.as_deref().unwrap_or("")),
        ),
        (
            "categoryName",
            sim_json_str(out.category_name.as_deref().unwrap_or("")),
        ),
        ("orderId", sim_json_opt(out.order_id.as_deref())),
        ("currency", sim_json_opt(currency)),
        ("source", sim_json_str(&draft.source)),
    ])
}

fn sim_hints_json(out: &crate::ParseOutcome) -> JsonValue {
    sim_json_obj(vec![
        ("merchant", sim_json_hint(out.merchant.as_deref())),
        ("accountName", sim_json_hint(out.account_name.as_deref())),
        (
            "targetAccountName",
            sim_json_hint(out.target_account_name.as_deref()),
        ),
        ("categoryName", sim_json_hint(out.category_name.as_deref())),
        ("orderId", sim_json_hint(out.order_id.as_deref())),
    ])
}

fn sim_non_ocr_output(out: &crate::ParseOutcome, diag: &crate::V2EventDiag) -> JsonValue {
    let draft = if diag.outcome == "matched" {
        sim_draft_json(out, None)
    } else {
        JsonValue::Null
    };
    let hints = match diag.outcome {
        "matched" if out.draft.is_none() => sim_hints_json(out),
        "blocked" => sim_hints_json(out),
        _ => JsonValue::Null,
    };
    sim_json_obj(vec![
        ("outcome", sim_json_str(diag.outcome)),
        (
            "matchedPackId",
            sim_json_opt(diag.matched_pack_id.as_deref()),
        ),
        (
            "matchedRuleId",
            sim_json_opt(diag.matched_rule_id.as_deref()),
        ),
        ("sceneId", sim_json_opt(diag.scene_id.as_deref())),
        ("page", sim_json_str(sim_page_name(diag.outcome, diag.page))),
        (
            "blocked",
            diag.blocked
                .map_or(JsonValue::Null, |block| sim_json_str(block.as_str())),
        ),
        ("versionUnknown", JsonValue::Bool(diag.version_unknown)),
        ("draft", draft),
        ("hints", hints),
        ("ocrDiag", JsonValue::Null),
        (
            "reasonCode",
            diag.reason_code
                .map_or(JsonValue::Null, |code| sim_json_str(code.as_str())),
        ),
        ("reasonText", sim_json_opt(diag.reason_text.as_deref())),
        ("budgetExceeded", JsonValue::Bool(diag.budget_exceeded)),
    ])
}

fn sim_ocr_diag_json(meta: &crate::ocr::V2OcrEventMeta) -> JsonValue {
    sim_json_obj(vec![
        (
            "minConfPermille",
            sim_json_num(i64::from(meta.min_conf_permille)),
        ),
        ("lowConfidence", JsonValue::Bool(meta.low_confidence)),
        ("ruleId", sim_json_opt(meta.matched_rule_id.as_deref())),
        (
            "error",
            meta.ocr_error.map_or(JsonValue::Null, |err| {
                sim_json_str(crate::v2::ocr_error_diag_name(err))
            }),
        ),
    ])
}

fn sim_ocr_output(
    result: &Result<crate::ocr::OcrParsedWithDiag, OcrParseError>,
    meta: &crate::ocr::V2OcrEventMeta,
    page: PageKind,
) -> JsonValue {
    let parsed = result.as_ref().ok();
    let outcome = parsed.map(|item| &item.parsed.outcome);
    let currency = parsed.map(|item| item.parsed.currency.as_str());
    let draft = if meta.outcome == "matched" {
        outcome.map_or(JsonValue::Null, |out| sim_draft_json(out, currency))
    } else {
        JsonValue::Null
    };
    let hints = match (meta.outcome, outcome) {
        ("matched", Some(out)) if out.draft.is_none() => sim_hints_json(out),
        _ => JsonValue::Null,
    };
    sim_json_obj(vec![
        ("outcome", sim_json_str(meta.outcome)),
        (
            "matchedPackId",
            sim_json_opt(meta.matched_pack_id.as_deref()),
        ),
        (
            "matchedRuleId",
            sim_json_opt(meta.matched_rule_id.as_deref()),
        ),
        ("sceneId", sim_json_opt(meta.scene_id.as_deref())),
        ("page", sim_json_str(sim_page_name(meta.outcome, page))),
        (
            "blocked",
            meta.blocked
                .map_or(JsonValue::Null, |block| sim_json_str(block.as_str())),
        ),
        ("versionUnknown", JsonValue::Bool(meta.version_unknown)),
        ("draft", draft),
        ("hints", hints),
        ("ocrDiag", sim_ocr_diag_json(meta)),
        (
            "reasonCode",
            meta.reason_code
                .map_or(JsonValue::Null, |code| sim_json_str(code.as_str())),
        ),
        ("reasonText", sim_json_opt(meta.reason_text.as_deref())),
        ("budgetExceeded", JsonValue::Bool(meta.budget_exceeded)),
    ])
}

struct SimFixture {
    mode: String,
    package: String,
    activity: String,
    version_name: String,
    version_code: i64,
    now_ms: i64,
    texts: Vec<String>,
    lines: Vec<OcrLine>,
    hour: u32,
    utc_offset_ms: i64,
    extra_ali_activities: Vec<String>,
}

fn sim_req_str(value: &JsonValue, key: &str, case_id: &str) -> String {
    value
        .get(key)
        .and_then(JsonValue::as_str)
        .unwrap_or_else(|| panic!("{case_id}: missing string fixture.{key}"))
        .to_string()
}

fn sim_req_i64(value: &JsonValue, key: &str, case_id: &str) -> i64 {
    value
        .get(key)
        .and_then(JsonValue::as_i64)
        .unwrap_or_else(|| panic!("{case_id}: missing integer fixture.{key}"))
}

fn sim_string_array(value: Option<&JsonValue>, field: &str, case_id: &str) -> Vec<String> {
    let Some(value) = value else {
        return Vec::new();
    };
    if matches!(value, JsonValue::Null) {
        return Vec::new();
    }
    value
        .as_array()
        .unwrap_or_else(|| panic!("{case_id}: {field} must be array"))
        .iter()
        .map(|item| {
            item.as_str()
                .unwrap_or_else(|| panic!("{case_id}: {field} must contain strings"))
                .to_string()
        })
        .collect()
}

fn sim_parse_fixture(value: &JsonValue, case_id: &str) -> SimFixture {
    let mode = sim_req_str(value, "mode", case_id);
    let package = sim_req_str(value, "package", case_id);
    let activity = value
        .get("activity")
        .and_then(JsonValue::as_str)
        .unwrap_or("")
        .to_string();
    let version_name = value
        .get("versionName")
        .and_then(JsonValue::as_str)
        .unwrap_or("")
        .to_string();
    let version_code = value
        .get("versionCode")
        .and_then(JsonValue::as_i64)
        .unwrap_or(-1);
    let now_ms = sim_req_i64(value, "nowMs", case_id);
    let hour_raw = sim_req_i64(value, "hour", case_id);
    let hour = u32::try_from(hour_raw)
        .ok()
        .filter(|h| *h <= 23)
        .unwrap_or_else(|| panic!("{case_id}: fixture.hour out of range"));
    let utc_offset_ms = value
        .get("utcOffsetMs")
        .and_then(JsonValue::as_i64)
        .unwrap_or(0);
    let texts = sim_string_array(value.get("texts"), "fixture.texts", case_id);
    let mut lines = Vec::new();
    if let Some(items) = value.get("lines").and_then(JsonValue::as_array) {
        for (index, item) in items.iter().enumerate() {
            let field = format!("fixture.lines[{index}]");
            let text = item
                .get("text")
                .and_then(JsonValue::as_str)
                .unwrap_or_else(|| panic!("{case_id}: {field}.text missing"));
            let int = |key: &str| -> i32 {
                let raw = item
                    .get(key)
                    .and_then(JsonValue::as_i64)
                    .unwrap_or_else(|| panic!("{case_id}: {field}.{key} missing"));
                let clamped = if key == "confPermille" {
                    raw.clamp(0, 1000)
                } else {
                    raw.clamp(-COORD_CLAMP, COORD_CLAMP)
                };
                i32::try_from(clamped)
                    .unwrap_or_else(|_| panic!("{case_id}: {field}.{key} out of range"))
            };
            lines.push(OcrLine {
                text: text.to_string(),
                left: int("left"),
                top: int("top"),
                right: int("right"),
                bottom: int("bottom"),
                conf_permille: int("confPermille"),
            });
        }
    }
    let extra_ali_activities = sim_string_array(
        value.get("extraAliActivities"),
        "fixture.extraAliActivities",
        case_id,
    );
    SimFixture {
        mode,
        package,
        activity,
        version_name,
        version_code,
        now_ms,
        texts,
        lines,
        hour,
        utc_offset_ms,
        extra_ali_activities,
    }
}

fn sim_parse_overrides(value: Option<&JsonValue>) -> Overrides {
    let mut out = Overrides::empty();
    let Some(JsonValue::Object(entries)) = value else {
        return out;
    };
    if entries.is_empty() {
        return out;
    }
    out.loaded = true;
    for (key, value) in entries {
        match key.as_str() {
            "ignoreVersionPackages" => {
                if let Some(items) = value.as_array() {
                    for item in items {
                        if let Some(pkg) = item.as_str() {
                            out.apps.push(AppOverride {
                                pkg_spec: pkg.to_string(),
                                ignore_version: true,
                            });
                        }
                    }
                }
            }
            "versionGroups" => {
                if let Some(groups) = value.as_object() {
                    for (app_key, group) in groups {
                        if let Some(group_id) = group.as_str() {
                            out.version_groups.push(VersionGroupOverride {
                                app_key: app_key.clone(),
                                group_id: group_id.to_string(),
                            });
                        }
                    }
                }
            }
            "scenes" => {
                if let Some(packages) = value.as_object() {
                    for (pkg, scene_map) in packages {
                        let Some(scene_entries) = scene_map.as_object() else {
                            continue;
                        };
                        for (scene_id, entry) in scene_entries {
                            let enabled = entry.get("enabled").and_then(JsonValue::as_bool);
                            let modes_off = entry
                                .get("modesOff")
                                .and_then(JsonValue::as_array)
                                .map(|items| {
                                    items
                                        .iter()
                                        .filter_map(JsonValue::as_str)
                                        .filter_map(RuleMode::parse_str)
                                        .collect()
                                })
                                .unwrap_or_default();
                            out.scenes.push(SceneOverride {
                                pkg_spec: pkg.clone(),
                                scene_id: scene_id.clone(),
                                enabled,
                                modes_off,
                            });
                        }
                    }
                }
            }
            _ => {}
        }
    }
    out
}

struct SimRuleset {
    extra_ali_activities: Vec<String>,
    category_overrides: Vec<(String, Vec<String>)>,
}

fn sim_parse_ruleset(value: Option<&JsonValue>) -> SimRuleset {
    let mut out = SimRuleset {
        extra_ali_activities: Vec::new(),
        category_overrides: Vec::new(),
    };
    let Some(JsonValue::Object(entries)) = value else {
        return out;
    };
    for (key, value) in entries {
        match key.as_str() {
            "extraAliActivities" => {
                if let Some(items) = value.as_array() {
                    out.extra_ali_activities = items
                        .iter()
                        .filter_map(JsonValue::as_str)
                        .map(str::to_string)
                        .collect();
                }
            }
            "categoryOverrides" => {
                if let Some(items) = value.as_object() {
                    for (category, keywords) in items {
                        let keywords = keywords
                            .as_array()
                            .map(|list| {
                                list.iter()
                                    .filter_map(JsonValue::as_str)
                                    .map(str::to_string)
                                    .collect()
                            })
                            .unwrap_or_default();
                        out.category_overrides.push((category.clone(), keywords));
                    }
                } else if let Some(items) = value.as_array() {
                    for item in items {
                        let Some(pair) = item.as_array() else {
                            continue;
                        };
                        if pair.len() != 2 {
                            continue;
                        }
                        let Some(category) = pair[0].as_str() else {
                            continue;
                        };
                        let keywords = pair[1]
                            .as_array()
                            .map(|list| {
                                list.iter()
                                    .filter_map(JsonValue::as_str)
                                    .map(str::to_string)
                                    .collect()
                            })
                            .unwrap_or_default();
                        out.category_overrides
                            .push((category.to_string(), keywords));
                    }
                }
            }
            _ => {}
        }
    }
    out
}

fn sim_compile_packs(case: &JsonValue, case_id: &str, preferred: Option<&str>) -> Vec<V1RulePack> {
    let entries = case
        .get("packs")
        .and_then(JsonValue::as_array)
        .unwrap_or_else(|| panic!("{case_id}: packs must be array"));
    let mut preferred_entries: Vec<(i64, V1RulePack)> = Vec::new();
    let mut rest: Vec<(i64, V1RulePack)> = Vec::new();
    for item in entries {
        let imported = item
            .get("importedAtMs")
            .and_then(JsonValue::as_i64)
            .unwrap_or(0);
        let pack_value = item
            .get("pack")
            .unwrap_or_else(|| panic!("{case_id}: pack missing"));
        let compiled = compile_pack(pack_value)
            .unwrap_or_else(|err| panic!("{case_id}: pack compile failed: {err}"));
        let pack_id = compiled.id.clone();
        if preferred == Some(pack_id.as_str()) {
            preferred_entries.push((imported, compiled));
        } else {
            rest.push((imported, compiled));
        }
    }
    rest.sort_by(|left, right| (left.0, left.1.id.as_str()).cmp(&(right.0, right.1.id.as_str())));
    preferred_entries.extend(rest);
    preferred_entries
        .into_iter()
        .map(|(_, pack)| pack)
        .collect()
}

fn sim_combined_extra(ruleset: &SimRuleset, fixture: &SimFixture) -> Vec<String> {
    let mut combined = ruleset.extra_ali_activities.clone();
    for item in &fixture.extra_ali_activities {
        if !combined.contains(item) {
            combined.push(item.clone());
        }
    }
    combined
}

fn sim_rust_case(case: &JsonValue, case_id: &str) -> JsonValue {
    let fixture_value = case
        .get("fixture")
        .unwrap_or_else(|| panic!("{case_id}: fixture missing"));
    let fixture = sim_parse_fixture(fixture_value, case_id);
    let overrides = sim_parse_overrides(case.get("overrides"));
    let ruleset = sim_parse_ruleset(case.get("ruleset"));
    let preferred = case.get("preferredPackId").and_then(JsonValue::as_str);
    let packs = sim_compile_packs(case, case_id, preferred);
    let extra_activities = sim_combined_extra(&ruleset, &fixture);
    let version = VersionInfo::normalized(
        Some(fixture.version_name.as_str()),
        Some(fixture.version_code),
    );

    match fixture.mode.as_str() {
        "a11y" => {
            let candidates = RuleCandidates {
                compat_rules: None,
                subscriptions: &packs,
                preferred_pack_id: preferred,
            };
            let input = PageInput {
                package: &fixture.package,
                activity: &fixture.activity,
                version,
                texts: &fixture.texts,
                now_ms: fixture.now_ms,
                utc_offset_ms: fixture.utc_offset_ms,
                hour: fixture.hour,
                extra_ali_activities: &extra_activities,
            };
            let (out, diag) = parse_a11y_candidates_with_diag(input, &candidates, &overrides);
            if !ruleset.category_overrides.is_empty()
                && diag.outcome != "no_match"
                && diag.outcome != "stopped"
            {
                let category_rules = Ruleset {
                    extra_ali_activities: ruleset.extra_ali_activities.clone(),
                    category_overrides: ruleset.category_overrides.clone(),
                };
                let candidates = RuleCandidates {
                    compat_rules: Some(&category_rules),
                    subscriptions: &packs,
                    preferred_pack_id: preferred,
                };
                let input = PageInput {
                    package: &fixture.package,
                    activity: &fixture.activity,
                    version,
                    texts: &fixture.texts,
                    now_ms: fixture.now_ms,
                    utc_offset_ms: fixture.utc_offset_ms,
                    hour: fixture.hour,
                    extra_ali_activities: &extra_activities,
                };
                let (out, diag) = parse_a11y_candidates_with_diag(input, &candidates, &overrides);
                sim_non_ocr_output(&out, &diag)
            } else {
                sim_non_ocr_output(&out, &diag)
            }
        }
        "notice" => {
            let candidates = RuleCandidates {
                compat_rules: None,
                subscriptions: &packs,
                preferred_pack_id: preferred,
            };
            let (out, diag) = parse_notification_candidates_with_diag(
                &fixture.package,
                &fixture.texts,
                fixture.now_ms,
                fixture.hour,
                version,
                &candidates,
                &overrides,
            );
            if !ruleset.category_overrides.is_empty()
                && diag.outcome != "no_match"
                && diag.outcome != "stopped"
            {
                let category_rules = Ruleset {
                    extra_ali_activities: ruleset.extra_ali_activities.clone(),
                    category_overrides: ruleset.category_overrides.clone(),
                };
                let candidates = RuleCandidates {
                    compat_rules: Some(&category_rules),
                    subscriptions: &packs,
                    preferred_pack_id: preferred,
                };
                let (out, diag) = parse_notification_candidates_with_diag(
                    &fixture.package,
                    &fixture.texts,
                    fixture.now_ms,
                    fixture.hour,
                    version,
                    &candidates,
                    &overrides,
                );
                sim_non_ocr_output(&out, &diag)
            } else {
                sim_non_ocr_output(&out, &diag)
            }
        }
        "ocr" => {
            let candidates = OcrCandidates {
                subscriptions: &packs,
                preferred_pack_id: preferred,
            };
            let input = OcrInput {
                package: &fixture.package,
                version,
                lines: &fixture.lines,
                now_ms: fixture.now_ms,
                utc_offset_ms: fixture.utc_offset_ms,
                hour: fixture.hour,
            };
            let (result, meta) = eval_ocr_candidates_internal(&input, &candidates, &overrides);
            let page = if meta.outcome == "blocked" {
                let (unblocked, _) =
                    eval_ocr_candidates_internal(&input, &candidates, &Overrides::empty());
                unblocked
                    .ok()
                    .map_or(PageKind::Unknown, |parsed| parsed.parsed.outcome.page)
            } else {
                result
                    .as_ref()
                    .ok()
                    .map_or(PageKind::Unknown, |parsed| parsed.parsed.outcome.page)
            };
            sim_ocr_output(&result, &meta, page)
        }
        other => panic!("{case_id}: unsupported fixture.mode {other}"),
    }
}

fn sim_json_escape(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    for ch in text.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            value => out.push(value),
        }
    }
    out
}

fn sim_json_serialize(value: &JsonValue) -> String {
    match value {
        JsonValue::Null => "null".to_string(),
        JsonValue::Bool(flag) => flag.to_string(),
        JsonValue::Number(raw) => raw.clone(),
        JsonValue::String(text) => format!("\"{}\"", sim_json_escape(text)),
        JsonValue::Array(items) => {
            let parts: Vec<String> = items.iter().map(sim_json_serialize).collect();
            format!("[{}]", parts.join(","))
        }
        JsonValue::Object(entries) => {
            let parts: Vec<String> = entries
                .iter()
                .map(|(key, item)| {
                    format!("\"{}\":{}", sim_json_escape(key), sim_json_serialize(item))
                })
                .collect();
            format!("{{{}}}", parts.join(","))
        }
    }
}

fn sim_strict_mismatch(expected: &JsonValue, actual: &JsonValue, path: &str) -> Option<String> {
    match (expected, actual) {
        (JsonValue::Null, JsonValue::Null) => None,
        (JsonValue::Bool(left), JsonValue::Bool(right)) if left == right => None,
        (JsonValue::String(left), JsonValue::String(right)) if left == right => None,
        (JsonValue::Number(left), JsonValue::Number(right)) => {
            if left == right
                || (expected.as_i64().is_some() && expected.as_i64() == actual.as_i64())
            {
                None
            } else {
                Some(format!("{path}: expected={left}, actual={right}"))
            }
        }
        (JsonValue::Array(left), JsonValue::Array(right)) => {
            if left.len() != right.len() {
                return Some(format!(
                    "{path}: array length expected={}, actual={}",
                    left.len(),
                    right.len()
                ));
            }
            for (index, (left_item, right_item)) in left.iter().zip(right).enumerate() {
                let item_path = format!("{path}[{index}]");
                if let Some(diff) = sim_strict_mismatch(left_item, right_item, &item_path) {
                    return Some(diff);
                }
            }
            None
        }
        (JsonValue::Object(left), JsonValue::Object(right)) => {
            let left_map: BTreeMap<&str, &JsonValue> = left
                .iter()
                .map(|(key, value)| (key.as_str(), value))
                .collect();
            let right_map: BTreeMap<&str, &JsonValue> = right
                .iter()
                .map(|(key, value)| (key.as_str(), value))
                .collect();
            if left_map.keys().collect::<Vec<_>>() != right_map.keys().collect::<Vec<_>>() {
                return Some(format!(
                    "{path}: object keys differ expected={:?}, actual={:?}",
                    left_map.keys().collect::<Vec<_>>(),
                    right_map.keys().collect::<Vec<_>>()
                ));
            }
            for (key, left_value) in &left_map {
                let right_value = right_map
                    .get(key)
                    .unwrap_or_else(|| panic!("key set checked above"));
                let child_path = format!("{path}.{key}");
                if let Some(diff) = sim_strict_mismatch(left_value, right_value, &child_path) {
                    return Some(diff);
                }
            }
            None
        }
        _ => Some(format!(
            "{path}: expected={}, actual={}",
            sim_json_serialize(expected),
            sim_json_serialize(actual)
        )),
    }
}

fn sim_load_vectors() -> JsonValue {
    let path = concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../docs/rules/v2/test-vectors/simulate-cases.json"
    );
    let raw = fs::read_to_string(path).expect("read simulate-cases.json");
    assert!(
        raw.len() <= v1json::MAX_JSON_BYTES,
        "simulate-cases.json must stay within strict JSON byte limit"
    );
    let doc = v1json::parse_fixture(&raw).expect("parse simulate-cases.json");
    assert_eq!(doc.get("vectorSchema").and_then(JsonValue::as_i64), Some(2));
    assert_eq!(
        doc.get("suite").and_then(JsonValue::as_str),
        Some("simulate")
    );
    assert_eq!(
        doc.get("spec").and_then(JsonValue::as_str),
        Some("rule-pack-v2")
    );
    doc
}

#[test]
fn v2_simulate_parity_vectors() {
    let doc = sim_load_vectors();
    let cases = doc
        .get("cases")
        .and_then(JsonValue::as_array)
        .expect("cases array");
    assert_eq!(cases.len(), 202, "simulate cases must be 202");
    let mut seen = BTreeSet::new();
    let mut failures = Vec::new();
    let mut rows = Vec::with_capacity(cases.len());
    for case in cases {
        let case_id = case.get("id").and_then(JsonValue::as_str).expect("case.id");
        assert!(
            seen.insert(case_id.to_string()),
            "duplicate case id: {case_id}"
        );
        let actual = sim_rust_case(case, case_id);
        let expected = case
            .get("expect")
            .unwrap_or_else(|| panic!("{case_id}: missing expect"));
        if let Some(diff) = sim_strict_mismatch(expected, &actual, "$") {
            failures.push(format!("{case_id}: {diff}"));
        }
        rows.push(sim_json_obj(vec![
            ("id", sim_json_str(case_id)),
            ("result", actual),
        ]));
    }
    if let Ok(dump_path) = std::env::var("RSTAR_V2_SIM_PARITY_DUMP") {
        let body = sim_json_serialize(&JsonValue::Array(rows));
        fs::write(dump_path, format!("{body}\n")).expect("write simulate parity dump");
    }
    assert!(
        failures.is_empty(),
        "v2 simulate parity failures ({}):\n{}",
        failures.len(),
        failures.join("\n")
    );
}

#[test]
fn v2_simulate_parity_budget_and_trace_gates() {
    let mut budget = crate::v2::Budget::new_event();
    assert_eq!(
        budget.charge(crate::v2::BUDGET_RULE + 1),
        Err(crate::v2::BudgetScope::Rule)
    );
    let mut pack_budget = crate::v2::Budget::new_event();
    assert_eq!(
        pack_budget.charge(crate::v2::BUDGET_PACK + 1),
        Err(crate::v2::BudgetScope::Pack)
    );
    let mut event_budget = crate::v2::Budget::new_event();
    assert_eq!(
        event_budget.charge(crate::v2::BUDGET_EVENT + 1),
        Err(crate::v2::BudgetScope::Event)
    );
    assert!(event_budget.exceeded_any);

    let doc = sim_load_vectors();
    let cases = doc
        .get("cases")
        .and_then(JsonValue::as_array)
        .expect("cases array");
    let mut seen_categories = BTreeSet::new();
    for case in cases {
        let category = case
            .get("category")
            .and_then(JsonValue::as_str)
            .unwrap_or("");
        if !category.starts_with("budget") && !category.starts_with("trace") {
            continue;
        }
        let case_id = case.get("id").and_then(JsonValue::as_str).expect("case.id");
        seen_categories.insert(category.to_string());
        let actual = sim_rust_case(case, case_id);
        let expected = case
            .get("expect")
            .unwrap_or_else(|| panic!("{case_id}: missing expect"));
        assert_eq!(
            sim_strict_mismatch(expected, &actual, "$"),
            None,
            "budget/trace vector mismatch: {case_id}"
        );
    }
    for required in [
        "budget-rule",
        "budget-pack",
        "budget-event",
        "budget-take-all",
        "budget-extra-activities",
        "trace-reason",
        "trace-budget",
    ] {
        assert!(
            seen_categories.contains(required),
            "missing budget/trace vector category {required}"
        );
    }
}
