//! 覆盖层来源优先测试向量（ADR-0100）。
#![allow(clippy::unwrap_used, clippy::expect_used)]

use std::path::PathBuf;

use rstar_autoparse::ocr::{OcrCandidates, OcrInput, OcrLine};
use rstar_autoparse::overrides::{Overrides, SceneOverride};
use rstar_autoparse::source_priority::{is_valid_pkg_key, ordered_packs, preferred_pack_for};
use rstar_autoparse::v1json::{self, JsonValue};
use rstar_autoparse::v2compile::{self, V2CompiledPack};
use rstar_autoparse::{
    parse_candidates_with_overrides, parse_notification_candidates_with_overrides, PageInput,
    RuleBlock, RuleCandidates, RuleMode, VersionInfo,
};

fn fixture_path() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/source-priority-cases.json")
}

fn str_field<'a>(value: &'a JsonValue, key: &str) -> &'a str {
    value.get(key).and_then(JsonValue::as_str).unwrap()
}

fn opt_str<'a>(value: &'a JsonValue, key: &str) -> Option<&'a str> {
    value.get(key).and_then(JsonValue::as_str)
}

fn bool_field(value: &JsonValue, key: &str) -> bool {
    value.get(key).and_then(JsonValue::as_bool).unwrap_or(false)
}

fn int_field(value: &JsonValue, key: &str) -> Option<i64> {
    value.get(key).and_then(JsonValue::as_i64)
}

fn build_pack(case_pack: &JsonValue, mode: &str) -> V2CompiledPack {
    let id = str_field(case_pack, "id");
    let pkg = opt_str(case_pack, "pkg").unwrap_or("com.example.pay");
    let amount = str_field(case_pack, "amount");
    let when_text = str_field(case_pack, "whenText");
    let version_prefix = opt_str(case_pack, "versionPrefix");
    let source = if mode == "ocr" {
        "ocr.lines".to_string()
    } else {
        format!("{mode}.texts")
    };

    let mut rule = String::new();
    rule.push_str("{\"id\":\"r1\",");
    rule.push_str(&format!("\"mode\":\"{mode}\",\"scene\":\"example.pay\","));
    rule.push_str(&format!(
        "\"when\":{{\"all\":[{{\"source\":\"{source}\",\"op\":\"contains\",\"text\":\"{when_text}\"}}]}},"
    ));
    if let Some(prefix) = version_prefix {
        rule.push_str(&format!(
            "\"version\":{{\"names\":{{\"prefix\":\"{prefix}\"}}}},"
        ));
    }
    rule.push_str("\"steps\":[");
    rule.push_str(&format!(
        "{{\"op\":\"transform\",\"as\":\"amtText\",\"source\":\"literal\",\"value\":\"{amount}\",\"ops\":[{{\"op\":\"trim\"}}]}},"
    ));
    rule.push_str(
        "{\"op\":\"extract\",\"as\":\"amt\",\"source\":\"value:amtText\",\"kind\":\"decimal\",\"required\":true}",
    );
    if mode == "ocr" {
        rule.push_str(
            ",{\"op\":\"time\",\"as\":\"tm\",\"source\":\"now\",\"kind\":\"now\",\"required\":true}",
        );
        rule.push_str(
            "],\"emit\":{\"type\":\"expense\",\"amount\":\"{amt}\",\"currency\":\"CNY\",\"time\":\"{tm.epochMs}\",\"timeFallback\":\"reject\"}}",
        );
    } else {
        rule.push_str("],\"emit\":{\"type\":\"expense\",\"amount\":\"{amt}\"}}");
    }

    let mut json = String::new();
    json.push_str("{\"schema\":2,\"id\":\"");
    json.push_str(id);
    json.push_str("\",\"name\":\"Synthetic ");
    json.push_str(id);
    json.push_str("\",\"version\":1,\"minEngine\":2,\"apps\":[{\"packageNames\":[\"");
    json.push_str(pkg);
    json.push_str("\"],\"scenes\":[{\"id\":\"example.pay\",\"name\":\"Pay\"}],\"rules\":[");
    json.push_str(&rule);
    json.push_str("]}]}");
    let parsed = v1json::parse_raw(json.as_bytes(), 1024 * 1024).unwrap();
    v2compile::compile_v2_pack(&parsed).unwrap()
}
fn build_packs(case_value: &JsonValue, mode: &str) -> Vec<V2CompiledPack> {
    case_value
        .get("packs")
        .and_then(JsonValue::as_array)
        .unwrap()
        .iter()
        .map(|p| build_pack(p, mode))
        .collect()
}

fn overrides_for(case_value: &JsonValue, pkg: &str) -> Overrides {
    let mut overrides = Overrides {
        loaded: true,
        apps: Vec::new(),
        scenes: Vec::new(),
        version_groups: Vec::new(),
    };
    let scene_disabled = bool_field(case_value, "sceneDisabled");
    let mode_disabled = bool_field(case_value, "modeDisabled");
    if scene_disabled || mode_disabled {
        overrides.scenes.push(SceneOverride {
            pkg_spec: pkg.to_string(),
            scene_id: "example.pay".to_string(),
            enabled: if scene_disabled {
                Some(false)
            } else {
                Some(true)
            },
            modes_off: if mode_disabled {
                vec![RuleMode::A11y, RuleMode::Notice]
            } else {
                Vec::new()
            },
        });
    }
    overrides
}

fn blocked_name(block: Option<RuleBlock>) -> Option<&'static str> {
    block.map(|b| b.as_str())
}

#[test]
fn source_priority_lookup_and_order_cases() {
    let raw = std::fs::read(fixture_path()).unwrap();
    let root = v1json::parse_raw(&raw, 1024 * 1024).unwrap();
    assert_eq!(root.get("schema").and_then(JsonValue::as_i64), Some(1));
    for case in root.get("lookup").and_then(JsonValue::as_array).unwrap() {
        let preferred: Vec<(String, String)> = case
            .get("preferred")
            .and_then(JsonValue::as_array)
            .unwrap()
            .iter()
            .map(|pair| {
                let items = pair.as_array().unwrap();
                (
                    items[0].as_str().unwrap().to_string(),
                    items[1].as_str().unwrap().to_string(),
                )
            })
            .collect();
        let pkg = str_field(case, "pkg");
        let got = preferred_pack_for(&preferred, pkg);
        assert_eq!(
            got,
            opt_str(case, "expected"),
            "case {}",
            str_field(case, "id")
        );
    }
    for case in root.get("order").and_then(JsonValue::as_array).unwrap() {
        let packs: Vec<V2CompiledPack> = case
            .get("packs")
            .and_then(JsonValue::as_array)
            .unwrap()
            .iter()
            .map(|p| {
                let id = str_field(p, "id");
                let covers = p.get("covers").and_then(JsonValue::as_array).unwrap()[0]
                    .as_str()
                    .unwrap();
                let mut json = String::new();
                json.push_str("{\"schema\":2,\"id\":\"");
                json.push_str(id);
                json.push_str("\",\"name\":\"Synthetic ");
                json.push_str(id);
                json.push_str("\",\"version\":1,\"minEngine\":2,\"apps\":[{\"packageNames\":[\"");
                json.push_str(covers);
                json.push_str("\"],\"scenes\":[{\"id\":\"s1\",\"name\":\"S\"}],\"rules\":[{\"id\":\"r1\",\"mode\":\"a11y\",\"scene\":\"s1\",\"when\":{},\"steps\":[{\"op\":\"transform\",\"as\":\"amtText\",\"source\":\"literal\",\"value\":\"1.00\",\"ops\":[{\"op\":\"trim\"}]},{\"op\":\"extract\",\"as\":\"amt\",\"source\":\"value:amtText\",\"kind\":\"decimal\",\"required\":true}],\"emit\":{\"type\":\"expense\",\"amount\":\"{amt}\"}}]}]}");
                let parsed = v1json::parse_raw(json.as_bytes(), 1024 * 1024).unwrap();
                v2compile::compile_v2_pack(&parsed).unwrap()
            })
            .collect();
        let pkg = str_field(case, "pkg");
        let preferred = opt_str(case, "preferred");
        let got: Vec<&str> = ordered_packs(&packs, preferred, pkg)
            .into_iter()
            .map(|p| p.id.as_str())
            .collect();
        let expected: Vec<&str> = case
            .get("expected")
            .and_then(JsonValue::as_array)
            .unwrap()
            .iter()
            .map(|v| v.as_str().unwrap())
            .collect();
        assert_eq!(got, expected, "case {}", str_field(case, "id"));
    }
    assert!(is_valid_pkg_key("com.example.pay"));
    assert!(!is_valid_pkg_key(".bad"));
}

#[test]
fn source_priority_a11y_cases() {
    let raw = std::fs::read(fixture_path()).unwrap();
    let root = v1json::parse_raw(&raw, 1024 * 1024).unwrap();
    for case in root.get("a11y").and_then(JsonValue::as_array).unwrap() {
        let id = str_field(case, "id");
        let pkg = str_field(case, "pkg");
        let packs = build_packs(case, "a11y");
        let preferred = opt_str(case, "preferred");
        let text_values: Vec<String> = case
            .get("texts")
            .and_then(JsonValue::as_array)
            .unwrap()
            .iter()
            .map(|t| t.as_str().unwrap().to_string())
            .collect();
        let version_name = opt_str(case, "versionName");
        let version_code = int_field(case, "versionCode");
        let version = VersionInfo::normalized(version_name, version_code);
        let input = PageInput {
            package: pkg,
            activity: "ExampleActivity",
            version,
            texts: &text_values,
            now_ms: 1_760_000_000_000,
            utc_offset_ms: 0,
            hour: 12,
            extra_ali_activities: &[],
        };
        let candidates = RuleCandidates {
            compat_rules: None,
            subscriptions: &packs,
            preferred_pack_id: preferred,
        };
        let overrides = overrides_for(case, pkg);
        let out = parse_candidates_with_overrides(input, &candidates, &overrides);
        let expect = case.get("expect").unwrap();
        let expected_amount = int_field(expect, "amountCents");
        let expected_blocked = opt_str(expect, "blocked");
        assert_eq!(
            out.draft.as_ref().map(|d| d.amount),
            expected_amount,
            "case {id} draft"
        );
        assert_eq!(
            blocked_name(out.blocked),
            expected_blocked,
            "case {id} blocked"
        );
    }
}

#[test]
fn source_priority_notice_cases() {
    let raw = std::fs::read(fixture_path()).unwrap();
    let root = v1json::parse_raw(&raw, 1024 * 1024).unwrap();
    for case in root.get("notice").and_then(JsonValue::as_array).unwrap() {
        let id = str_field(case, "id");
        let pkg = str_field(case, "pkg");
        let packs = build_packs(case, "notice");
        let preferred = opt_str(case, "preferred");
        let texts: Vec<String> = case
            .get("texts")
            .and_then(JsonValue::as_array)
            .unwrap()
            .iter()
            .map(|t| t.as_str().unwrap().to_string())
            .collect();
        let candidates = RuleCandidates {
            compat_rules: None,
            subscriptions: &packs,
            preferred_pack_id: preferred,
        };
        let overrides = overrides_for(case, pkg);
        let out = parse_notification_candidates_with_overrides(
            pkg,
            &texts,
            1_760_000_000_000,
            12,
            VersionInfo::normalized(Some("8.0.50"), Some(100)),
            &candidates,
            &overrides,
        );
        let expect = case.get("expect").unwrap();
        assert_eq!(
            out.draft.as_ref().map(|d| d.amount),
            int_field(expect, "amountCents"),
            "case {id} draft"
        );
        assert_eq!(
            blocked_name(out.blocked),
            opt_str(expect, "blocked"),
            "case {id} blocked"
        );
    }
}

#[test]
fn source_priority_ocr_cases() {
    let raw = std::fs::read(fixture_path()).unwrap();
    let root = v1json::parse_raw(&raw, 1024 * 1024).unwrap();
    for case in root.get("ocr").and_then(JsonValue::as_array).unwrap() {
        let id = str_field(case, "id");
        let pkg = str_field(case, "pkg");
        let packs = build_packs(case, "ocr");
        let preferred = opt_str(case, "preferred");
        let lines: Vec<OcrLine> = case
            .get("lines")
            .and_then(JsonValue::as_array)
            .unwrap()
            .iter()
            .enumerate()
            .map(|(i, line)| OcrLine {
                text: line.as_str().unwrap().to_string(),
                left: 0,
                top: i as i32 * 20,
                right: 200,
                bottom: i as i32 * 20 + 18,
                conf_permille: 1000,
            })
            .collect();
        let input = OcrInput {
            package: pkg,
            version: VersionInfo::normalized(Some("8.0.50"), Some(100)),
            lines: &lines,
            now_ms: 1_760_000_000_000,
            utc_offset_ms: 0,
            hour: 12,
        };
        let candidates = OcrCandidates {
            subscriptions: &packs,
            preferred_pack_id: preferred,
        };
        let overrides = overrides_for(case, pkg);
        let parsed = rstar_autoparse::ocr::parse_ocr_candidates_with_overrides(
            &input,
            &candidates,
            &overrides,
        )
        .unwrap_or_else(|e| panic!("case {id} failed: {}", e.name()));
        let expect = case.get("expect").unwrap();
        assert_eq!(
            parsed.outcome.draft.as_ref().map(|d| d.amount),
            int_field(expect, "amountCents"),
            "case {id} draft"
        );
        assert_eq!(opt_str(expect, "blocked"), None, "case {id} blocked");
    }
}
