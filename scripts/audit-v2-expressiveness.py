#!/usr/bin/env python3
"""Audit rule-pack-v2 official source expressiveness with three-way parity.

Standard library only (reuses `skills/rstar-rule-author/scripts` modules).
Compares three independent evaluations on all 38 synthetic cases in
`rules-source/expressiveness-cases-v2.json`:

1. Real Rust built-in oracle (`cargo test -p rstar-autoparse --test expressiveness_oracle`
   with `RSTAR_ORACLE_DUMP=1`, plus built-in full `source`/`hints`/`ocrDiag` dump).
2. Rust v2 engine (temporary crate under `target/audit-v2-runner` calling public
   APIs: `v2compile::compile_v2_pack`, `v1rules::compile_pack`,
   `parse_candidates_with_overrides`, `parse_notification_candidates_with_overrides`,
   `ocr::parse_ocr_candidates_with_diag`).
3. Python v2 simulator (`skills/rstar-rule-author/scripts/rule_sim.py:simulate_v2_packs`).

Usage:
  python scripts/audit-v2-expressiveness.py --check
  python scripts/audit-v2-expressiveness.py --write
"""

import hashlib
import json
import os
import re
import shutil
import subprocess
import sys

sys.dont_write_bytecode = True

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SKILL_SCRIPTS = os.path.join(ROOT, "skills", "rstar-rule-author", "scripts")
sys.path.insert(0, SKILL_SCRIPTS)

from rule_common import MAX_JSON_BYTES, RuleError, parse_raw  # noqa: E402
from rule_sim import empty_overrides, simulate_v2_packs  # noqa: E402
from rule_validate import compile_v2_pack  # noqa: E402

CASES_V1_PATH = os.path.join(ROOT, "rules-source", "expressiveness-cases.json")
CASES_V2_PATH = os.path.join(ROOT, "rules-source", "expressiveness-cases-v2.json")
OFFICIAL_V2_PATH = os.path.join(ROOT, "rules-source", "official-v2.json")
RESULT_V2_PATH = os.path.join(ROOT, "rules-source", "expressiveness-v2-result.json")
REPORT_V2_PATH = os.path.join(ROOT, "docs", "reports", "v2-expressiveness-audit.md")

EXPECTED_APPS = 10
EXPECTED_SCENES = 29
EXPECTED_CASES = 38
EXPECTED_SCENE_MODES = 37
MAX_RULES = 200
TARGET_PACK_BYTES = 300 * 1024

AUDIT_COMPLETED_AT = "2026-12-26"
CONFIRMED_BY = (
    "owner Q77-2=A (2026-12-21); V2-5 golden / V2-6 URL switch / V2-6S seed or transition / "
    "V2-7 built-in removal pending"
)
CONFIRMED_AT = "2026-12-21"

SYNTHETIC_ORDER_ALLOWLIST = {"4200001234567890"}

RUST_MAIN_RS = r"""
#![allow(clippy::unwrap_used, clippy::expect_used, clippy::print_stdout)]

use rstar_autoparse::ocr::{
    parse_ocr, parse_ocr_candidates_with_diag, OcrCandidates, OcrInput, OcrLine,
};
use rstar_autoparse::overrides::Overrides;
use rstar_autoparse::v1json::{parse_raw, JsonValue, MAX_JSON_BYTES};
use rstar_autoparse::v1rules::compile_pack;
use rstar_autoparse::v2compile::compile_v2_pack;
use rstar_autoparse::{
    parse, parse_candidates_with_overrides, parse_notification,
    parse_notification_candidates_with_overrides, PageInput, PageKind, RuleCandidates,
    VersionInfo,
};
use rstar_core::BillKind;
use std::path::PathBuf;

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
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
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
    &'a str,
);

type HintsTuple<'a> = (&'a str, &'a str, &'a str, &'a str, Option<&'a str>);

fn outcome_to_json(
    scene_id: &str,
    page: Option<&str>,
    draft: Option<DraftTuple<'_>>,
    reason: Option<&str>,
    hints: Option<HintsTuple<'_>>,
    ocr_diag: Option<(i32, bool, Option<&str>, Option<&str>)>,
) -> String {
    let draft_json = match draft {
        Some((kind, amount, occ, note, merchant, acc, tgt, cat, order_id, currency, source)) => {
            format!(
                "{{\"kind\":{},\"amountCents\":{},\"occurredAtMs\":{},\"note\":{},\"merchant\":{},\"accountName\":{},\"targetAccountName\":{},\"categoryName\":{},\"orderId\":{},\"currency\":{},\"source\":{}}}",
                json_escape(kind),
                amount,
                occ,
                json_escape(note),
                json_escape(merchant),
                json_escape(acc),
                json_escape(tgt),
                json_escape(cat),
                opt_str_json(order_id),
                opt_str_json(currency),
                json_escape(source),
            )
        }
        None => "null".to_string(),
    };
    let hints_json = match hints {
        Some((merchant, acc, tgt, cat, order_id)) => format!(
            "{{\"merchant\":{},\"accountName\":{},\"targetAccountName\":{},\"categoryName\":{},\"orderId\":{}}}",
            json_escape(merchant),
            json_escape(acc),
            json_escape(tgt),
            json_escape(cat),
            opt_str_json(order_id),
        ),
        None => "null".to_string(),
    };
    let diag_json = match ocr_diag {
        Some((min_conf, low_conf, rule_id, err_name)) => format!(
            "{{\"minConfPermille\":{},\"lowConfidence\":{},\"ruleId\":{},\"error\":{}}}",
            min_conf,
            if low_conf { "true" } else { "false" },
            opt_str_json(rule_id),
            opt_str_json(err_name),
        ),
        None => "null".to_string(),
    };
    format!(
        "{{\"sceneId\":{},\"page\":{},\"draft\":{},\"reason\":{},\"hints\":{},\"ocrDiag\":{}}}",
        json_escape(scene_id),
        opt_str_json(page),
        draft_json,
        opt_str_json(reason),
        hints_json,
        diag_json,
    )
}

fn fmt_non_ocr(out: &rstar_autoparse::ParseOutcome) -> String {
    let draft = out.draft.as_ref().map(|d| {
        (
            kind_name(d.kind),
            d.amount,
            d.occurred_at,
            d.note.as_str(),
            out.merchant.as_deref().unwrap_or(""),
            out.account_name.as_deref().unwrap_or(""),
            out.target_account_name.as_deref().unwrap_or(""),
            out.category_name.as_deref().unwrap_or(""),
            out.order_id.as_deref(),
            None,
            d.source.as_str(),
        )
    });
    let hints = if out.draft.is_none() {
        Some((
            out.merchant.as_deref().unwrap_or(""),
            out.account_name.as_deref().unwrap_or(""),
            out.target_account_name.as_deref().unwrap_or(""),
            out.category_name.as_deref().unwrap_or(""),
            out.order_id.as_deref(),
        ))
    } else {
        None
    };
    outcome_to_json(
        out.scene_id.as_str(),
        Some(page_name(out.page)),
        draft,
        out.blocked.map(|b| b.as_str()),
        hints,
        None,
    )
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let pack_path = PathBuf::from(&args[1]);
    let cases_path = PathBuf::from(&args[2]);

    let pack_raw = std::fs::read(&pack_path).expect("read official-v2.json");
    let pack_json = parse_raw(&pack_raw, MAX_JSON_BYTES).expect("parse official-v2.json");
    compile_v2_pack(&pack_json).expect("compile_v2_pack failed");
    let pack = compile_pack(&pack_json).expect("compile_pack failed");
    let subs = [pack];
    let rcands = RuleCandidates {
        builtin: None,
        subscriptions: &subs,
        preferred_pack_id: None,
    };
    let ocands = OcrCandidates {
        builtin: &[],
        subscriptions: &subs,
        preferred_pack_id: None,
    };
    let empty_ov = Overrides::empty();

    let cases_raw = std::fs::read(&cases_path).expect("read expressiveness-cases-v2.json");
    let cases_doc = parse_raw(&cases_raw, MAX_JSON_BYTES).expect("parse cases-v2");
    let cases = cases_doc
        .get("cases")
        .and_then(JsonValue::as_array)
        .expect("cases array missing");

    for case in cases {
        let case_id = case.get("caseId").and_then(JsonValue::as_str).unwrap();
        let inp = case.get("input").expect("input missing");
        let mode = inp.get("mode").and_then(JsonValue::as_str).unwrap();
        let package = inp.get("package").and_then(JsonValue::as_str).unwrap();
        let activity = inp.get("activity").and_then(JsonValue::as_str).unwrap_or("");
        let version_name = inp
            .get("versionName")
            .and_then(JsonValue::as_str)
            .filter(|s| !s.is_empty());
        let version_code = inp.get("versionCode").and_then(JsonValue::as_i64);
        let now_ms = inp.get("nowMs").and_then(JsonValue::as_i64).unwrap();
        let hour = inp.get("hour").and_then(JsonValue::as_i64).unwrap() as u32;
        let utc_offset_ms = inp.get("utcOffsetMs").and_then(JsonValue::as_i64).unwrap_or(0);
        let version = VersionInfo::normalized(version_name, version_code);

        let (v2_json, bi_json) = match mode {
            "a11y" => {
                let texts: Vec<String> = inp
                    .get("a11y")
                    .and_then(|v| v.get("texts"))
                    .and_then(JsonValue::as_array)
                    .map(|arr| arr.iter().map(|v| v.as_str().unwrap().to_string()).collect())
                    .unwrap_or_default();
                let o = parse_candidates_with_overrides(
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
                    &rcands,
                    &empty_ov,
                );
                let bi = parse(PageInput {
                    package,
                    activity,
                    version,
                    texts: &texts,
                    now_ms,
                    utc_offset_ms,
                    hour,
                    extra_ali_activities: &[],
                });
                (fmt_non_ocr(&o), fmt_non_ocr(&bi))
            }
            "notice" => {
                let texts: Vec<String> = inp
                    .get("notice")
                    .and_then(|v| v.get("texts"))
                    .and_then(JsonValue::as_array)
                    .map(|arr| arr.iter().map(|v| v.as_str().unwrap().to_string()).collect())
                    .unwrap_or_default();
                let o = parse_notification_candidates_with_overrides(
                    package, &texts, now_ms, hour, version, &rcands, &empty_ov,
                );
                let bi = parse_notification(package, &texts, now_ms, hour);
                (fmt_non_ocr(&o), fmt_non_ocr(&bi))
            }
            "ocr" => {
                let lines: Vec<OcrLine> = inp
                    .get("ocr")
                    .and_then(|v| v.get("lines"))
                    .and_then(JsonValue::as_array)
                    .map(|arr| {
                        arr.iter()
                            .map(|item| OcrLine {
                                text: item.get("text").and_then(JsonValue::as_str).unwrap().to_string(),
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
                let oin = OcrInput {
                    package,
                    version,
                    lines: &lines,
                    now_ms,
                    utc_offset_ms,
                    hour,
                };
                let v2_s = match parse_ocr_candidates_with_diag(&oin, &ocands, &empty_ov) {
                    Ok(r) => {
                        let p = &r.parsed;
                        let o = &p.outcome;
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
                                Some(p.currency.as_str()),
                                d.source.as_str(),
                            )
                        });
                        outcome_to_json(
                            p.scene_id.as_str(),
                            Some(page_name(o.page)),
                            draft,
                            None,
                            None,
                            Some((
                                r.diag.min_conf_permille,
                                r.diag.low_confidence,
                                r.diag.rule_id.as_deref(),
                                None,
                            )),
                        )
                    }
                    Err(err) => outcome_to_json(
                        "",
                        None,
                        None,
                        Some(err.name()),
                        None,
                        Some((1000, false, None, Some(err.name()))),
                    ),
                };
                let bi_s = match parse_ocr(&oin) {
                    Ok(p) => {
                        let o = &p.outcome;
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
                                Some(p.currency.as_str()),
                                d.source.as_str(),
                            )
                        });
                        outcome_to_json(
                            p.scene_id.as_str(),
                            Some(page_name(o.page)),
                            draft,
                            None,
                            None,
                            Some((p.min_conf_permille, p.notes.low_confidence, p.rule_id, None)),
                        )
                    }
                    Err(err) => outcome_to_json(
                        "",
                        None,
                        None,
                        Some(err.name()),
                        None,
                        Some((1000, false, None, Some(err.name()))),
                    ),
                };
                (v2_s, bi_s)
            }
            other => panic!("unknown mode: {other}"),
        };
        println!(
            "TRIPLE_JSON:{{\"caseId\":{},\"rustV2\":{},\"builtinFull\":{}}}",
            json_escape(case_id),
            v2_json,
            bi_json
        );
    }
}
"""


def read_json(path):
    with open(path, "rb") as handle:
        raw = handle.read()
    if len(raw) > MAX_JSON_BYTES:
        raise SystemExit("file_too_large: %s" % path)
    try:
        text = raw.decode("utf-8", "strict")
    except UnicodeDecodeError:
        raise SystemExit("invalid_utf8: %s" % path)
    if text.startswith("\ufeff"):
        text = text[1:]
    return json.loads(text), raw


def json_bytes(value):
    return (json.dumps(value, ensure_ascii=False, indent=2) + "\n").encode("utf-8")


def run_rust_oracle():
    env = os.environ.copy()
    env["RSTAR_ORACLE_DUMP"] = "1"
    proc = subprocess.run(
        [
            "cargo",
            "test",
            "-p",
            "rstar-autoparse",
            "--test",
            "expressiveness_oracle",
            "--",
            "--nocapture",
        ],
        cwd=ROOT,
        env=env,
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
    )
    if proc.returncode != 0:
        sys.stderr.write("FAIL real Rust built-in oracle failed (exit %d)\n" % proc.returncode)
        if proc.stdout:
            sys.stderr.write(proc.stdout[-4000:] + "\n")
        if proc.stderr:
            sys.stderr.write(proc.stderr[-4000:] + "\n")
        raise SystemExit(1)
    oracle = {}
    for line in proc.stdout.splitlines():
        if line.startswith("ORACLE_JSON:"):
            obj = json.loads(line[len("ORACLE_JSON:"):])
            oracle[obj["caseId"]] = obj["expect"]
    return oracle


def run_rust_v2_runner():
    crate_dir = os.path.join(ROOT, "target", "audit-v2-runner")
    src_dir = os.path.join(crate_dir, "src")
    os.makedirs(src_dir, exist_ok=True)
    try:
        autoparse_path = os.path.join(ROOT, "crates", "rstar-autoparse").replace("\\", "/")
        core_path = os.path.join(ROOT, "crates", "rstar-core").replace("\\", "/")
        cargo_toml = (
            "[workspace]\n\n"
            "[package]\n"
            'name = "audit-v2-runner"\n'
            'version = "0.1.0"\n'
            'edition = "2021"\n\n'
            "[dependencies]\n"
            'rstar-autoparse = { path = "%s" }\n'
            'rstar-core = { path = "%s" }\n' % (autoparse_path, core_path)
        )
        with open(os.path.join(crate_dir, "Cargo.toml"), "wb") as handle:
            handle.write(cargo_toml.encode("utf-8"))
        with open(os.path.join(src_dir, "main.rs"), "wb") as handle:
            handle.write(RUST_MAIN_RS.encode("utf-8"))

        env = os.environ.copy()
        env["CARGO_TARGET_DIR"] = os.path.join(ROOT, "target")
        proc = subprocess.run(
            [
                "cargo",
                "run",
                "--quiet",
                "--manifest-path",
                os.path.join(crate_dir, "Cargo.toml"),
                "--",
                OFFICIAL_V2_PATH,
                CASES_V2_PATH,
            ],
            cwd=ROOT,
            env=env,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
        )
        if proc.returncode != 0:
            sys.stderr.write("FAIL Rust v2 runner failed (exit %d)\n" % proc.returncode)
            if proc.stdout:
                sys.stderr.write(proc.stdout[-4000:] + "\n")
            if proc.stderr:
                sys.stderr.write(proc.stderr[-4000:] + "\n")
            raise SystemExit(1)

        out = {}
        for line in proc.stdout.splitlines():
            if line.startswith("TRIPLE_JSON:"):
                obj = json.loads(line[len("TRIPLE_JSON:"):])
                out[obj["caseId"]] = (obj["rustV2"], obj["builtinFull"])
        return out
    finally:
        shutil.rmtree(crate_dir, ignore_errors=True)


def load_official_v2():
    obj, raw = read_json(OFFICIAL_V2_PATH)
    try:
        value = parse_raw(raw, MAX_JSON_BYTES)
        compile_v2_pack(value)
    except RuleError as exc:
        raise SystemExit("official-v2.json invalid: %s (%s)" % (exc.code, exc.field))
    if obj.get("schema") != 2 or obj.get("minEngine") != 2:
        raise SystemExit("official-v2.json schema/minEngine must be 2")
    if obj.get("id") != "rstar.official":
        raise SystemExit("official-v2.json id must be rstar.official")
    if obj.get("checkUpdateUrl") != "official.check.json":
        raise SystemExit("official-v2.json checkUpdateUrl must be official.check.json")
    apps = obj.get("apps") or []
    if len(apps) != EXPECTED_APPS:
        raise SystemExit("official-v2.json expected %d apps, got %d" % (EXPECTED_APPS, len(apps)))
    if apps[0].get("packageNames") != ["com.eg.android.AlipayGphone"]:
        raise SystemExit("official-v2.json apps[0] must be alipay")
    if apps[1].get("packageNames") != ["com.mybank.android.phone"]:
        raise SystemExit("official-v2.json apps[1] must be mybank")
    scenes = sum(len(app.get("scenes") or []) for app in apps)
    rules = sum(len(app.get("rules") or []) for app in apps)
    if scenes != EXPECTED_SCENES:
        raise SystemExit("official-v2.json expected %d scenes, got %d" % (EXPECTED_SCENES, scenes))
    if rules > MAX_RULES:
        raise SystemExit("official-v2.json rule count %d exceeds %d" % (rules, MAX_RULES))
    sha256 = hashlib.sha256(raw).hexdigest()
    meta = {
        "sourcePath": "rules-source/official-v2.json",
        "id": obj["id"],
        "schema": obj["schema"],
        "version": obj["version"],
        "minEngine": obj["minEngine"],
        "checkUpdateUrl": obj["checkUpdateUrl"],
        "appCount": len(apps),
        "sceneCount": scenes,
        "ruleCount": rules,
        "packBytes": len(raw),
        "targetPackBytes": TARGET_PACK_BYTES,
        "hardMaxPackBytes": MAX_JSON_BYTES,
        "withinTargetBytes": len(raw) <= TARGET_PACK_BYTES,
        "packSha256": sha256,
    }
    return obj, meta


def load_cases_v2(pack_obj):
    v1_doc, _ = read_json(CASES_V1_PATH)
    v2_doc, _ = read_json(CASES_V2_PATH)
    if v2_doc.get("schemaVersion") != 2 or v2_doc.get("spec") != "rule-pack-v2":
        raise SystemExit("expressiveness-cases-v2.json schemaVersion/spec mismatch")
    v1_cases = v1_doc.get("cases") or []
    cases = v2_doc.get("cases") or []
    if len(cases) != EXPECTED_CASES or len(v1_cases) != EXPECTED_CASES:
        raise SystemExit("expected %d cases (v1=%d, v2=%d)" % (EXPECTED_CASES, len(v1_cases), len(cases)))

    pack_rules = {}
    for app in pack_obj["apps"]:
        for rule in app["rules"]:
            pack_rules[rule["id"]] = (app["packageNames"], rule["scene"], rule["mode"])

    seen_ids = set()
    seen_rules = set()
    for idx, (c1, c2) in enumerate(zip(v1_cases, cases)):
        cid = c2.get("caseId")
        if not isinstance(cid, str) or not cid or cid in seen_ids:
            raise SystemExit("case[%d] invalid/duplicate caseId" % idx)
        if cid != c1.get("caseId"):
            raise SystemExit("case[%d] order mismatch vs v1: %s != %s" % (idx, cid, c1.get("caseId")))
        seen_ids.add(cid)
        if c2.get("expect") != c1.get("expect"):
            raise SystemExit("%s expect differs from v1 expressiveness-cases.json" % cid)
        if c2.get("v2Class") != "v2Covered":
            raise SystemExit("%s v2Class must be v2Covered, got %r" % (cid, c2.get("v2Class")))
        rid = c2.get("ruleId")
        if rid not in pack_rules:
            raise SystemExit("%s ruleId %s not found in official-v2.json" % (cid, rid))
        pkgs, scene, mode = pack_rules[rid]
        # v1 expressiveness-cases.json lists douyin without the trailing prefix dot
        # ("com.ss.android.ugc"), while official-v2.json uses CANONICAL_APPS ("com.ss.android.ugc.").
        norm_pack_pkgs = [p.rstrip(".") for p in pkgs]
        norm_case_pkgs = [p.rstrip(".") for p in (c2.get("packageNames") or [])]
        if norm_pack_pkgs != norm_case_pkgs or scene != c2.get("sceneId") or mode != c2.get("mode"):
            raise SystemExit("%s ruleId %s metadata mismatch" % (cid, rid))
        seen_rules.add(rid)

    missing_rules = set(pack_rules.keys()) - seen_rules
    if missing_rules:
        raise SystemExit("official-v2.json rules not covered by cases-v2: %s" % sorted(missing_rules))
    return cases


def build_py_fixture(case):
    inp = case["input"]
    mode = inp["mode"]
    fx = {
        "mode": mode,
        "package": inp["package"],
        "activity": inp.get("activity", ""),
        "versionName": inp.get("versionName", ""),
        "versionCode": inp.get("versionCode", -1),
        "nowMs": inp["nowMs"],
        "ledgerCurrency": inp.get("ledgerCurrency", "CNY"),
        "hour": inp.get("hour", 12),
        "utcOffsetMs": inp.get("utcOffsetMs", 0),
    }
    if mode in ("a11y", "notice"):
        fx["texts"] = list(inp[mode]["texts"])
    else:
        fx["lines"] = [dict(line) for line in inp["ocr"]["lines"]]
    return fx


def normalize_py_result(res, mode):
    draft = res.get("draft")
    if draft is not None:
        d = {
            "kind": draft.get("kind"),
            "amountCents": draft.get("amountCents"),
            "occurredAtMs": draft.get("occurredAtMs"),
            "note": draft.get("note", ""),
            "merchant": draft.get("merchant", ""),
            "accountName": draft.get("accountName", ""),
            "targetAccountName": draft.get("targetAccountName", ""),
            "categoryName": draft.get("categoryName", ""),
            "orderId": draft.get("orderId"),
            "currency": draft.get("currency") if mode == "ocr" else None,
            "source": draft.get("source", ""),
        }
    else:
        d = None

    hints = res.get("hints")
    if hints is not None:
        h = {
            "merchant": hints.get("merchant") or "",
            "accountName": hints.get("accountName") or "",
            "targetAccountName": hints.get("targetAccountName") or "",
            "categoryName": hints.get("categoryName") or "",
            "orderId": hints.get("orderId"),
        }
    elif d is None and mode != "ocr":
        h = {
            "merchant": "",
            "accountName": "",
            "targetAccountName": "",
            "categoryName": "",
            "orderId": None,
        }
    else:
        h = None

    if mode == "ocr":
        diag = res.get("ocrDiag")
        reason = diag.get("error") if d is None and diag else None
        return {
            "sceneId": res.get("sceneId") or "",
            "page": res.get("page") if res.get("page") not in (None, "None") else None,
            "draft": d,
            "reason": reason,
            "hints": None,
            "ocrDiag": diag,
        }

    page = res.get("page")
    if page in (None, "None"):
        page = "Unknown"
    return {
        "sceneId": res.get("sceneId") or "",
        "page": page,
        "draft": d,
        "reason": res.get("blocked"),
        "hints": h,
        "ocrDiag": None,
    }


def strip_for_oracle(full_obj):
    draft = full_obj.get("draft")
    if draft is not None:
        d = {k: v for k, v in draft.items() if k != "source"}
    else:
        d = None
    return {
        "sceneId": full_obj.get("sceneId"),
        "page": full_obj.get("page"),
        "draft": d,
        "reason": full_obj.get("reason"),
    }


def scan_privacy(paths):
    patterns = {
        "abs_windows_path": re.compile(r"[A-Za-z]:\\(?:Users|orca|Program Files|Windows)\\", re.I),
        "users_home": re.compile(r"/Users/[^/\s]+|/home/[^/\s]+|C:/Users/", re.I),
        "email": re.compile(r"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"),
        "url": re.compile(r"https?://[^\s'\"<>]+"),
        "phone_like": re.compile(r"(?<!\d)1[3-9]\d{9}(?!\d)"),
        "token_like": re.compile(r"\b(?:ghp_|github_pat_|sk-|AKIA)[A-Za-z0-9_]{12,}\b"),
        "bankcard_like": re.compile(r"(?<!\d)\d{16,19}(?!\d)"),
    }
    counts = {name: 0 for name in patterns}
    synthetic_orders = 0
    for rel in paths:
        full = os.path.join(ROOT, rel)
        if not os.path.exists(full):
            continue
        text = open(full, "r", encoding="utf-8").read()
        for name, rx in patterns.items():
            matches = rx.findall(text)
            if name == "bankcard_like":
                real = [m for m in matches if m not in SYNTHETIC_ORDER_ALLOWLIST]
                synthetic_orders += len(matches) - len(real)
                counts[name] += len(real)
            else:
                counts[name] += len(matches)
    return counts, synthetic_orders


def evaluate_all():
    pack_obj, pack_meta = load_official_v2()
    cases = load_cases_v2(pack_obj)
    oracle = run_rust_oracle()
    if len(oracle) != len(cases):
        raise SystemExit("FAIL oracle returned %d cases, expected %d" % (len(oracle), len(cases)))
    rust_map = run_rust_v2_runner()
    if len(rust_map) != len(cases):
        raise SystemExit("FAIL Rust v2 runner returned %d cases, expected %d" % (len(rust_map), len(cases)))

    records = []
    failures = []
    outcome_counts = {"draft": 0, "emptyDraft": 0, "noMatch": 0}
    for case in cases:
        cid = case["caseId"]
        mode = case["mode"]
        o_exp = oracle[cid]
        c_exp = case["expect"]
        if o_exp != c_exp:
            failures.append("%s: oracle != case.expect" % cid)
            continue

        rust_v2, builtin_full = rust_map[cid]
        if strip_for_oracle(builtin_full) != o_exp:
            failures.append("%s: builtinFull != expressiveness_oracle" % cid)
            continue

        py_raw = simulate_v2_packs([(0, pack_obj)], build_py_fixture(case), empty_overrides())
        py_v2 = normalize_py_result(py_raw, mode)

        diffs = []
        if rust_v2 != builtin_full:
            diffs.append("rust_v2 != builtin")
        if py_v2 != builtin_full:
            diffs.append("py_v2 != builtin")
        if rust_v2 != py_v2:
            diffs.append("rust_v2 != py_v2")

        draft = builtin_full["draft"]
        if draft is not None:
            outcome = "draft"
            expected_matched_rule = case["ruleId"]
        elif py_raw.get("outcome") == "matched":
            outcome = "emptyDraft"
            expected_matched_rule = case["ruleId"]
        else:
            outcome = "noMatch"
            expected_matched_rule = None

        eo = case["expectedOutcome"]
        if eo.get("outcome") != outcome:
            diffs.append("expectedOutcome.outcome=%r != %r" % (eo.get("outcome"), outcome))
        if eo.get("emptyDraft") != (outcome == "emptyDraft"):
            diffs.append("expectedOutcome.emptyDraft mismatch")
        if draft is not None and eo.get("sourcePolicy") != draft["source"]:
            diffs.append("expectedOutcome.sourcePolicy=%r != %r" % (eo.get("sourcePolicy"), draft["source"]))
        if draft is None and outcome == "noMatch" and mode != "ocr" and eo.get("sourcePolicy") is not None:
            diffs.append("expectedOutcome.sourcePolicy must be null for a11y noMatch")

        matched_rule = py_raw.get("matchedRuleId")
        if matched_rule != expected_matched_rule:
            diffs.append("matchedRuleId=%r != expected %r" % (matched_rule, expected_matched_rule))

        if diffs:
            failures.append("%s: %s" % (cid, "; ".join(diffs)))

        outcome_counts[outcome] += 1
        diag = builtin_full.get("ocrDiag")
        records.append(
            {
                "caseId": cid,
                "ruleId": case["ruleId"],
                "builtinRuleId": case["builtinRuleId"],
                "appKey": case["appKey"],
                "packageNames": case["packageNames"],
                "sceneId": case["sceneId"],
                "mode": mode,
                "v2Class": "v2Covered",
                "outcome": outcome,
                "matchedRuleId": matched_rule,
                "page": builtin_full["page"],
                "kind": draft["kind"] if draft else None,
                "amountCents": draft["amountCents"] if draft else None,
                "source": draft["source"] if draft else None,
                "currency": draft["currency"] if draft else None,
                "reason": builtin_full["reason"],
                "ocrError": diag["error"] if diag else None,
                "ocrMinConfPermille": diag["minConfPermille"] if diag else None,
                "ocrLowConfidence": diag["lowConfidence"] if diag else None,
                "threeWayEqual": len(diffs) == 0,
                "diffSummary": "0 diffs (builtin == rust_v2 == py_v2)" if not diffs else "; ".join(diffs),
            }
        )

    if failures:
        for line in failures:
            sys.stderr.write("FAIL %s\n" % line)
        raise SystemExit(1)

    privacy_counts, synthetic_orders = scan_privacy(
        [
            "rules-source/official-v2.json",
            "rules-source/expressiveness-cases-v2.json",
        ]
    )
    if any(value != 0 for value in privacy_counts.values()):
        raise SystemExit("FAIL privacy scan flagged non-zero items: %r" % (privacy_counts,))

    summary = {
        "engineVersion": 2,
        "caseCount": len(records),
        "appCount": len({r["appKey"] for r in records}),
        "sceneCount": len({r["sceneId"] for r in records}),
        "sceneModeCount": len({(r["sceneId"], r["mode"]) for r in records}),
        "v2CoveredCount": sum(1 for r in records if r["v2Class"] == "v2Covered"),
        "partialCoverageCount": 0,
        "excludedCount": 0,
        "zeroCoverageCount": 0,
        "outcomeCounts": outcome_counts,
        "allThreeWayEqual": all(r["threeWayEqual"] for r in records),
        "zeroDiffs": all(r["threeWayEqual"] for r in records),
        "ruleCount": pack_meta["ruleCount"],
        "packBytes": pack_meta["packBytes"],
        "withinTargetBytes": pack_meta["withinTargetBytes"],
        "packSha256": pack_meta["packSha256"],
    }
    if (
        summary["caseCount"] != EXPECTED_CASES
        or summary["appCount"] != EXPECTED_APPS
        or summary["sceneCount"] != EXPECTED_SCENES
        or summary["sceneModeCount"] != EXPECTED_SCENE_MODES
        or summary["v2CoveredCount"] != EXPECTED_CASES
    ):
        raise SystemExit("FAIL unexpected summary counts: %r" % (summary,))

    result = {
        "schemaVersion": 2,
        "auditVersion": 2,
        "spec": "rule-pack-v2",
        "auditCompletedAt": AUDIT_COMPLETED_AT,
        "confirmedBy": CONFIRMED_BY,
        "confirmedAt": CONFIRMED_AT,
        "ownerDecision": {
            "question": "Q77-2",
            "selected": "A",
            "recordedAt": "2026-12-21",
            "meaning": "按审计结果删内置；不在发布版保留整版内置兜底；出现无法表达时停下交 owner 确认 A1/A2/A3，不自动降级为保留整版内置。",
            "v2AuditStatus": "38/38_three_way_equal_pending_v2_5_golden_and_release_gates",
            "pendingBefore77C": [
                "V2-5: official-feed-golden-v2.json（含正向 OCR 与全分支负例）及 gate.sh 接入",
                "V2-6: 活跃官方源切 v2、白名单扩 8 条、consent v2 重弹与迁移/归档验证",
                "V2-6S/O3: 随包官方 v2 种子或过渡版确认与实现",
                "V2-7: owner 发布 rules-feed/v2 与 rules-feed-v2 并通过 --remote、升级矩阵与回滚演练后删内置",
            ],
        },
        "pack": pack_meta,
        "summary": summary,
        "correctionsVsV1Audit": {
            "v1AuditPath": "rules-source/expressiveness-audit-result.json",
            "v1CoveredNote": (
                "77-A v1 审计最终结论为 v1Covered=0、partial=2（alipay/mybank a11y pay_success 仅标准版式子集，"
                "在余额归一/元后缀/退款词/仅支付方式/子串匹配 5 类反例上与内置分叉）、zero-coverage excluded=36。"
            ),
            "sceneCountCorrection": (
                "r1 方案曾将排除清单唯一场景误写为 27；经核对 expressiveness-cases.json 集合，"
                "零覆盖排除唯一场景为 28（合计排除含 2 条部分覆盖为 29）。v1 冻结文件与历史报告按 U9 保持只读不改。"
            ),
            "noticeRuleIdCorrections": [
                "alipay.receive -> alipay.notice.receive",
                "jd.receive -> jd.notice.receive",
                "meituan.receive -> meituan.notice.receive",
                "douyin.receive -> douyin.notice.receive",
            ],
            "caseIdVsRuleIdNote": (
                "5 条 caseId 与 ruleId 不同：alipay.receive/jd.receive/meituan.receive/douyin.receive（见上）"
                "以及 pdd.bill_detail -> pdd.a11y.bill_detail；其余 33 条同名。"
            ),
            "sampleDeviations": [
                "wechat.a11y.bill_detail：合成 fixture 含「已退款」，命中退款否定闸门；三端均为 Unknown/draft=null/reason=null（Python outcome=no_match/no_rule_matched）。V2-4B 已将 cases-v2 的 expectedOutcome 从 emptyDraft 修正为 noMatch，expect 保持与 expressiveness_oracle 一致。",
                "6 条 OCR 合成 fixture 在真实内置 oracle 中均返回错误码（wechat.ocr.pay_detail→NoAmount、alipay.ocr.bill_detail→NoTime、其余 4 条→NoRule）；三端错误码一致，正向 OCR 抽取覆盖留待 V2-5 golden。",
                "jd.a11y.bill_detail 与 pdd.bill_detail 规则命中并 emit.empty=true，三端均为 BillDetail/draft=null（outcome=emptyDraft）。",
                "unionpay.a11y.bill_detail 分支完整性、wechat 账户多轮扫描顺序、通知多关键词商户优先级、dcep/unionpay 分支顺序等长尾分支待 V2-5 全分支 golden 进一步验证。",
            ],
        },
        "privacyScan": {
            "scannedFiles": [
                "rules-source/official-v2.json",
                "rules-source/expressiveness-cases-v2.json",
            ],
            "counts": privacy_counts,
            "syntheticOrderIdAllowlistMatches": synthetic_orders,
            "note": "合成订单号 4200001234567890 来自 v1 既有合成 fixture；无真实账单、截图、邮箱、手机号、令牌或本机绝对路径。",
        },
        "cases": records,
    }
    return result


def build_report(result):
    pack = result["pack"]
    summary = result["summary"]
    oc = summary["outcomeCounts"]
    corr = result["correctionsVsV1Audit"]
    ps = result["privacyScan"]

    lines = [
        "# v2 规则包表达能力审计（V2-4B，三方逐字段一致）",
        "",
        "- 审计日期：%s" % result["auditCompletedAt"],
        "- 官方源：`%s`（`id: %s`，schema %d / version %d / minEngine %d）"
        % (pack["sourcePath"], pack["id"], pack["schema"], pack["version"], pack["minEngine"]),
        "- 官方源体量：`%d` bytes（`%.1f KiB`，目标 `< 300 KiB`，硬上限 `1 MiB`），`%d` App / `%d` 场景 / `%d` 规则（上限 `200`）"
        % (pack["packBytes"], pack["packBytes"] / 1024.0, pack["appCount"], pack["sceneCount"], pack["ruleCount"]),
        "- 官方源 SHA-256：`%s`" % pack["packSha256"],
        "- 输入：`rules-source/expressiveness-cases-v2.json`（38 条合成用例，与 `expressiveness-cases.json` 的 `caseId`/`expect` 一一对应）",
        "- 机器可读结果：`rules-source/expressiveness-v2-result.json`",
        "- 审计脚本：`scripts/audit-v2-expressiveness.py`（`--write` 确定性生成，`--check` 逐字节校验）",
        "",
        "## 1. 结论摘要",
        "",
        "| 指标 | 结果 |",
        "|---|---|",
        "| 用例 / App / 场景 / 唯一 `(sceneId, mode)` | %d / %d / %d / %d |"
        % (summary["caseCount"], summary["appCount"], summary["sceneCount"], summary["sceneModeCount"]),
        "| `v2Covered` / `partial` / `excluded` | **%d / %d / %d** |"
        % (summary["v2CoveredCount"], summary["partialCoverageCount"], summary["excludedCount"]),
        "| 三方逐字段一致（Built-in oracle == Rust v2 == Python v2） | **%s（0 差异）** |"
        % ("YES" if summary["allThreeWayEqual"] else "NO"),
        "| 结果分布 | `draft=%d`、`emptyDraft=%d`、`noMatch=%d` |"
        % (oc["draft"], oc["emptyDraft"], oc["noMatch"]),
        "| `official-v2.json` 规则数 / 大小 | %d / %d bytes（%s） |"
        % (pack["ruleCount"], pack["packBytes"], "达标 <300 KiB" if pack["withinTargetBytes"] else "超出目标"),
        "| 77-C 状态 | 未执行（仍待 V2-5 golden、V2-6 切换、O3/V2-6S、发布与 `--remote` 等门禁） |",
        "",
        "> 诚实口径说明：本表 38/38 一致证明官方 v2 包与 Rust v2 / Python v2 模拟器在 77-A 同源 38 个基准合成输入上与真实内置 oracle 逐字段零差异；其中 6 条 OCR 用例与 `wechat.a11y.bill_detail` 为非草稿/错误码路径，正向 OCR 抽取及长尾分支覆盖由 **V2-5（`official-feed-golden-v2.json`）** 承接。",
        "",
        "## 2. 相对 77-A v1 审计的订正与口径说明",
        "",
        "- **v1Covered 仅子集说明**：%s" % corr["v1CoveredNote"],
        "- **27→28 场景计数订正**：%s" % corr["sceneCountCorrection"],
        "- **4 条 notice `builtinRuleId` 订正**：`%s`" % "`、`".join(corr["noticeRuleIdCorrections"]),
        "- **`caseId` vs `ruleId`**：%s" % corr["caseIdVsRuleIdNote"],
        "- **样本偏差与未决长尾**：",
    ]
    for item in corr["sampleDeviations"]:
        lines.append("  - %s" % item)

    lines.extend(
        [
            "",
            "## 3. 38 行三方 diff 表（Built-in == Rust v2 == Python v2）",
            "",
            "| # | caseId | ruleId | mode | app | scene | v2Class | 结果 | 规则命中 | 金额(分) | source / ocrError | 三方一致 | diff |",
            "|---:|---|---|---|---|---|---|---|---|---:|---|---|---|",
        ]
    )
    for idx, rec in enumerate(result["cases"], start=1):
        amt = "-" if rec["amountCents"] is None else str(rec["amountCents"])
        matched = rec["matchedRuleId"] or "-"
        src_or_err = rec["source"] if rec["source"] else (rec["ocrError"] or "-")
        eq = "OK" if rec["threeWayEqual"] else "DIFF"
        lines.append(
            "| %d | `%s` | `%s` | %s | %s | `%s` | %s | %s | `%s` | %s | `%s` | %s | %s |"
            % (
                idx,
                rec["caseId"],
                rec["ruleId"],
                rec["mode"],
                rec["appKey"],
                rec["sceneId"],
                rec["v2Class"],
                rec["outcome"],
                matched,
                amt,
                src_or_err,
                eq,
                rec["diffSummary"],
            )
        )

    counts_str = ", ".join("%s=%d" % (k, v) for k, v in ps["counts"].items())
    lines.extend(
        [
            "",
            "## 4. 隐私扫描结果",
            "",
            "- 扫描文件：`%s`、`%s`" % (ps["scannedFiles"][0], ps["scannedFiles"][1]),
            "- 命中统计：`%s`（合成订单号白名单 `%d` 处）" % (counts_str, ps["syntheticOrderIdAllowlistMatches"]),
            "- 说明：%s" % ps["note"],
            "",
            "## 5. 复现命令",
            "",
            "```bash",
            "python scripts/audit-v2-expressiveness.py --check",
            "python skills/rstar-rule-author/scripts/self_test.py --v2",
            "python scripts/check-rule-v2-parity.py --all",
            "bash scripts/check-rules-feed.sh",
            "```",
            "",
            "## 6. 未确认 / 后续门禁（不宣称已完成）",
            "",
        ]
    )
    for item in result["ownerDecision"]["pendingBefore77C"]:
        lines.append("- %s" % item)
    lines.append("")
    return ("\n".join(lines)).encode("utf-8")


def main(argv):
    if len(argv) > 1 or (argv and argv[0] not in ("--check", "--write")):
        sys.stderr.write("usage: audit-v2-expressiveness.py [--check|--write]\n")
        return 2
    mode = argv[0] if argv else "--check"

    result = evaluate_all()
    generated_result = json_bytes(result)
    generated_report = build_report(result)

    if mode == "--write":
        os.makedirs(os.path.dirname(RESULT_V2_PATH), exist_ok=True)
        os.makedirs(os.path.dirname(REPORT_V2_PATH), exist_ok=True)
        with open(RESULT_V2_PATH, "wb") as handle:
            handle.write(generated_result)
        with open(REPORT_V2_PATH, "wb") as handle:
            handle.write(generated_report)
        sys.stdout.write(
            "wrote %s and %s (38/38 v2Covered, 0 diffs)\n"
            % (
                os.path.relpath(RESULT_V2_PATH, ROOT).replace("\\", "/"),
                os.path.relpath(REPORT_V2_PATH, ROOT).replace("\\", "/"),
            )
        )
        return 0

    if not os.path.exists(RESULT_V2_PATH):
        sys.stderr.write("FAIL result file missing: rules-source/expressiveness-v2-result.json\n")
        return 1
    if not os.path.exists(REPORT_V2_PATH):
        sys.stderr.write("FAIL report file missing: docs/reports/v2-expressiveness-audit.md\n")
        return 1
    with open(RESULT_V2_PATH, "rb") as handle:
        committed_result = handle.read()
    with open(REPORT_V2_PATH, "rb") as handle:
        committed_report = handle.read()
    if committed_result != generated_result:
        if committed_result.replace(b"\r\n", b"\n") == generated_result:
            sys.stderr.write(
                "HINT: expressiveness-v2-result.json differs only by CRLF; keep LF line endings\n"
            )
        sys.stderr.write("FAIL expressiveness-v2-result.json does not match deterministic script output\n")
        return 1
    if committed_report != generated_report:
        if committed_report.replace(b"\r\n", b"\n") == generated_report:
            sys.stderr.write(
                "HINT: docs/reports/v2-expressiveness-audit.md differs only by CRLF; keep LF line endings\n"
            )
        sys.stderr.write("FAIL docs/reports/v2-expressiveness-audit.md does not match deterministic script output\n")
        return 1

    s = result["summary"]
    oc = s["outcomeCounts"]
    sys.stdout.write(
        "audit-v2 ok: %d cases (%d apps / %d scenes / %d scene+mode), %d v2Covered, %d partial, %d excluded, "
        "3-way diffs=0, outcomes=(draft=%d, emptyDraft=%d, noMatch=%d), pack=%d rules / %d bytes / sha256=%s\n"
        % (
            s["caseCount"],
            s["appCount"],
            s["sceneCount"],
            s["sceneModeCount"],
            s["v2CoveredCount"],
            s["partialCoverageCount"],
            s["excludedCount"],
            oc["draft"],
            oc["emptyDraft"],
            oc["noMatch"],
            s["ruleCount"],
            s["packBytes"],
            s["packSha256"],
        )
    )
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
