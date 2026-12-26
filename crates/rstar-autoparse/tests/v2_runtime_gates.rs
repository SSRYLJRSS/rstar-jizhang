//! 公共 API 运行期行为回归测试（仅调用公共 `parse*` / `parse_ocr_candidates_with_diag`，
//! 仅断言公共可观察结果；内部 `reasonCode` / `detail_stale` 优先级 / `stop` 未执行见
//! `src/v2/simulate_parity.rs`）。

#![allow(clippy::unwrap_used)]

use rstar_autoparse::catalog::RuleMode;
use rstar_autoparse::ocr::{
    parse_ocr_candidates_with_diag, parse_ocr_candidates_with_overrides, OcrCandidates, OcrInput,
    OcrLine, OcrParseError,
};
use rstar_autoparse::overrides::{Overrides, SceneOverride};
use rstar_autoparse::v1json;
use rstar_autoparse::v1rules::{compile_pack, V1RulePack};
use rstar_autoparse::{
    parse_candidates_with_overrides, parse_notification_candidates_with_overrides, PageInput,
    PageKind, RuleBlock, RuleCandidates, Ruleset, VersionInfo,
};

fn pack_from_json(json: &str) -> V1RulePack {
    compile_pack(&v1json::parse(json).unwrap()).unwrap()
}

fn page_input<'a>(
    package: &'a str,
    activity: &'a str,
    texts: &'a [String],
    now_ms: i64,
) -> PageInput<'a> {
    PageInput {
        package,
        activity,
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
fn unrelated_v2_pack_does_not_block_matching_v1_subscription() {
    // 仅有 notice 规则的 v2 包面对 a11y 输入不得拦截后续可命中的 v1 订阅。
    let notice_only_v2 = pack_from_json(
        r#"{
          "schema": 2, "id": "sub.notice.only", "name": "NO", "version": 1, "minEngine": 2,
          "apps": [{
            "packageNames": ["com.tencent.mm"],
            "scenes": [{ "id": "wechat.pay_success", "name": "PS" }],
            "rules": [{
              "id": "rn", "mode": "notice", "scene": "wechat.pay_success",
              "when": { "source": "notice.texts", "op": "contains", "text": "不会命中" },
              "steps": [],
              "emit": { "type": "expense", "empty": true }
            }]
          }]
        }"#,
    );
    let other_pkg_v2 = pack_from_json(
        r#"{
          "schema": 2, "id": "sub.other.pkg", "name": "OP", "version": 1, "minEngine": 2,
          "apps": [{
            "packageNames": ["com.eg.android.AlipayGphone"],
            "scenes": [{ "id": "s1", "name": "S1" }],
            "rules": [{
              "id": "ra", "mode": "a11y", "scene": "s1",
              "when": {},
              "steps": [],
              "emit": { "type": "expense", "empty": true }
            }]
          }]
        }"#,
    );
    let v1_pack = pack_from_json(
        r#"{
          "schema": 1, "id": "sub.v1.fallback", "name": "V1", "version": 1, "minEngine": 1,
          "apps": [{
            "packageNames": ["com.tencent.mm"],
            "scenes": [{ "id": "wechat.pay_success", "name": "PS" }],
            "rules": [{
              "id": "r_v1", "mode": "a11y", "scene": "wechat.pay_success",
              "when": { "all": [{ "text": "收款详情" }] },
              "extract": { "amount": { "from": "label", "label": "金额", "type": "decimal" } },
              "emit": { "type": "expense", "amount": "{amount}", "currency": "CNY" }
            }]
          }]
        }"#,
    );
    let subs = [notice_only_v2, other_pkg_v2, v1_pack];
    let cands = RuleCandidates {
        compat_rules: None,
        subscriptions: &subs,
        preferred_pack_id: None,
    };

    // 同时包含 收款详情 + 过旧时间 + 已全额退款：无关 v2 pack 不得影响后续 v1 订阅。
    let texts = vec![
        "收款详情".to_string(),
        "支付时间 2026-01-01 00:00:00".to_string(),
        "已全额退款".to_string(),
        "金额 25.50".to_string(),
    ];
    let out = parse_candidates_with_overrides(
        page_input("com.tencent.mm", "", &texts, 1_767_225_600_000 + 3_600_000),
        &cands,
        &Overrides::empty(),
    );
    assert_eq!(out.page, PageKind::PaySuccess);
    assert_eq!(out.draft.unwrap().amount, 2550);
}

#[test]
fn v2_bill_detail_stale_and_refund_keep_only_account_name() {
    let pack = pack_from_json(
        r#"{
          "schema": 2, "id": "sub.s2.keep-account", "name": "S2K", "version": 1, "minEngine": 2,
          "apps": [{
            "packageNames": ["com.tencent.mm"],
            "scenes": [{ "id": "wechat.bill_detail", "name": "BD" }],
            "rules": [{
              "id": "r_keep_account", "mode": "a11y", "scene": "wechat.bill_detail",
              "when": { "source": "a11y.texts", "op": "contains", "text": "账单详情" },
              "steps": [
                { "op": "extract", "as": "amt", "source": "a11y.texts", "kind": "builtinMoney" }
              ],
              "emit": {
                "type": "expense",
                "pageKind": "BillDetail",
                "amount": "{amt}",
                "accountFrom": "零钱",
                "merchant": "咖啡店",
                "orderId": "1234567890123456"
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
    let now_ms = 1_767_225_600_000 + 3_600_000;

    // 详情页过期后保留 account_name，其余 4 个顶层 hint 为 None。
    let stale_texts = vec![
        "账单详情".to_string(),
        "当前状态".to_string(),
        "支付时间 2026-01-01 00:00:00".to_string(),
        "支付方式".to_string(),
        "零钱".to_string(),
        "交易单号".to_string(),
        "1234567890123456".to_string(),
        "本服务由财付通提供".to_string(),
        "-18.00".to_string(),
        "商户全称 咖啡店".to_string(),
    ];
    let out_stale = parse_candidates_with_overrides(
        page_input("com.tencent.mm", "", &stale_texts, now_ms),
        &cands,
        &Overrides::empty(),
    );
    assert_eq!(out_stale.page, PageKind::BillDetail);
    assert!(out_stale.draft.is_none());
    assert_eq!(out_stale.account_name.as_deref(), Some("零钱"));
    assert!(out_stale.target_account_name.is_none());
    assert!(out_stale.category_name.is_none());
    assert!(out_stale.merchant.is_none());
    assert!(out_stale.order_id.is_none());

    // 详情页带退款强标记时同样保留 account_name，其余 4 个顶层 hint 为 None。
    let refund_texts = vec![
        "账单详情".to_string(),
        "当前状态".to_string(),
        "支付成功".to_string(),
        "支付方式".to_string(),
        "零钱".to_string(),
        "交易单号".to_string(),
        "1234567890123456".to_string(),
        "本服务由财付通提供".to_string(),
        "-18.00".to_string(),
        "已全额退款".to_string(),
        "商户全称 咖啡店".to_string(),
    ];
    let out_refund = parse_candidates_with_overrides(
        page_input("com.tencent.mm", "", &refund_texts, now_ms),
        &cands,
        &Overrides::empty(),
    );
    assert_eq!(out_refund.page, PageKind::BillDetail);
    assert!(out_refund.draft.is_none());
    assert_eq!(out_refund.account_name.as_deref(), Some("零钱"));
    assert!(out_refund.target_account_name.is_none());
    assert!(out_refund.category_name.is_none());
    assert!(out_refund.merchant.is_none());
    assert!(out_refund.order_id.is_none());
}

#[test]
fn v2_post_gate_bill_detail_clears_draft_and_keeps_scene_and_whitelisted_account() {
    let pack = pack_from_json(
        r#"{
          "schema": 2, "id": "sub.s2.hints", "name": "S2H", "version": 1, "minEngine": 2,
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
                "accountFrom": "招行储蓄卡",
                "accountTo": "零钱",
                "categoryHint": "餐饮",
                "merchant": "测试餐厅",
                "orderId": "ORD20260101001"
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
    let texts = vec![
        "账单明细".to_string(),
        "¥88.00".to_string(),
        "已全额退款".to_string(),
    ];
    let out = parse_candidates_with_overrides(
        page_input("com.tencent.mm", "", &texts, 1_760_000_000_000),
        &cands,
        &Overrides::empty(),
    );
    assert_eq!(out.page, PageKind::BillDetail);
    assert_eq!(out.scene_id.as_str(), "wechat.bill_detail");
    assert!(out.draft.is_none());
    assert!(out.blocked.is_none());
    assert_eq!(out.account_name.as_deref(), Some("招行储蓄卡"));
    assert!(out.target_account_name.is_none());
    assert!(out.category_name.is_none());
    assert!(out.merchant.is_none());
    assert!(out.order_id.is_none());
}

#[test]
fn extra_activities_and_category_overrides_apply_to_v2_a11y_and_notice_only() {
    let pack = pack_from_json(
        r#"{
          "schema": 2, "id": "sub.o6", "name": "O6", "version": 1, "minEngine": 2,
          "apps": [{
            "packageNames": ["com.eg.android.AlipayGphone"],
            "scenes": [{ "id": "alipay.pay_success", "name": "PS" }],
            "rules": [
              {
                "id": "r_a11y", "mode": "a11y", "scene": "alipay.pay_success",
                "when": { "source": "a11y.activity", "op": "in", "values": { "source": "a11y.extraActivities" } },
                "steps": [{ "op": "extract", "as": "amt", "source": "a11y.texts", "kind": "builtinMoney" }],
                "emit": { "type": "expense", "amount": "{amt}", "note": "星巴克消费" }
              },
              {
                "id": "r_notice", "mode": "notice", "scene": "alipay.pay_success",
                "when": { "source": "notice.texts", "op": "contains", "text": "付款" },
                "steps": [{ "op": "extract", "as": "amt", "source": "notice.texts", "kind": "notificationAmount" }],
                "emit": { "type": "expense", "amount": "{amt}", "note": "星巴克付款" }
              }
            ]
          }]
        }"#,
    );
    let subs = [pack];
    let rules = Ruleset {
        extra_ali_activities: vec!["com.ali.CustomPayUI".into()],
        category_overrides: vec![("咖啡".into(), vec!["星巴克".into()])],
    };
    let cands = RuleCandidates {
        compat_rules: Some(&rules),
        subscriptions: &subs,
        preferred_pack_id: None,
    };
    let cands_without_compat = RuleCandidates {
        compat_rules: None,
        subscriptions: &subs,
        preferred_pack_id: None,
    };

    // a11y v2 读取 rules.extra_ali_activities 并应用 category_overrides
    let a11y_texts = vec!["付款成功".to_string(), "¥32.00".to_string()];
    let out_a = parse_candidates_with_overrides(
        page_input(
            "com.eg.android.AlipayGphone",
            "com.ali.CustomPayUI",
            &a11y_texts,
            1_760_000_000_000,
        ),
        &cands,
        &Overrides::empty(),
    );
    assert_eq!(out_a.draft.unwrap().amount, 3200);
    assert_eq!(out_a.category_name.as_deref(), Some("咖啡"));

    // notice v2 应用 category_overrides
    let notice_texts = vec!["支付宝".to_string(), "付款32.00元".to_string()];
    let out_n = parse_notification_candidates_with_overrides(
        "com.eg.android.AlipayGphone",
        &notice_texts,
        1_760_000_000_000,
        12,
        VersionInfo::default(),
        &cands,
        &Overrides::empty(),
    );
    assert_eq!(out_n.draft.unwrap().amount, 3200);
    assert_eq!(out_n.category_name.as_deref(), Some("咖啡"));
    let out_n_without_compat = parse_notification_candidates_with_overrides(
        "com.eg.android.AlipayGphone",
        &notice_texts,
        1_760_000_000_000,
        12,
        VersionInfo::default(),
        &cands_without_compat,
        &Overrides::empty(),
    );
    assert_eq!(out_n_without_compat.draft.unwrap().amount, 3200);
    assert_ne!(out_n_without_compat.category_name.as_deref(), Some("咖啡"));

    // v1 订阅不应用 category_overrides
    let v1_sub = pack_from_json(
        r#"{
          "schema": 1, "id": "sub.v1.nocat", "name": "V1", "version": 1, "minEngine": 1,
          "apps": [{
            "packageNames": ["com.eg.android.AlipayGphone"],
            "scenes": [{ "id": "alipay.pay_success", "name": "PS" }],
            "rules": [{
              "id": "r_v1", "mode": "a11y", "scene": "alipay.pay_success",
              "when": { "all": [{ "text": "付款成功" }] },
              "extract": { "amount": { "from": "label", "label": "金额", "type": "decimal" } },
              "emit": { "type": "expense", "amount": "{amount}", "currency": "CNY", "note": "星巴克消费" }
            }]
          }]
        }"#,
    );
    let subs_v1 = [v1_sub];
    let cands_v1 = RuleCandidates {
        compat_rules: None,
        subscriptions: &subs_v1,
        preferred_pack_id: None,
    };
    let v1_texts = vec!["付款成功".to_string(), "金额 32.00".to_string()];
    let out_v1 = parse_candidates_with_overrides(
        page_input(
            "com.eg.android.AlipayGphone",
            "",
            &v1_texts,
            1_760_000_000_000,
        ),
        &cands_v1,
        &Overrides::empty(),
    );
    assert_eq!(out_v1.draft.unwrap().amount, 3200);
    assert_ne!(out_v1.category_name.as_deref(), Some("咖啡"));
}

#[test]
fn disabled_v2_pack_blocks_without_switching_to_later_pack_in_all_three_modes() {
    let first_v2 = pack_from_json(
        r#"{
          "schema": 2, "id": "sub.first", "name": "F", "version": 1, "minEngine": 2,
          "apps": [{
            "packageNames": ["com.tencent.mm"],
            "scenes": [{ "id": "s_first", "name": "First" }],
            "rules": [
              {
                "id": "ra1", "mode": "a11y", "scene": "s_first",
                "when": {},
                "steps": [{ "op": "extract", "as": "amt", "source": "a11y.texts", "kind": "builtinMoney" }],
                "emit": { "type": "expense", "amount": "{amt}" }
              },
              {
                "id": "rn1", "mode": "notice", "scene": "s_first",
                "when": {},
                "steps": [{ "op": "extract", "as": "amt", "source": "notice.texts", "kind": "notificationAmount" }],
                "emit": { "type": "expense", "amount": "{amt}" }
              },
              {
                "id": "ro1", "mode": "ocr", "scene": "s_first",
                "when": {},
                "steps": [
                  { "op": "extract", "as": "amt", "source": "ocr.lines", "kind": "standaloneAmount" },
                  { "op": "time", "as": "tm", "source": "ocr.lines", "kind": "builtinPage" }
                ],
                "emit": { "type": "expense", "amount": "{amt.cents}", "currency": "CNY", "time": "{tm.epochMs}", "timeFallback": "reject" }
              }
            ]
          }]
        }"#,
    );
    let second_v2 = pack_from_json(
        r#"{
          "schema": 2, "id": "sub.second", "name": "S", "version": 1, "minEngine": 2,
          "apps": [{
            "packageNames": ["com.tencent.mm"],
            "scenes": [{ "id": "s_second", "name": "Second" }],
            "rules": [
              {
                "id": "ra2", "mode": "a11y", "scene": "s_second",
                "when": {},
                "steps": [{ "op": "extract", "as": "amt", "source": "a11y.texts", "kind": "builtinMoney" }],
                "emit": { "type": "expense", "amount": "{amt}" }
              },
              {
                "id": "rn2", "mode": "notice", "scene": "s_second",
                "when": {},
                "steps": [{ "op": "extract", "as": "amt", "source": "notice.texts", "kind": "notificationAmount" }],
                "emit": { "type": "expense", "amount": "{amt}" }
              },
              {
                "id": "ro2", "mode": "ocr", "scene": "s_second",
                "when": {},
                "steps": [
                  { "op": "extract", "as": "amt", "source": "ocr.lines", "kind": "standaloneAmount" },
                  { "op": "time", "as": "tm", "source": "ocr.lines", "kind": "builtinPage" }
                ],
                "emit": { "type": "expense", "amount": "{amt.cents}", "currency": "CNY", "time": "{tm.epochMs}", "timeFallback": "reject" }
              }
            ]
          }]
        }"#,
    );
    let subs = [first_v2, second_v2];
    let ov_scene_off = Overrides {
        loaded: true,
        apps: Vec::new(),
        scenes: vec![SceneOverride {
            pkg_spec: "com.tencent.mm".into(),
            scene_id: "s_first".into(),
            enabled: Some(false),
            modes_off: Vec::new(),
        }],
        version_groups: Vec::new(),
    };
    let ov_mode_off = Overrides {
        loaded: true,
        apps: Vec::new(),
        scenes: vec![SceneOverride {
            pkg_spec: "com.tencent.mm".into(),
            scene_id: "s_first".into(),
            enabled: Some(true),
            modes_off: vec![RuleMode::A11y, RuleMode::Notice, RuleMode::Ocr],
        }],
        version_groups: Vec::new(),
    };
    let cands = RuleCandidates {
        compat_rules: None,
        subscriptions: &subs,
        preferred_pack_id: Some("sub.first"),
    };

    // a11y：不切源到 sub.second
    let a_texts = vec!["支付成功".to_string(), "¥12.00".to_string()];
    let out_a = parse_candidates_with_overrides(
        page_input("com.tencent.mm", "", &a_texts, 1_760_000_000_000),
        &cands,
        &ov_scene_off,
    );
    assert!(out_a.draft.is_none());
    assert_eq!(out_a.blocked, Some(RuleBlock::SceneDisabled));
    assert_eq!(out_a.scene_id.as_str(), "s_first");

    // notice：不切源到 sub.second
    let n_texts = vec!["微信支付".to_string(), "付款12.00元".to_string()];
    let out_n = parse_notification_candidates_with_overrides(
        "com.tencent.mm",
        &n_texts,
        1_760_000_000_000,
        12,
        VersionInfo::default(),
        &cands,
        &ov_mode_off,
    );
    assert!(out_n.draft.is_none());
    assert_eq!(out_n.blocked, Some(RuleBlock::ModeDisabled));
    assert_eq!(out_n.scene_id.as_str(), "s_first");

    // ocr：不切源到 sub.second，返回 Err(SceneDisabled / ModeDisabled)
    let ocr_lines = vec![
        mk_line("账单详情", 0, 0, 100, 20, 900),
        mk_line("¥12.00", 0, 40, 100, 60, 520),
        mk_line("支付时间 2026-01-02 10:00:00", 0, 80, 200, 100, 900),
    ];
    let ocr_cands = OcrCandidates {
        subscriptions: &subs,
        preferred_pack_id: Some("sub.first"),
    };
    let ocr_in = OcrInput {
        package: "com.tencent.mm",
        version: VersionInfo::default(),
        lines: &ocr_lines,
        now_ms: 1_760_000_000_000,
        utc_offset_ms: 28_800_000,
        hour: 10,
    };
    assert_eq!(
        parse_ocr_candidates_with_diag(&ocr_in, &ocr_cands, &ov_scene_off).unwrap_err(),
        OcrParseError::SceneDisabled
    );
    assert_eq!(
        parse_ocr_candidates_with_overrides(&ocr_in, &ocr_cands, &ov_mode_off).unwrap_err(),
        OcrParseError::ModeDisabled
    );

    // 启用时返回 additive diag.rule_id / min_conf_permille / low_confidence，且旧入口结果一致
    let ok_diag = parse_ocr_candidates_with_diag(&ocr_in, &ocr_cands, &Overrides::empty()).unwrap();
    assert_eq!(ok_diag.diag.rule_id.as_deref(), Some("ro1"));
    assert_eq!(ok_diag.diag.min_conf_permille, 520);
    assert!(ok_diag.diag.low_confidence);
    assert_eq!(ok_diag.parsed.outcome.draft.as_ref().unwrap().amount, 1200);
    let ok_old =
        parse_ocr_candidates_with_overrides(&ocr_in, &ocr_cands, &Overrides::empty()).unwrap();
    assert_eq!(ok_old.outcome.draft.unwrap().amount, 1200);
    assert_eq!(ok_old.min_conf_permille, 520);
    assert!(ok_old.notes.low_confidence);
}
