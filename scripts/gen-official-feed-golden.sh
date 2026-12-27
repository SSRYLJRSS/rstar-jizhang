#!/usr/bin/env bash
# Deterministically generate official-feed-golden-v2.json from baseline commit b2586fc9
# (V2-1D, the commit immediately before V2-2 I0 merge 3e93f0e9).
#
# - Verifies the pinned full SHA exists as a commit in git.
# - Extracts b2586fc9 into a temporary directory via `git archive` (never mutates main
#   or the current working tree, leaves no worktree registrations behind).
# - Compiles and runs a temporary offline Rust runner against the baseline built-in
#   `rstar-autoparse::{parse_with_overrides, parse_notification_with_overrides,
#   ocr::parse_ocr_with_overrides}` entry points.
# - Merges baseline expectations deterministically into the output JSON (sorted by id,
#   fixed field order, LF line endings).
#
# Note on baseline diagnostic API:
#   b2586fc9 exposes `OcrParsed::{rule_id, min_conf_permille, notes}` directly from
#   built-in OCR parsing, but predates V2-2 I4's `ocr::parse_ocr_candidates_with_diag`.
#   All golden expectations are strictly generated from b2586fc9 built-in outputs
#   (never backfilled from current v2 results).
#
# Usage:
#   bash scripts/gen-official-feed-golden.sh [--inputs <path>] [--out <path>]
set -euo pipefail
export PYTHONDONTWRITEBYTECODE=1

BASELINE_SHA="b2586fc979f2064d8a98f64e4406276d53d9bc6a"

cd "$(git rev-parse --show-toplevel 2>/dev/null)" || {
  echo "gen-official-feed-golden: not inside a git repo" >&2
  exit 2
}
ROOT=$(pwd)

INPUTS_PATH="$ROOT/crates/rstar-autoparse/tests/fixtures/official-feed-golden-inputs-v2.json"
OUT_PATH="$ROOT/crates/rstar-autoparse/tests/fixtures/official-feed-golden-v2.json"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --inputs)
      INPUTS_PATH="$2"
      shift 2
      ;;
    --out)
      OUT_PATH="$2"
      shift 2
      ;;
    *)
      echo "usage: bash scripts/gen-official-feed-golden.sh [--inputs <path>] [--out <path>]" >&2
      exit 2
      ;;
  esac
done

if [ ! -f "$INPUTS_PATH" ]; then
  echo "FAIL: inputs file not found: $INPUTS_PATH" >&2
  exit 1
fi

RESOLVED_SHA=$(git rev-parse --verify "${BASELINE_SHA}^{commit}" 2>/dev/null || true)
if [ "$RESOLVED_SHA" != "$BASELINE_SHA" ]; then
  echo "FAIL: baseline commit mismatch: expected $BASELINE_SHA, got '$RESOLVED_SHA'" >&2
  exit 1
fi

PY_CMD=()
for cand in "python3" "python" "py -3"; do
  if [ "$cand" = "py -3" ]; then
    if command -v py >/dev/null 2>&1 && py -3 -c 'import sys; raise SystemExit(0 if sys.version_info >= (3, 8) else 1)' >/dev/null 2>&1; then
      PY_CMD=(py -3)
      break
    fi
  elif command -v "$cand" >/dev/null 2>&1 && "$cand" -c 'import sys; raise SystemExit(0 if sys.version_info >= (3, 8) else 1)' >/dev/null 2>&1; then
    PY_CMD=("$cand")
    break
  fi
done
if [ "${#PY_CMD[@]}" -eq 0 ]; then
  echo "FAIL: Python 3.8+ not found" >&2
  exit 1
fi

to_native() {
  if command -v cygpath >/dev/null 2>&1; then cygpath -m "$1"; else printf '%s' "$1"; fi
}

TMP=$(mktemp -d "${TMPDIR:-/tmp}/rstar-golden-gen.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

TMP_SRC="$TMP/baseline"
TMP_RUN="$TMP/runner"
TMP_TARGET="$TMP/target"
TMP_EXPECT="$TMP/expectations.json"
mkdir -p "$TMP_SRC" "$TMP_RUN/src" "$TMP_TARGET"

echo "== extracting baseline $BASELINE_SHA"
git archive "$BASELINE_SHA" | tar -x -C "$TMP_SRC"

# Build an isolated minimal workspace using only baseline rstar-core + rstar-autoparse
# and the baseline Cargo.lock, with --offline so no network access is ever performed.
cat > "$TMP_SRC/Cargo.toml" <<'TOML'
[workspace]
resolver = "2"
members = [
    "crates/rstar-core",
    "crates/rstar-autoparse",
    "golden-runner",
]

[workspace.package]
version = "0.1.0"
edition = "2021"
rust-version = "1.85"
license-file = "LICENSE"

[workspace.dependencies]
rstar-core = { path = "crates/rstar-core" }
rstar-autoparse = { path = "crates/rstar-autoparse" }
thiserror = "2"
sha2 = "0.10"

[workspace.lints.rust]
unsafe_code = "deny"
unused_must_use = "deny"

[workspace.lints.clippy]
unwrap_used = "deny"
expect_used = "deny"
float_arithmetic = "warn"
print_stdout = "warn"
TOML

mkdir -p "$TMP_SRC/golden-runner/src"
cat > "$TMP_SRC/golden-runner/Cargo.toml" <<'TOML'
[package]
name = "golden-runner"
version = "0.1.0"
edition = "2021"
publish = false

[dependencies]
rstar-autoparse.workspace = true
rstar-core.workspace = true
TOML

cat > "$TMP_SRC/golden-runner/src/main.rs" <<'RS'
#![allow(clippy::unwrap_used, clippy::expect_used, clippy::print_stdout)]

use rstar_autoparse::catalog::RuleMode;
use rstar_autoparse::ocr::{parse_ocr_with_overrides, OcrInput, OcrLine};
use rstar_autoparse::overrides::{AppOverride, Overrides, SceneOverride, VersionGroupOverride};
use rstar_autoparse::v1json::{parse_raw, JsonValue, MAX_JSON_BYTES};
use rstar_autoparse::{
    parse_notification_with_overrides, parse_with_overrides, PageInput, PageKind, ParseOutcome,
    Ruleset, VersionInfo,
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
                    pkg_spec: item.get("pkgSpec").and_then(JsonValue::as_str).unwrap().to_string(),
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
                        pkg_spec: item.get("pkgSpec").and_then(JsonValue::as_str).unwrap().to_string(),
                        scene_id: item.get("sceneId").and_then(JsonValue::as_str).unwrap().to_string(),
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
                    app_key: item.get("appKey").and_then(JsonValue::as_str).unwrap().to_string(),
                    group_id: item.get("groupId").and_then(JsonValue::as_str).unwrap().to_string(),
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

fn outcome_fields_json(o: &ParseOutcome) -> String {
    let draft_json = match o.draft.as_ref() {
        Some(d) => format!(
            "{{\"kind\":{},\"amountCents\":{},\"occurredAtMs\":{},\"note\":{},\"source\":{}}}",
            json_escape(kind_name(d.kind)),
            d.amount,
            d.occurred_at,
            json_escape(&d.note),
            json_escape(&d.source),
        ),
        None => "null".to_string(),
    };
    format!(
        "\"page\":{},\"sceneId\":{},\"blocked\":{},\"draft\":{},\"accountName\":{},\"targetAccountName\":{},\"categoryName\":{},\"merchant\":{},\"orderId\":{}",
        json_escape(page_name(o.page)),
        json_escape(o.scene_id.as_str()),
        opt_str_json(o.blocked.map(|b| b.as_str())),
        draft_json,
        opt_str_json(o.account_name.as_deref()),
        opt_str_json(o.target_account_name.as_deref()),
        opt_str_json(o.category_name.as_deref()),
        opt_str_json(o.merchant.as_deref()),
        opt_str_json(o.order_id.as_deref()),
    )
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let inputs_path = PathBuf::from(&args[1]);
    let out_path = PathBuf::from(&args[2]);
    let raw = std::fs::read(&inputs_path).expect("read inputs");
    let doc = parse_raw(&raw, MAX_JSON_BYTES).expect("parse inputs JSON");
    let cases = doc
        .get("cases")
        .and_then(JsonValue::as_array)
        .expect("cases array missing");

    let mut rows = Vec::with_capacity(cases.len());
    for case in cases {
        let id = case.get("id").and_then(JsonValue::as_str).unwrap();
        let mode = case.get("mode").and_then(JsonValue::as_str).unwrap();
        let inp = case.get("input").expect("input missing");
        let pkg = inp.get("package").and_then(JsonValue::as_str).unwrap();
        let act = inp.get("activity").and_then(JsonValue::as_str).unwrap_or("");
        let vname = inp
            .get("versionName")
            .and_then(JsonValue::as_str)
            .filter(|s| !s.is_empty());
        let vcode = inp.get("versionCode").and_then(JsonValue::as_i64);
        let version = VersionInfo::normalized(vname, vcode);
        let now_ms = inp.get("nowMs").and_then(JsonValue::as_i64).unwrap();
        let utc_offset_ms = inp.get("utcOffsetMs").and_then(JsonValue::as_i64).unwrap_or(0);
        let hour = inp.get("hour").and_then(JsonValue::as_i64).unwrap() as u32;
        let overrides = parse_overrides(case.get("overrides"));
        let rules = Ruleset::builtin();

        let expect_json = match mode {
            "a11y" => {
                let texts: Vec<String> = inp
                    .get("texts")
                    .and_then(JsonValue::as_array)
                    .map(|arr| arr.iter().map(|v| v.as_str().unwrap().to_string()).collect())
                    .unwrap_or_default();
                let extra_ali: Vec<String> = inp
                    .get("extraAliActivities")
                    .and_then(JsonValue::as_array)
                    .map(|arr| arr.iter().map(|v| v.as_str().unwrap().to_string()).collect())
                    .unwrap_or_default();
                let out = parse_with_overrides(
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
                    &rules,
                    &overrides,
                );
                format!("{{\"kind\":\"outcome\",{}}}", outcome_fields_json(&out))
            }
            "notice" => {
                let texts: Vec<String> = inp
                    .get("texts")
                    .and_then(JsonValue::as_array)
                    .map(|arr| arr.iter().map(|v| v.as_str().unwrap().to_string()).collect())
                    .unwrap_or_default();
                let out = parse_notification_with_overrides(
                    pkg, &texts, now_ms, hour, version, &overrides,
                );
                format!("{{\"kind\":\"outcome\",{}}}", outcome_fields_json(&out))
            }
            "ocr" => {
                let lines: Vec<OcrLine> = inp
                    .get("lines")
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
                let res = parse_ocr_with_overrides(
                    &OcrInput {
                        package: pkg,
                        version,
                        lines: &lines,
                        now_ms,
                        utc_offset_ms,
                        hour,
                    },
                    &overrides,
                );
                match res {
                    Ok(parsed) => format!(
                        "{{\"kind\":\"ocr_ok\",{},\"currency\":{},\"notes\":{{\"versionUnknown\":{},\"lowConfidence\":{}}},\"ruleId\":{},\"minConfPermille\":{},\"parsedSceneId\":{}}}",
                        outcome_fields_json(&parsed.outcome),
                        json_escape(&parsed.currency),
                        if parsed.notes.version_unknown { "true" } else { "false" },
                        if parsed.notes.low_confidence { "true" } else { "false" },
                        opt_str_json(parsed.rule_id),
                        parsed.min_conf_permille,
                        json_escape(parsed.scene_id.as_str()),
                    ),
                    Err(err) => format!(
                        "{{\"kind\":\"ocr_err\",\"error\":{}}}",
                        json_escape(err.name()),
                    ),
                }
            }
            other => panic!("unknown mode: {other}"),
        };

        rows.push(format!("{{\"id\":{},\"expect\":{}}}", json_escape(id), expect_json));
    }

    let payload = format!("[{}]\n", rows.join(","));
    std::fs::write(&out_path, payload.as_bytes()).expect("write expectations");
}
RS

echo "== running baseline built-in runner (offline)"
INPUTS_NATIVE=$(to_native "$INPUTS_PATH")
EXPECT_NATIVE=$(to_native "$TMP_EXPECT")
MANIFEST_NATIVE=$(to_native "$TMP_SRC/Cargo.toml")
TARGET_NATIVE=$(to_native "$TMP_TARGET")
CARGO_TARGET_DIR="$TARGET_NATIVE" cargo run --offline --quiet \
  --manifest-path "$MANIFEST_NATIVE" -p golden-runner \
  -- "$INPUTS_NATIVE" "$EXPECT_NATIVE"

echo "== writing deterministic golden JSON"
OUT_NATIVE=$(to_native "$OUT_PATH")
"${PY_CMD[@]}" - "$INPUTS_NATIVE" "$EXPECT_NATIVE" "$OUT_NATIVE" "$BASELINE_SHA" <<'PY'
import hashlib, json, sys
from pathlib import Path

inputs_path = Path(sys.argv[1])
expect_path = Path(sys.argv[2])
out_path = Path(sys.argv[3])
baseline_sha = sys.argv[4]

inputs_bytes = inputs_path.read_bytes()
inputs_sha = hashlib.sha256(inputs_bytes).hexdigest()
inputs_doc = json.loads(inputs_bytes.decode("utf-8"))
expect_rows = json.loads(expect_path.read_text(encoding="utf-8"))
expect_by_id = {row["id"]: row["expect"] for row in expect_rows}

merged_cases = []
for case in sorted(inputs_doc["cases"], key=lambda c: c["id"]):
    cid = case["id"]
    if cid not in expect_by_id:
        raise SystemExit(f"missing baseline expectation for {cid}")
    entry = {
        "id": cid,
        "category": case["category"],
        "origin": case["origin"],
        "mode": case["mode"],
        "app": case["app"],
        "scene": case["scene"],
        "note": case["note"],
        "input": case["input"],
    }
    if "overrides" in case:
        entry["overrides"] = case["overrides"]
    entry["expect"] = expect_by_id[cid]
    merged_cases.append(entry)

golden = {
    "schemaVersion": 2,
    "frozen": True,
    "baselineCommit": baseline_sha,
    "baselineDiagNote": (
        "Generated strictly from built-in rstar-autoparse at b2586fc9 (V2-1D, prior to V2-2 I0). "
        "OcrParsed.{ruleId,minConfPermille,notes} come directly from baseline parse_ocr_with_overrides; "
        "OcrEvalDiag (added in V2-2 I4) is verified on v2 replay in official_feed_golden.rs."
    ),
    "inputsFile": "crates/rstar-autoparse/tests/fixtures/official-feed-golden-inputs-v2.json",
    "inputsSha256": inputs_sha,
    "caseCount": len(merged_cases),
    "cases": merged_cases,
}

out_path.parent.mkdir(parents=True, exist_ok=True)
text = json.dumps(golden, ensure_ascii=False, indent=2) + "\n"
out_path.write_bytes(text.encode("utf-8"))
print(f"wrote {len(merged_cases)} cases ({len(text.encode('utf-8'))} bytes) to {out_path}")
PY
