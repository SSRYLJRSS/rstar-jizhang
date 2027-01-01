//! Expressiveness audit oracle (Item 77-A B1/B2).
//!
//! Replays the frozen 38 synthetic v1 cases through the archived v4 official
//! pack snapshot using public AST/runtime APIs, keeping the frozen v1 audit's
//! oracle contract intact after the live source moved to v5. It compares the
//! historical expectations stored in `rules-source/expressiveness-cases.json`
//! and emits the same 38 `ORACLE_JSON:` records consumed by the frozen v1
//! audit script.

#![allow(clippy::unwrap_used, clippy::expect_used, clippy::print_stdout)]

use std::collections::BTreeMap;
use std::path::PathBuf;

use rstar_autoparse::ocr::{parse_ocr_candidates_with_diag, OcrCandidates, OcrInput, OcrLine};
use rstar_autoparse::overrides::Overrides;
use rstar_autoparse::v1json::{parse_raw, JsonValue, MAX_JSON_BYTES};
use rstar_autoparse::v2compile::{compile_v2_pack, V2CompiledPack};
use rstar_autoparse::{
    parse_candidates_with_overrides, parse_notification_candidates_with_overrides, PageInput,
    PageKind, RuleCandidates, VersionInfo,
};
use rstar_core::BillKind;

fn repo_root() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("..")
        .join("..")
}

fn official_v2_path() -> PathBuf {
    repo_root()
        .join("crates")
        .join("rstar-autoparse")
        .join("tests")
        .join("fixtures")
        .join("archive")
        .join("official-v2-v4-oracle.json")
}

fn cases_v1_path() -> PathBuf {
    repo_root()
        .join("rules-source")
        .join("expressiveness-cases.json")
}

fn cases_v2_path() -> PathBuf {
    repo_root()
        .join("crates")
        .join("rstar-autoparse")
        .join("tests")
        .join("fixtures")
        .join("archive")
        .join("expressiveness-cases-v2-v4.json")
}

fn load_official_v2_pack() -> (V2CompiledPack, usize) {
    let raw = std::fs::read(official_v2_path()).expect("read official-v2.json");
    let doc = parse_raw(&raw, MAX_JSON_BYTES).expect("parse official-v2.json");
    let apps = doc
        .get("apps")
        .and_then(JsonValue::as_array)
        .expect("official-v2.json apps missing");
    let rule_count = apps
        .iter()
        .map(|app| {
            app.get("rules")
                .and_then(JsonValue::as_array)
                .map_or(0, |rules| rules.len())
        })
        .sum();
    compile_v2_pack(&doc).expect("compile official-v2.json v2 AST");
    let pack = compile_v2_pack(&doc).expect("compile official-v2.json rule pack");
    assert_eq!(pack.schema, 2, "official-v2.json must compile as schema 2");
    (pack, rule_count)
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

fn fixture_texts(container: &JsonValue) -> Vec<String> {
    container
        .get("texts")
        .and_then(JsonValue::as_array)
        .map(|arr| {
            arr.iter()
                .map(|v| v.as_str().unwrap().to_string())
                .collect()
        })
        .unwrap_or_default()
}

fn fixture_lines(container: &JsonValue) -> Vec<OcrLine> {
    container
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
        .unwrap_or_default()
}

fn run_v2_case(case: &JsonValue, subs: &[V2CompiledPack], overrides: &Overrides) -> String {
    let input = case.get("input").expect("input missing");
    let mode = input.get("mode").and_then(JsonValue::as_str).unwrap();
    let package = input.get("package").and_then(JsonValue::as_str).unwrap();
    let activity = input
        .get("activity")
        .and_then(JsonValue::as_str)
        .unwrap_or("");
    let version_name = input
        .get("versionName")
        .and_then(JsonValue::as_str)
        .filter(|s| !s.is_empty());
    let version_code = input.get("versionCode").and_then(JsonValue::as_i64);
    let now_ms = input
        .get("nowMs")
        .and_then(JsonValue::as_i64)
        .expect("nowMs missing");
    let hour = input.get("hour").and_then(JsonValue::as_i64).unwrap() as u32;
    let utc_offset_ms = input
        .get("utcOffsetMs")
        .and_then(JsonValue::as_i64)
        .unwrap_or(0);
    let version = VersionInfo::normalized(version_name, version_code);

    match mode {
        "a11y" => {
            let texts = fixture_texts(input.get("a11y").expect("a11y input missing"));
            let candidates = RuleCandidates {
                compat_rules: None,
                subscriptions: subs,
                preferred_pack_id: None,
            };
            let outcome = parse_candidates_with_overrides(
                PageInput {
                    package,
                    activity,
                    version,
                    texts: &texts,
                    now_ms,
                    utc_offset_ms,
                    hour,
                    extra_ali_activities: &[],
                },
                &candidates,
                overrides,
            );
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
            let texts = fixture_texts(input.get("notice").expect("notice input missing"));
            let candidates = RuleCandidates {
                compat_rules: None,
                subscriptions: subs,
                preferred_pack_id: None,
            };
            let outcome = parse_notification_candidates_with_overrides(
                package,
                &texts,
                now_ms,
                hour,
                version,
                &candidates,
                overrides,
            );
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
            let lines = fixture_lines(input.get("ocr").expect("ocr input missing"));
            let candidates = OcrCandidates {
                subscriptions: subs,
                preferred_pack_id: None,
            };
            match parse_ocr_candidates_with_diag(
                &OcrInput {
                    package,
                    version,
                    lines: &lines,
                    now_ms,
                    utc_offset_ms,
                    hour,
                },
                &candidates,
                overrides,
            ) {
                Ok(result) => {
                    let parsed = &result.parsed;
                    let outcome = &parsed.outcome;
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
                            Some(parsed.currency.as_str()),
                        )
                    });
                    expect_to_json(
                        parsed.scene_id.as_str(),
                        Some(page_name(outcome.page)),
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
fn expressiveness_cases_match_official_v2_ast_replay() {
    let (pack, rule_count) = load_official_v2_pack();
    assert_eq!(rule_count, 38, "official-v2.json rule count");
    let subs = [pack];

    let v1_raw = std::fs::read(cases_v1_path()).expect("read expressiveness-cases.json");
    let v1_doc = parse_raw(&v1_raw, MAX_JSON_BYTES).expect("parse expressiveness-cases.json");
    let v1_cases = v1_doc
        .get("cases")
        .and_then(JsonValue::as_array)
        .expect("v1 cases array missing");
    let expected_by_id: BTreeMap<&str, String> = v1_cases
        .iter()
        .map(|case| {
            let case_id = case.get("caseId").and_then(JsonValue::as_str).unwrap();
            let expected = canonical_expect_from_json(case.get("expect").expect("expect missing"));
            (case_id, expected)
        })
        .collect();
    assert_eq!(expected_by_id.len(), 38, "frozen v1 case count");

    let v2_raw = std::fs::read(cases_v2_path()).expect("read expressiveness-cases-v2.json");
    let v2_doc = parse_raw(&v2_raw, MAX_JSON_BYTES).expect("parse expressiveness-cases-v2.json");
    let cases = v2_doc
        .get("cases")
        .and_then(JsonValue::as_array)
        .expect("v2 cases array missing");
    assert_eq!(cases.len(), expected_by_id.len(), "v2/v1 case count");

    let dump = std::env::var("RSTAR_ORACLE_DUMP").as_deref() == Ok("1");
    let overrides = Overrides::empty();
    let mut mismatches = Vec::new();
    for case in cases {
        let case_id = case.get("caseId").and_then(JsonValue::as_str).unwrap();
        let actual_json = run_v2_case(case, &subs, &overrides);
        let expected_json = expected_by_id
            .get(case_id)
            .unwrap_or_else(|| panic!("missing frozen expectation for {case_id}"));
        if dump {
            println!(
                "ORACLE_JSON:{{\"caseId\":{},\"expect\":{}}}",
                json_escape(case_id),
                actual_json
            );
        }
        if &actual_json != expected_json {
            mismatches.push(format!(
                "{case_id}:\n  expected: {expected_json}\n  actual:   {actual_json}"
            ));
        }
    }

    assert!(
        mismatches.is_empty(),
        "official v2 oracle mismatches ({}):\n{}",
        mismatches.len(),
        mismatches.join("\n")
    );
}
