//! Expressiveness audit oracle (Item 77-A B1/B2).
//!
//! Runs the real built-in `rstar-autoparse` entry points (a11y / notice / ocr)
//! against every case in `rules-source/expressiveness-cases.json` and verifies
//! field-for-field agreement with `expect`, plus `catalog::SCENES` rule ID
//! validity. Zero external dependencies (reuses `v1json::parse_raw`).

#![allow(clippy::unwrap_used, clippy::expect_used, clippy::print_stdout)]

use rstar_autoparse::catalog::{RuleMode, SCENES};
use rstar_autoparse::ocr::{parse_ocr, OcrInput, OcrLine};
use rstar_autoparse::v1json::{parse_raw, JsonValue, MAX_JSON_BYTES};
use rstar_autoparse::{parse, parse_notification, PageInput, PageKind, VersionInfo};
use rstar_core::BillKind;
use std::path::PathBuf;

fn cases_path() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("..")
        .join("..")
        .join("rules-source")
        .join("expressiveness-cases.json")
}

fn json_escape(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 2);
    out.push('"');
    for ch in s.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => {
                out.push_str(&format!("\\u{:04x}", c as u32));
            }
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

fn opt_str_json(v: Option<&str>) -> String {
    match v {
        Some(s) => json_escape(s),
        None => "null".to_string(),
    }
}

fn page_name(page: PageKind) -> &'static str {
    match page {
        PageKind::PaySuccess => "PaySuccess",
        PageKind::ReceiveSuccess => "ReceiveSuccess",
        PageKind::TransferSuccess => "TransferSuccess",
        PageKind::BillDetail => "BillDetail",
        PageKind::Unknown => "Unknown",
    }
}

fn kind_name(kind: BillKind) -> &'static str {
    match kind {
        BillKind::Expense => "expense",
        BillKind::Income => "income",
        BillKind::Transfer => "transfer",
    }
}

type DraftTuple<'a> = (
    &'a str,
    i64,
    i64,
    &'a str,
    &'a str,
    &'a str,
    &'a str,
    &'a str,
    Option<&'a str>,
    Option<&'a str>,
);

fn expect_to_json(
    scene_id: &str,
    page: Option<&str>,
    draft: Option<DraftTuple<'_>>,
    reason: Option<&str>,
) -> String {
    let draft_json = match draft {
        Some((
            kind,
            amount_cents,
            occurred_at_ms,
            note,
            merchant,
            account_name,
            target_account_name,
            category_name,
            order_id,
            currency,
        )) => format!(
            "{{\"kind\":{},\"amountCents\":{},\"occurredAtMs\":{},\"note\":{},\"merchant\":{},\"accountName\":{},\"targetAccountName\":{},\"categoryName\":{},\"orderId\":{},\"currency\":{}}}",
            json_escape(kind),
            amount_cents,
            occurred_at_ms,
            json_escape(note),
            json_escape(merchant),
            json_escape(account_name),
            json_escape(target_account_name),
            json_escape(category_name),
            opt_str_json(order_id),
            opt_str_json(currency),
        ),
        None => "null".to_string(),
    };
    format!(
        "{{\"sceneId\":{},\"page\":{},\"draft\":{},\"reason\":{}}}",
        json_escape(scene_id),
        opt_str_json(page),
        draft_json,
        opt_str_json(reason),
    )
}

fn canonical_expect_from_json(val: &JsonValue) -> String {
    let scene_id = val.get("sceneId").and_then(JsonValue::as_str).unwrap_or("");
    let page = val.get("page").and_then(JsonValue::as_str);
    let reason = val.get("reason").and_then(JsonValue::as_str);
    let draft = val.get("draft").and_then(|d| {
        if matches!(d, JsonValue::Null) {
            None
        } else {
            Some((
                d.get("kind").and_then(JsonValue::as_str).unwrap_or(""),
                d.get("amountCents")
                    .and_then(JsonValue::as_i64)
                    .unwrap_or(0),
                d.get("occurredAtMs")
                    .and_then(JsonValue::as_i64)
                    .unwrap_or(0),
                d.get("note").and_then(JsonValue::as_str).unwrap_or(""),
                d.get("merchant").and_then(JsonValue::as_str).unwrap_or(""),
                d.get("accountName")
                    .and_then(JsonValue::as_str)
                    .unwrap_or(""),
                d.get("targetAccountName")
                    .and_then(JsonValue::as_str)
                    .unwrap_or(""),
                d.get("categoryName")
                    .and_then(JsonValue::as_str)
                    .unwrap_or(""),
                d.get("orderId").and_then(JsonValue::as_str),
                d.get("currency").and_then(JsonValue::as_str),
            ))
        }
    });
    expect_to_json(scene_id, page, draft, reason)
}

fn mode_from_str(mode: &str) -> RuleMode {
    match mode {
        "a11y" => RuleMode::A11y,
        "notice" => RuleMode::Notice,
        "ocr" => RuleMode::Ocr,
        other => panic!("unknown mode: {other}"),
    }
}

fn run_builtin_case(case: &JsonValue) -> String {
    let fixture = case.get("fixture").expect("fixture missing");
    let mode = fixture.get("mode").and_then(JsonValue::as_str).unwrap();
    let package = fixture.get("package").and_then(JsonValue::as_str).unwrap();
    let activity = fixture
        .get("activity")
        .and_then(JsonValue::as_str)
        .unwrap_or("");
    let version_name = fixture
        .get("versionName")
        .and_then(JsonValue::as_str)
        .filter(|s| !s.is_empty());
    let version_code = fixture.get("versionCode").and_then(JsonValue::as_i64);
    let now_ms = fixture.get("nowMs").and_then(JsonValue::as_i64).unwrap();
    let hour = fixture.get("hour").and_then(JsonValue::as_i64).unwrap() as u32;
    let utc_offset_ms = fixture
        .get("utcOffsetMs")
        .and_then(JsonValue::as_i64)
        .unwrap_or(0);
    let texts: Vec<String> = fixture
        .get("texts")
        .and_then(JsonValue::as_array)
        .map(|arr| {
            arr.iter()
                .map(|v| v.as_str().unwrap().to_string())
                .collect()
        })
        .unwrap_or_default();

    match mode {
        "a11y" => {
            let outcome = parse(PageInput {
                package,
                activity,
                version: VersionInfo::normalized(version_name, version_code),
                texts: &texts,
                now_ms,
                utc_offset_ms,
                hour,
                extra_ali_activities: &[],
            });
            let draft = outcome.draft.as_ref().map(|d| {
                (
                    kind_name(d.kind),
                    d.amount,
                    d.occurred_at,
                    d.note.as_str(),
                    outcome.merchant.as_deref().unwrap_or(""),
                    outcome.account_name.as_deref().unwrap_or(""),
                    outcome.target_account_name.as_deref().unwrap_or(""),
                    outcome.category_name.as_deref().unwrap_or(""),
                    outcome.order_id.as_deref(),
                    None,
                )
            });
            expect_to_json(
                outcome.scene_id.as_str(),
                Some(page_name(outcome.page)),
                draft,
                outcome.blocked.map(|b| b.as_str()),
            )
        }
        "notice" => {
            let outcome = parse_notification(package, &texts, now_ms, hour);
            let draft = outcome.draft.as_ref().map(|d| {
                (
                    kind_name(d.kind),
                    d.amount,
                    d.occurred_at,
                    d.note.as_str(),
                    outcome.merchant.as_deref().unwrap_or(""),
                    outcome.account_name.as_deref().unwrap_or(""),
                    outcome.target_account_name.as_deref().unwrap_or(""),
                    outcome.category_name.as_deref().unwrap_or(""),
                    outcome.order_id.as_deref(),
                    None,
                )
            });
            expect_to_json(
                outcome.scene_id.as_str(),
                Some(page_name(outcome.page)),
                draft,
                outcome.blocked.map(|b| b.as_str()),
            )
        }
        "ocr" => {
            let lines: Vec<OcrLine> = fixture
                .get("lines")
                .and_then(JsonValue::as_array)
                .map(|arr| {
                    arr.iter()
                        .map(|item| OcrLine {
                            text: item
                                .get("text")
                                .and_then(JsonValue::as_str)
                                .unwrap()
                                .to_string(),
                            left: item.get("left").and_then(JsonValue::as_i64).unwrap() as i32,
                            top: item.get("top").and_then(JsonValue::as_i64).unwrap() as i32,
                            right: item.get("right").and_then(JsonValue::as_i64).unwrap() as i32,
                            bottom: item.get("bottom").and_then(JsonValue::as_i64).unwrap() as i32,
                            conf_permille: item
                                .get("confPermille")
                                .and_then(JsonValue::as_i64)
                                .unwrap() as i32,
                        })
                        .collect()
                })
                .unwrap_or_default();
            let result = parse_ocr(&OcrInput {
                package,
                version: VersionInfo::normalized(version_name, version_code),
                lines: &lines,
                now_ms,
                utc_offset_ms,
                hour,
            });
            match result {
                Ok(parsed) => {
                    let o = &parsed.outcome;
                    let draft = o.draft.as_ref().map(|d| {
                        (
                            kind_name(d.kind),
                            d.amount,
                            d.occurred_at,
                            d.note.as_str(),
                            o.merchant.as_deref().unwrap_or(""),
                            o.account_name.as_deref().unwrap_or(""),
                            o.target_account_name.as_deref().unwrap_or(""),
                            o.category_name.as_deref().unwrap_or(""),
                            o.order_id.as_deref(),
                            Some(parsed.currency.as_str()),
                        )
                    });
                    expect_to_json(
                        parsed.scene_id.as_str(),
                        Some(page_name(o.page)),
                        draft,
                        None,
                    )
                }
                Err(err) => expect_to_json("", None, None, Some(err.name())),
            }
        }
        other => panic!("unknown mode: {other}"),
    }
}

#[test]
fn expressiveness_cases_match_real_builtin_oracle() {
    let raw = std::fs::read(cases_path()).expect("read expressiveness-cases.json");
    let doc = parse_raw(&raw, MAX_JSON_BYTES).expect("parse expressiveness-cases.json");
    let cases = doc
        .get("cases")
        .and_then(JsonValue::as_array)
        .expect("cases array missing");
    let dump = std::env::var("RSTAR_ORACLE_DUMP").as_deref() == Ok("1");
    let mut mismatches = Vec::new();
    let mut catalog_errors = Vec::new();
    let mut total_catalog_rules = 0usize;
    for scene in SCENES {
        total_catalog_rules += scene.rules.len();
    }
    assert_eq!(
        cases.len(),
        total_catalog_rules,
        "cases count must match catalog::SCENES total rule entries"
    );

    for case in cases {
        let case_id = case.get("caseId").and_then(JsonValue::as_str).unwrap();
        let scene_id = case.get("sceneId").and_then(JsonValue::as_str).unwrap();
        let mode = case.get("mode").and_then(JsonValue::as_str).unwrap();
        let rule_id = case
            .get("builtinRuleId")
            .and_then(JsonValue::as_str)
            .unwrap();
        let expected_mode = mode_from_str(mode);
        let found = SCENES.iter().any(|scene| {
            scene.id == scene_id
                && scene
                    .rules
                    .iter()
                    .any(|r| r.rule_id == rule_id && r.mode == expected_mode)
        });
        if !found {
            catalog_errors.push(format!(
                "{case_id}: {rule_id} ({scene_id}/{mode}) not in catalog::SCENES"
            ));
        }

        let actual_json = run_builtin_case(case);
        let expected_json = canonical_expect_from_json(case.get("expect").expect("expect missing"));
        if dump {
            println!(
                "ORACLE_JSON:{{\"caseId\":{},\"expect\":{}}}",
                json_escape(case_id),
                actual_json
            );
        }
        if actual_json != expected_json {
            mismatches.push(format!(
                "{case_id}:\n  expected: {expected_json}\n  actual:   {actual_json}"
            ));
        }
    }

    assert!(
        catalog_errors.is_empty(),
        "catalog rule id mismatches:\n{}",
        catalog_errors.join("\n")
    );
    assert!(
        mismatches.is_empty(),
        "builtin oracle mismatches ({}):\n{}",
        mismatches.len(),
        mismatches.join("\n")
    );
}

#[test]
fn partial_v1_counterexamples_confirm_builtin_divergence() {
    let run = |pkg: &str, texts: &[&str]| {
        let owned: Vec<String> = texts.iter().map(|s| (*s).to_string()).collect();
        parse(PageInput {
            package: pkg,
            activity: "com.alipay.android.phone.PayResultActivity",
            version: VersionInfo::normalized(Some("1.0.0"), Some(100)),
            texts: &owned,
            now_ms: 1_760_000_000_000,
            utc_offset_ms: 0,
            hour: 12,
            extra_ali_activities: &[],
        })
    };
    for pkg in ["com.eg.android.AlipayGphone", "com.mybank.android.phone"] {
        // 1) account normalization: 余额 -> 支付宝
        let o1 = run(pkg, &["支付成功", "¥23.45", "交易方式", "余额", "完成"]);
        assert_eq!(o1.draft.as_ref().map(|d| d.amount), Some(2345));
        assert_eq!(o1.account_name.as_deref(), Some("支付宝"));
        // 2) 元 suffix accepted by built-in
        let o2 = run(
            pkg,
            &["支付成功", "¥23.45元", "交易方式", "支付宝余额", "完成"],
        );
        assert_eq!(o2.draft.as_ref().map(|d| d.amount), Some(2345));
        // 3) refund/pending marker rejected by built-in
        let o3 = run(
            pkg,
            &[
                "支付成功",
                "¥23.45",
                "交易方式",
                "支付宝余额",
                "完成",
                "退款金额",
            ],
        );
        assert!(o3.draft.is_none());
        let o4 = run(
            pkg,
            &[
                "支付成功",
                "¥23.45",
                "交易方式",
                "支付宝余额",
                "完成",
                "处理中",
            ],
        );
        assert!(o4.draft.is_none());
        // 4) 支付方式 alone rejected by built-in is_bill_page
        let o5 = run(
            pkg,
            &["支付成功", "¥23.45", "支付方式", "支付宝余额", "完成"],
        );
        assert!(o5.draft.is_none());
        // 5) substring 订单支付成功通知 rejected by built-in exact has_all
        let o6 = run(
            pkg,
            &[
                "订单支付成功通知",
                "¥23.45",
                "交易方式",
                "支付宝余额",
                "完成",
            ],
        );
        assert!(o6.draft.is_none());
    }
}
