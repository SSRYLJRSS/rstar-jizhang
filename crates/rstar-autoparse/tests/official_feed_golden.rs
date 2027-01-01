//! Official v5 regression golden test (ADR-0112).
//!
//! Replays every frozen case in `tests/fixtures/official-feed-golden-v5.json`
//! exclusively through the v2 engine + `rules-source/official-v2.json` via
//! public APIs (`v2compile::compile_v2_pack`, `parse_candidates_with_overrides`,
//! `parse_notification_candidates_with_overrides`,
//! `ocr::parse_ocr_candidates_with_diag`). Never invokes built-in parsers as an
//! expectation oracle.
//!
//! The pre-v5 191-case golden is archived at
//! `tests/fixtures/archive/official-feed-golden-v2.json` and is not replayed
//! against v5 (it contains removed apps and deprecated scene/rule ids).

#![allow(clippy::unwrap_used, clippy::expect_used)]

use std::path::PathBuf;

use rstar_autoparse::catalog::RuleMode;
use rstar_autoparse::ocr::{
    parse_ocr_candidates_with_diag, OcrCandidates, OcrInput, OcrLine, OcrParsedWithDiag,
};
use rstar_autoparse::overrides::{AppOverride, Overrides, SceneOverride, VersionGroupOverride};
use rstar_autoparse::v1json::{parse_raw, JsonValue, MAX_JSON_BYTES};
use rstar_autoparse::v2compile::{compile_v2_pack, V2CompiledPack};
use rstar_autoparse::{
    parse_candidates_with_overrides, parse_notification_candidates_with_overrides, PageInput,
    PageKind, ParseOutcome, RuleCandidates, VersionInfo,
};
use rstar_core::BillKind;

fn repo_root() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("..")
        .join("..")
}

fn official_v2_path() -> PathBuf {
    repo_root().join("rules-source").join("official-v2.json")
}

fn golden_path() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("tests")
        .join("fixtures")
        .join("official-feed-golden-v5.json")
}

fn load_official_v2_pack() -> V2CompiledPack {
    let raw = std::fs::read(official_v2_path()).expect("read official-v2.json");
    assert_eq!(raw.len(), 186_202, "official-v2.json v5 byte size");
    let json = parse_raw(&raw, MAX_JSON_BYTES).expect("parse official-v2.json");
    let pack =
        compile_v2_pack(&json).expect("compile official-v2.json via v2compile::compile_v2_pack");
    assert_eq!(pack.schema, 2, "official-v2.json must compile as schema 2");
    assert_eq!(pack.version, 5, "official-v2.json must be version 5");
    assert_eq!(pack.min_engine, 2, "official-v2.json minEngine");
    assert_eq!(pack.apps.len(), 4, "official-v2.json app count");
    let scene_count: usize = pack.apps.iter().map(|app| app.scenes.len()).sum();
    let rule_count: usize = pack.apps.iter().map(|app| app.rules.len()).sum();
    assert_eq!(scene_count, 15, "official-v2.json scene count");
    assert_eq!(rule_count, 41, "official-v2.json rule count");
    pack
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

fn parse_mode(s: &str) -> RuleMode {
    match s {
        "a11y" => RuleMode::A11y,
        "notice" => RuleMode::Notice,
        "ocr" => RuleMode::Ocr,
        other => panic!("unknown mode: {other}"),
    }
}

fn parse_overrides(val: Option<&JsonValue>) -> Overrides {
    let Some(obj) = val else {
        return Overrides::empty();
    };
    let apps = obj
        .get("apps")
        .and_then(JsonValue::as_array)
        .map(|arr| {
            arr.iter()
                .map(|item| AppOverride {
                    pkg_spec: item
                        .get("pkgSpec")
                        .and_then(JsonValue::as_str)
                        .unwrap()
                        .to_string(),
                    ignore_version: item
                        .get("ignoreVersion")
                        .and_then(JsonValue::as_bool)
                        .unwrap_or(false),
                })
                .collect()
        })
        .unwrap_or_default();
    let scenes = obj
        .get("scenes")
        .and_then(JsonValue::as_array)
        .map(|arr| {
            arr.iter()
                .map(|item| {
                    let modes_off = item
                        .get("modesOff")
                        .and_then(JsonValue::as_array)
                        .map(|ms| ms.iter().map(|m| parse_mode(m.as_str().unwrap())).collect())
                        .unwrap_or_default();
                    SceneOverride {
                        pkg_spec: item
                            .get("pkgSpec")
                            .and_then(JsonValue::as_str)
                            .unwrap()
                            .to_string(),
                        scene_id: item
                            .get("sceneId")
                            .and_then(JsonValue::as_str)
                            .unwrap()
                            .to_string(),
                        enabled: item.get("enabled").and_then(JsonValue::as_bool),
                        modes_off,
                    }
                })
                .collect()
        })
        .unwrap_or_default();
    let version_groups = obj
        .get("versionGroups")
        .and_then(JsonValue::as_array)
        .map(|arr| {
            arr.iter()
                .map(|item| VersionGroupOverride {
                    app_key: item
                        .get("appKey")
                        .and_then(JsonValue::as_str)
                        .unwrap()
                        .to_string(),
                    group_id: item
                        .get("groupId")
                        .and_then(JsonValue::as_str)
                        .unwrap()
                        .to_string(),
                })
                .collect()
        })
        .unwrap_or_default();
    Overrides {
        loaded: true,
        apps,
        scenes,
        version_groups,
    }
}

fn check_opt_str(diffs: &mut Vec<String>, field: &str, actual: Option<&str>, expect: Option<&str>) {
    if actual != expect {
        diffs.push(format!("{field}: expect={expect:?} actual={actual:?}"));
    }
}

fn compare_outcome(diffs: &mut Vec<String>, actual: &ParseOutcome, expect: &JsonValue) {
    let exp_page = expect.get("page").and_then(JsonValue::as_str).unwrap();
    let act_page = page_name(actual.page);
    if act_page != exp_page {
        diffs.push(format!("page: expect={exp_page:?} actual={act_page:?}"));
    }
    let exp_scene = expect.get("sceneId").and_then(JsonValue::as_str).unwrap();
    let act_scene = actual.scene_id.as_str();
    if act_scene != exp_scene {
        diffs.push(format!(
            "sceneId: expect={exp_scene:?} actual={act_scene:?}"
        ));
    }
    check_opt_str(
        diffs,
        "blocked",
        actual.blocked.map(|b| b.as_str()),
        expect.get("blocked").and_then(JsonValue::as_str),
    );
    check_opt_str(
        diffs,
        "accountName",
        actual.account_name.as_deref(),
        expect.get("accountName").and_then(JsonValue::as_str),
    );
    check_opt_str(
        diffs,
        "targetAccountName",
        actual.target_account_name.as_deref(),
        expect.get("targetAccountName").and_then(JsonValue::as_str),
    );
    check_opt_str(
        diffs,
        "categoryName",
        actual.category_name.as_deref(),
        expect.get("categoryName").and_then(JsonValue::as_str),
    );
    check_opt_str(
        diffs,
        "merchant",
        actual.merchant.as_deref(),
        expect.get("merchant").and_then(JsonValue::as_str),
    );
    check_opt_str(
        diffs,
        "orderId",
        actual.order_id.as_deref(),
        expect.get("orderId").and_then(JsonValue::as_str),
    );

    let exp_draft = expect.get("draft").unwrap();
    match (actual.draft.as_ref(), exp_draft) {
        (None, JsonValue::Null) => {}
        (Some(d), JsonValue::Null) => {
            diffs.push(format!(
                "draft: expect=null actual={{kind:{:?}, amount:{}, occurredAt:{}, note:{:?}, source:{:?}}}",
                kind_name(d.kind),
                d.amount,
                d.occurred_at,
                d.note,
                d.source
            ));
        }
        (None, _) => {
            diffs.push("draft: expect=Some(..) actual=null".to_string());
        }
        (Some(d), obj) => {
            let ek = obj.get("kind").and_then(JsonValue::as_str).unwrap();
            let ak = kind_name(d.kind);
            if ak != ek {
                diffs.push(format!("draft.kind: expect={ek:?} actual={ak:?}"));
            }
            let ea = obj.get("amountCents").and_then(JsonValue::as_i64).unwrap();
            if d.amount != ea {
                diffs.push(format!(
                    "draft.amountCents: expect={ea} actual={}",
                    d.amount
                ));
            }
            let eo = obj.get("occurredAtMs").and_then(JsonValue::as_i64).unwrap();
            if d.occurred_at != eo {
                diffs.push(format!(
                    "draft.occurredAtMs: expect={eo} actual={}",
                    d.occurred_at
                ));
            }
            let en = obj.get("note").and_then(JsonValue::as_str).unwrap();
            if d.note != en {
                diffs.push(format!("draft.note: expect={en:?} actual={:?}", d.note));
            }
            let es = obj.get("source").and_then(JsonValue::as_str).unwrap();
            if d.source != es {
                diffs.push(format!("draft.source: expect={es:?} actual={:?}", d.source));
            }
        }
    }
}

fn compare_ocr_ok(diffs: &mut Vec<String>, res: &OcrParsedWithDiag, expect: &JsonValue) {
    compare_outcome(diffs, &res.parsed.outcome, expect);
    let exp_cur = expect.get("currency").and_then(JsonValue::as_str).unwrap();
    if res.parsed.currency != exp_cur {
        diffs.push(format!(
            "currency: expect={exp_cur:?} actual={:?}",
            res.parsed.currency
        ));
    }
    let notes = expect.get("notes").unwrap();
    let exp_vu = notes
        .get("versionUnknown")
        .and_then(JsonValue::as_bool)
        .unwrap();
    if res.parsed.notes.version_unknown != exp_vu {
        diffs.push(format!(
            "notes.versionUnknown: expect={exp_vu} actual={}",
            res.parsed.notes.version_unknown
        ));
    }
    let exp_lc = notes
        .get("lowConfidence")
        .and_then(JsonValue::as_bool)
        .unwrap();
    if res.parsed.notes.low_confidence != exp_lc {
        diffs.push(format!(
            "notes.lowConfidence: expect={exp_lc} actual={}",
            res.parsed.notes.low_confidence
        ));
    }
    if res.diag.low_confidence != exp_lc {
        diffs.push(format!(
            "diag.lowConfidence: expect={exp_lc} actual={}",
            res.diag.low_confidence
        ));
    }
    let exp_mc = expect
        .get("minConfPermille")
        .and_then(JsonValue::as_i64)
        .unwrap() as i32;
    if res.parsed.min_conf_permille != exp_mc {
        diffs.push(format!(
            "minConfPermille: expect={exp_mc} actual={}",
            res.parsed.min_conf_permille
        ));
    }
    if res.diag.min_conf_permille != exp_mc {
        diffs.push(format!(
            "diag.minConfPermille: expect={exp_mc} actual={}",
            res.diag.min_conf_permille
        ));
    }
    check_opt_str(
        diffs,
        "diag.ruleId",
        res.diag.rule_id.as_deref(),
        expect.get("ruleId").and_then(JsonValue::as_str),
    );
    let exp_ps = expect
        .get("parsedSceneId")
        .and_then(JsonValue::as_str)
        .unwrap();
    if res.parsed.scene_id.as_str() != exp_ps {
        diffs.push(format!(
            "parsedSceneId: expect={exp_ps:?} actual={:?}",
            res.parsed.scene_id.as_str()
        ));
    }
    if res.diag.budget_exceeded {
        diffs.push("diag.budgetExceeded: expect=false actual=true".to_string());
    }
    if res.diag.reason.is_some() {
        diffs.push(format!(
            "diag.reason: expect=None actual={:?}",
            res.diag.reason
        ));
    }
}

#[test]
fn official_feed_golden_v5_matches_all_cases() {
    let pack = load_official_v2_pack();
    let subs = [pack];
    let rcands = RuleCandidates {
        compat_rules: None,
        subscriptions: &subs,
        preferred_pack_id: None,
    };
    let ocands = OcrCandidates {
        subscriptions: &subs,
        preferred_pack_id: None,
    };
    // 候选结构本身已无 builtin 字段（编译期证明）；运行期再断言只剩官方 v2 订阅。
    assert!(rcands.compat_rules.is_none());
    assert_eq!(rcands.subscriptions.len(), 1);
    assert_eq!(rcands.subscriptions[0].id, "rstar.official");
    assert_eq!(rcands.subscriptions[0].schema, 2);
    assert_eq!(ocands.subscriptions.len(), 1);

    let raw = std::fs::read(golden_path()).expect("read official-feed-golden-v5.json");
    let doc = parse_raw(&raw, 4 * 1024 * 1024).expect("parse official-feed-golden-v5.json");
    assert_eq!(
        doc.get("schemaVersion").and_then(JsonValue::as_i64),
        Some(2)
    );
    assert_eq!(
        doc.get("officialVersion").and_then(JsonValue::as_i64),
        Some(5)
    );
    assert_eq!(
        doc.get("packBytes").and_then(JsonValue::as_i64),
        Some(186_202)
    );
    assert_eq!(doc.get("apps").and_then(JsonValue::as_i64), Some(4));
    assert_eq!(doc.get("scenes").and_then(JsonValue::as_i64), Some(15));
    assert_eq!(doc.get("rules").and_then(JsonValue::as_i64), Some(41));
    assert_eq!(doc.get("caseCount").and_then(JsonValue::as_i64), Some(86));
    let cases = doc
        .get("cases")
        .and_then(JsonValue::as_array)
        .expect("cases array missing");
    assert_eq!(
        doc.get("caseCount").and_then(JsonValue::as_i64),
        Some(cases.len() as i64)
    );
    let count_prefix = |prefix: &str| {
        cases
            .iter()
            .filter(|c| {
                c.get("id")
                    .and_then(JsonValue::as_str)
                    .is_some_and(|id| id.starts_with(prefix))
            })
            .count()
    };
    let count_app = |app: &str| {
        cases
            .iter()
            .filter(|c| c.get("app").and_then(JsonValue::as_str) == Some(app))
            .count()
    };
    assert_eq!(count_app("jd"), 11, "jd golden cases");
    assert_eq!(count_app("meituan"), 9, "meituan golden cases");
    assert_eq!(count_prefix("v3."), 45, "v3 fixture golden cases");
    assert_eq!(
        count_prefix("baseline38.wechat.a11y."),
        6,
        "old WeChat a11y baseline cases"
    );
    assert_eq!(count_prefix("v5_routing."), 7, "WeChat routing cases");
    assert_eq!(count_prefix("v5_overrides."), 8, "override cases");

    let mut failures = Vec::new();
    for case in cases {
        let id = case.get("id").and_then(JsonValue::as_str).unwrap();
        let mode = case.get("mode").and_then(JsonValue::as_str).unwrap();
        let inp = case.get("input").expect("input missing");
        let expect = case.get("expect").expect("expect missing");
        let expect_kind = expect.get("kind").and_then(JsonValue::as_str).unwrap();
        let pkg = inp.get("package").and_then(JsonValue::as_str).unwrap();
        let act = inp
            .get("activity")
            .and_then(JsonValue::as_str)
            .unwrap_or("");
        let vname = inp
            .get("versionName")
            .and_then(JsonValue::as_str)
            .filter(|s| !s.is_empty());
        let vcode = inp.get("versionCode").and_then(JsonValue::as_i64);
        let version = VersionInfo::normalized(vname, vcode);
        let now_ms = inp.get("nowMs").and_then(JsonValue::as_i64).unwrap();
        let utc_offset_ms = inp
            .get("utcOffsetMs")
            .and_then(JsonValue::as_i64)
            .unwrap_or(0);
        let hour = inp.get("hour").and_then(JsonValue::as_i64).unwrap() as u32;
        let overrides = parse_overrides(case.get("overrides"));

        let mut diffs = Vec::new();
        match mode {
            "a11y" => {
                assert_eq!(expect_kind, "outcome", "case {id}");
                let texts: Vec<String> = inp
                    .get("texts")
                    .and_then(JsonValue::as_array)
                    .map(|arr| {
                        arr.iter()
                            .map(|v| v.as_str().unwrap().to_string())
                            .collect()
                    })
                    .unwrap_or_default();
                let extra_ali: Vec<String> = inp
                    .get("extraAliActivities")
                    .and_then(JsonValue::as_array)
                    .map(|arr| {
                        arr.iter()
                            .map(|v| v.as_str().unwrap().to_string())
                            .collect()
                    })
                    .unwrap_or_default();
                let out = parse_candidates_with_overrides(
                    PageInput {
                        package: pkg,
                        activity: act,
                        version,
                        texts: &texts,
                        now_ms,
                        utc_offset_ms,
                        hour,
                        extra_ali_activities: &extra_ali,
                    },
                    &rcands,
                    &overrides,
                );
                compare_outcome(&mut diffs, &out, expect);
            }
            "notice" => {
                assert_eq!(expect_kind, "outcome", "case {id}");
                let texts: Vec<String> = inp
                    .get("texts")
                    .and_then(JsonValue::as_array)
                    .map(|arr| {
                        arr.iter()
                            .map(|v| v.as_str().unwrap().to_string())
                            .collect()
                    })
                    .unwrap_or_default();
                let out = parse_notification_candidates_with_overrides(
                    pkg, &texts, now_ms, hour, version, &rcands, &overrides,
                );
                compare_outcome(&mut diffs, &out, expect);
            }
            "ocr" => {
                let lines: Vec<OcrLine> = inp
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
                                right: item.get("right").and_then(JsonValue::as_i64).unwrap()
                                    as i32,
                                bottom: item.get("bottom").and_then(JsonValue::as_i64).unwrap()
                                    as i32,
                                conf_permille: item
                                    .get("confPermille")
                                    .and_then(JsonValue::as_i64)
                                    .unwrap() as i32,
                            })
                            .collect()
                    })
                    .unwrap_or_default();
                let actual = parse_ocr_candidates_with_diag(
                    &OcrInput {
                        package: pkg,
                        version,
                        lines: &lines,
                        now_ms,
                        utc_offset_ms,
                        hour,
                    },
                    &ocands,
                    &overrides,
                );
                match (expect_kind, &actual) {
                    ("ocr_ok", Ok(res)) => compare_ocr_ok(&mut diffs, res, expect),
                    ("ocr_err", Err(err)) => {
                        let exp_err = expect.get("error").and_then(JsonValue::as_str).unwrap();
                        if err.name() != exp_err {
                            diffs.push(format!(
                                "ocrError: expect={exp_err:?} actual={:?}",
                                err.name()
                            ));
                        }
                    }
                    ("ocr_ok", Err(err)) => {
                        diffs.push(format!("ocrResult: expect=Ok actual=Err({:?})", err.name()));
                    }
                    ("ocr_err", Ok(res)) => {
                        let exp_err = expect.get("error").and_then(JsonValue::as_str).unwrap();
                        diffs.push(format!(
                            "ocrResult: expect=Err({exp_err:?}) actual=Ok(rule={:?}, amount={:?})",
                            res.diag.rule_id,
                            res.parsed.outcome.draft.as_ref().map(|d| d.amount)
                        ));
                    }
                    (other, _) => panic!("case {id}: unknown ocr expect kind {other}"),
                }
            }
            other => panic!("case {id}: unknown mode {other}"),
        }

        if !diffs.is_empty() {
            failures.push(format!("[{id}]\n  {}", diffs.join("\n  ")));
        }
    }

    assert!(
        failures.is_empty(),
        "official-feed-golden-v5 mismatches ({}/{} cases):\n{}",
        failures.len(),
        cases.len(),
        failures.join("\n")
    );
}

fn collect_ocr_line_selects(
    rule_id: &str,
    steps: &[JsonValue],
    path: &str,
    hits: &mut usize,
    failures: &mut Vec<String>,
) {
    for (idx, step) in steps.iter().enumerate() {
        let step_path = format!("{path}[{idx}]");
        let Some(op) = step.get("op").and_then(JsonValue::as_str) else {
            continue;
        };
        if op == "select" && step.get("source").and_then(JsonValue::as_str) == Some("ocr.lines") {
            if step.get("sort").and_then(JsonValue::as_str) == Some("ocrRows") {
                *hits += 1;
            } else {
                failures.push(format!(
                    "rule {rule_id} {step_path}: ocr.lines select missing sort=\"ocrRows\""
                ));
            }
        }
        if op == "branch" {
            if let Some(then_steps) = step.get("then").and_then(JsonValue::as_array) {
                collect_ocr_line_selects(
                    rule_id,
                    then_steps,
                    &format!("{step_path}.then"),
                    hits,
                    failures,
                );
            }
            if let Some(else_steps) = step.get("else").and_then(JsonValue::as_array) {
                collect_ocr_line_selects(
                    rule_id,
                    else_steps,
                    &format!("{step_path}.else"),
                    hits,
                    failures,
                );
            }
        }
    }
}

#[test]
#[allow(clippy::print_stdout)]
fn official_v2_ocr_lines_selects_use_ocr_rows_sort() {
    let raw = std::fs::read(official_v2_path()).expect("read official-v2.json");
    let doc = parse_raw(&raw, MAX_JSON_BYTES).expect("parse official-v2.json");
    let apps = doc
        .get("apps")
        .and_then(JsonValue::as_array)
        .expect("apps array missing");
    let mut hits = 0usize;
    let mut failures = Vec::new();
    for app in apps {
        let Some(rules) = app.get("rules").and_then(JsonValue::as_array) else {
            continue;
        };
        for rule in rules {
            if rule.get("mode").and_then(JsonValue::as_str) != Some("ocr") {
                continue;
            }
            let rule_id = rule
                .get("id")
                .and_then(JsonValue::as_str)
                .expect("rule id missing");
            let Some(steps) = rule.get("steps").and_then(JsonValue::as_array) else {
                continue;
            };
            collect_ocr_line_selects(rule_id, steps, "steps", &mut hits, &mut failures);
        }
    }
    assert!(failures.is_empty(), "{}", failures.join("\n"));
    assert!(
        hits >= 65,
        "expected at least 65 ocr.lines selects with sort=\"ocrRows\", found {hits}"
    );
    println!("ocr.lines selects with sort=\"ocrRows\": {hits}");
}
