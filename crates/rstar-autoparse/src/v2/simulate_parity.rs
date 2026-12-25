//! 库内 `simulate` 内部语义与闸门优先级回归（I5 占位与可扩展入口，I7 接入 `simulate-cases.json` runner）。
//!
//! 承载公共 `ParseOutcome` / `OcrOutcome` 无法直接区分的断言：
//! - 阶段 1 `收款详情` 双命中时 `detail_stale` 优先于退款强标记（`ignored_page` / `refund_marker`）；
//! - 阶段 1 拦截先于规则与 `validate stop`；
//! - 阶段 2 `Matched(BillDetail)` 双命中优先 `detail_stale`，且优先于 `apply_override_block`；
//! - OCR 13 变体 `reasonCode` / `ocr:<Variant>` 令牌（`reasonText: null`）/ 非金额 `extract_ambiguous`；
//! - 三级 `Budget` 单事件唯一传递与跨包/规则/全局预算边界。

#![allow(clippy::unwrap_used)]

use crate::catalog::RuleMode;
use crate::ocr::{eval_ocr_candidates_internal, OcrCandidates, OcrInput, OcrLine, OcrParseError};
use crate::overrides::{Overrides, SceneOverride};
use crate::v1json;
use crate::v1rules::{compile_pack, V1RulePack};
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
fn v2_simulate_parity_stage1_stale_priority_and_blocks_validate_stop() {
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
        builtin: None,
        subscriptions: &subs,
        preferred_pack_id: None,
    };

    // 同时命中 收款详情 + 过旧时间(>30min) + 退款强标记 -> 阶段 1 返回 detail_stale 且 stop 未执行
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
    assert_eq!(diag.outcome, "no_match");
    assert_eq!(diag.reason_code, Some(ReasonCode::DetailStale));
    assert_eq!(diag.reason_text, None);

    // 仅命中 收款详情 + 退款强标记（不过旧）-> ignored_page / refund_marker 且 stop 未执行
    let refund_only = vec!["收款详情".to_string(), "已全额退款".to_string()];
    let (_, diag_rf) = parse_a11y_candidates_with_diag(
        page_input("com.tencent.mm", &refund_only, now_ms),
        &cands,
        &Overrides::empty(),
    );
    assert_eq!(diag_rf.outcome, "no_match");
    assert_eq!(diag_rf.reason_code, Some(ReasonCode::IgnoredPage));
    assert_eq!(diag_rf.reason_text.as_deref(), Some("refund_marker"));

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
fn v2_simulate_parity_stage2_stale_and_refund_override_block_priority() {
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
        builtin: None,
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

    // 阶段 2 双命中（过旧 + 退款）且场景被禁用：detail_stale 优先于 refund 和 apply_override_block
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
    assert_eq!(out.merchant.as_deref(), Some("测试商户"));
    assert_eq!(out.account_name.as_deref(), Some("零钱"));
    assert_eq!(diag.outcome, "matched");
    assert_eq!(diag.reason_code, Some(ReasonCode::DetailStale));
    assert_eq!(diag.reason_text, None);

    // 阶段 2 仅退款（不过旧）且场景被禁用：ignored_page / refund_marker 优先于 override block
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
    assert_eq!(diag_rf.outcome, "matched");
    assert_eq!(diag_rf.reason_code, Some(ReasonCode::IgnoredPage));
    assert_eq!(diag_rf.reason_text.as_deref(), Some("refund_marker"));

    // 阶段 2 未命中闸门时正常执行 apply_override_block -> blocked / scene_disabled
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
        builtin: &[],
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
        builtin: &[],
        subscriptions: &subs_tok,
        preferred_pack_id: None,
    };
    let (res_tok, meta_tok) = eval_ocr_candidates_internal(&input, &cands_tok, &Overrides::empty());
    assert_eq!(res_tok.unwrap_err(), OcrParseError::FailedPage);
    assert_eq!(meta_tok.outcome, "stopped");
    assert_eq!(meta_tok.ocr_error, Some(OcrParseError::FailedPage));
    assert_eq!(meta_tok.reason_code, Some(ReasonCode::StoppedByRule));
    assert_eq!(meta_tok.reason_text, None);

    // 禁用覆盖下返回小写 scene_disabled 且不切源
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
        builtin: &[],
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
fn v2_simulate_parity_notice_category_override_and_stop_skips_builtin() {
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
    let subs = [pack];
    let rules = Ruleset {
        extra_ali_activities: Vec::new(),
        category_overrides: vec![("咖啡".into(), vec!["星巴克".into()])],
    };
    let cands = RuleCandidates {
        builtin: Some(&rules),
        subscriptions: &subs,
        preferred_pack_id: None,
    };
    let texts = vec!["微信支付".to_string(), "阻断通知 付款12.00元".to_string()];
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
        builtin: Some(&rules),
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
