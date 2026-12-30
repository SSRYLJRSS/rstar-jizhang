//! 规则包 v2（`schema: 2`、`minEngine: 2`）共享静态校验向量测试与 parity 导出。
//!
//! 消费 `docs/rules/v2/test-vectors/validation-cases.json`（含正例、全部 11 个稳定错误码、
//! 首错字段顺序、严格 JSON、上限边界、`defs` DAG/环、`emit.sourcePolicy`、P1 包名护栏向量等）。
//! 若设置 `RSTAR_V2_PARITY_DUMP=<path>`，额外写出每条 case 的 `(id, ok, code, field)` JSON 供
//! `scripts/check-rule-v2-parity.py --validation` 与 Python 独立校验器逐项比对。

#![allow(clippy::unwrap_used, clippy::expect_used)]

use std::collections::BTreeSet;
use std::fs;
use std::path::{Path, PathBuf};

use rstar_autoparse::v1json::{self, JsonValue};
use rstar_autoparse::v2compile;

fn repo_root() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .expect("crates/")
        .parent()
        .expect("repo root")
        .to_path_buf()
}

fn json_escape(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for ch in s.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c => out.push(c),
        }
    }
    out
}

fn json_serialize(value: &JsonValue) -> String {
    match value {
        JsonValue::Null => "null".to_string(),
        JsonValue::Bool(b) => if *b { "true" } else { "false" }.to_string(),
        JsonValue::Number(raw) => raw.clone(),
        JsonValue::String(s) => format!("\"{}\"", json_escape(s)),
        JsonValue::Array(items) => {
            let parts: Vec<String> = items.iter().map(json_serialize).collect();
            format!("[{}]", parts.join(","))
        }
        JsonValue::Object(entries) => {
            let parts: Vec<String> = entries
                .iter()
                .map(|(k, v)| format!("\"{}\":{}", json_escape(k), json_serialize(v)))
                .collect();
            format!("{{{}}}", parts.join(","))
        }
    }
}

fn decode_base64(input: &str) -> Vec<u8> {
    fn val(b: u8) -> Option<u8> {
        match b {
            b'A'..=b'Z' => Some(b - b'A'),
            b'a'..=b'z' => Some(b - b'a' + 26),
            b'0'..=b'9' => Some(b - b'0' + 52),
            b'+' => Some(62),
            b'/' => Some(63),
            _ => None,
        }
    }
    let bytes: Vec<u8> = input
        .bytes()
        .filter(|b| !matches!(b, b'\r' | b'\n' | b' ' | b'\t'))
        .collect();
    assert_eq!(bytes.len() % 4, 0, "invalid base64 length");
    let mut out = Vec::with_capacity(bytes.len() / 4 * 3);
    for chunk in bytes.chunks_exact(4) {
        let a = val(chunk[0]).expect("b64[0]");
        let b = val(chunk[1]).expect("b64[1]");
        out.push((a << 2) | (b >> 4));
        if chunk[2] != b'=' {
            let c = val(chunk[2]).expect("b64[2]");
            out.push((b << 4) | (c >> 2));
            if chunk[3] != b'=' {
                let d = val(chunk[3]).expect("b64[3]");
                out.push((c << 6) | d);
            }
        }
    }
    out
}

fn run_case(vec_dir: &Path, case: &JsonValue) -> (bool, Option<String>, Option<String>) {
    let parser = case
        .get("parser")
        .and_then(JsonValue::as_str)
        .unwrap_or("v2");
    let raw: Vec<u8> = if let Some(b64) = case.get("rawBase64").and_then(JsonValue::as_str) {
        decode_base64(b64)
    } else if let Some(rel) = case.get("input").and_then(JsonValue::as_str) {
        let path = vec_dir.join(rel);
        fs::read(&path).unwrap_or_else(|e| panic!("read {}: {e}", path.display()))
    } else if let Some(sample) = case.get("sample") {
        json_serialize(sample).into_bytes()
    } else {
        panic!("case missing rawBase64/input/sample");
    };

    let parsed = match v1json::parse_raw(&raw, v1json::MAX_JSON_BYTES) {
        Ok(v) => v,
        Err(e) => return (false, Some(v1json::public_code(e.code).to_string()), None),
    };
    let _ = parser;
    let res = v2compile::compile_v2_pack(&parsed);
    match res {
        Ok(_) => (true, None, None),
        Err(e) => (false, Some(e.code.to_string()), e.field),
    }
}

fn opt_json_str(v: &Option<String>) -> String {
    match v {
        Some(s) => format!("\"{}\"", json_escape(s)),
        None => "null".to_string(),
    }
}

fn package_limit_pack_json(count: usize) -> String {
    let mut apps = Vec::new();
    let mut index = 0usize;
    while index < count {
        let take = (count - index).min(20);
        let pkgs: Vec<String> = (0..take)
            .map(|offset| format!("\"com.example.pkg{:03}\"", index + offset))
            .collect();
        let app_index = apps.len();
        apps.push(format!(
            r#"{{"packageNames":[{}],"scenes":[{{"id":"scene{app_index}","name":"S{app_index}"}}],"rules":[{{"id":"rule{app_index}","mode":"a11y","scene":"scene{app_index}","when":{{}},"steps":[],"emit":{{"type":"expense","empty":true}}}}]}}"#,
            pkgs.join(",")
        ));
        index += take;
    }
    format!(
        r#"{{"schema":2,"id":"example.package.limit","name":"P","version":1,"minEngine":2,"apps":[{}]}}"#,
        apps.join(",")
    )
}

#[test]
fn v2_unique_package_spec_limit_is_100() {
    let at_limit = v1json::parse(&package_limit_pack_json(100)).unwrap();
    assert!(v2compile::compile_v2_pack(&at_limit).is_ok());

    let over_limit = v1json::parse(&package_limit_pack_json(101)).unwrap();
    let err = v2compile::compile_v2_pack(&over_limit).unwrap_err();
    assert_eq!(err.code, "invalid_json");
    assert_eq!(err.field.as_deref(), Some("apps"));
}

fn mode_prefix_pack_json(pack_id: &str, modes: &[&str]) -> String {
    let rules: Vec<String> = modes
        .iter()
        .enumerate()
        .map(|(index, mode)| {
            let emit = if *mode == "ocr" {
                r#"{"type":"expense","currency":"CNY","timeFallback":"reject","empty":true}"#
            } else {
                r#"{"type":"expense","empty":true}"#
            };
            format!(
                r#"{{"id":"rule{index}","mode":"{mode}","scene":"scene0","when":{{}},"steps":[],"emit":{emit}}}"#
            )
        })
        .collect();
    format!(
        r#"{{"schema":2,"id":"{pack_id}","name":"P","version":1,"minEngine":2,"apps":[{{"packageNames":["com.example."],"scenes":[{{"id":"scene0","name":"S"}}],"rules":[{}]}}]}}"#,
        rules.join(",")
    )
}

#[test]
fn v2_mixed_mode_noncanonical_prefix_rejected() {
    let a11y_only =
        v1json::parse(&mode_prefix_pack_json("example.a11y.prefix", &["a11y"])).unwrap();
    assert!(v2compile::compile_v2_pack(&a11y_only).is_ok());

    for second in ["notice", "ocr"] {
        let mixed =
            v1json::parse(&mode_prefix_pack_json("example.mixed", &["a11y", second])).unwrap();
        let err = v2compile::compile_v2_pack(&mixed).unwrap_err();
        assert_eq!(err.code, "invalid_json", "second={second}");
        assert_eq!(
            err.field.as_deref(),
            Some("apps[0].packageNames"),
            "second={second}"
        );
    }
}

#[test]
fn v2_validation_shared_vectors_and_examples() {
    let root = repo_root();
    let vec_path = root.join("docs/rules/v2/test-vectors/validation-cases.json");
    let vec_dir = vec_path.parent().expect("vec dir");
    let raw_text = fs::read_to_string(&vec_path).expect("read validation-cases.json");
    // 向量文件包含 > 1 MiB rawBase64 边界输入，因此使用 std 的按需解析或放宽单字符串限制。
    assert!(raw_text.len() > 100);
    let doc = parse_envelope_relaxed(&raw_text);

    assert_eq!(doc.get("vectorSchema").and_then(JsonValue::as_i64), Some(2));
    assert_eq!(
        doc.get("suite").and_then(JsonValue::as_str),
        Some("validation")
    );
    assert_eq!(
        doc.get("spec").and_then(JsonValue::as_str),
        Some("rule-pack-v2")
    );
    let cases = doc
        .get("cases")
        .and_then(JsonValue::as_array)
        .expect("cases array");
    assert!(
        cases.len() >= 60,
        "expected >= 60 v2 validation cases, got {}",
        cases.len()
    );

    let mut seen_ids = BTreeSet::new();
    let mut seen_codes = BTreeSet::new();
    let mut dump_rows = Vec::with_capacity(cases.len());
    let mut failures = Vec::new();

    for case in cases {
        let id = case.get("id").and_then(JsonValue::as_str).expect("case id");
        assert!(seen_ids.insert(id.to_string()), "duplicate case id: {id}");
        let expect = case.get("expect").expect("case expect");
        let exp_ok = expect
            .get("ok")
            .and_then(JsonValue::as_bool)
            .expect("expect.ok");
        let exp_code = match expect.get("code") {
            Some(JsonValue::String(s)) => Some(s.clone()),
            _ => None,
        };
        let exp_field = match expect.get("field") {
            Some(JsonValue::String(s)) => Some(s.clone()),
            _ => None,
        };
        if let Some(c) = &exp_code {
            seen_codes.insert(c.clone());
        }

        let (act_ok, act_code, act_field) = run_case(vec_dir, case);
        dump_rows.push(format!(
            "{{\"id\":\"{}\",\"ok\":{},\"code\":{},\"field\":{}}}",
            json_escape(id),
            if act_ok { "true" } else { "false" },
            opt_json_str(&act_code),
            opt_json_str(&act_field),
        ));

        if act_ok != exp_ok || act_code != exp_code || act_field != exp_field {
            failures.push(format!(
                "{id}: expected (ok={exp_ok}, code={exp_code:?}, field={exp_field:?}), got (ok={act_ok}, code={act_code:?}, field={act_field:?})"
            ));
        }
    }

    if let Ok(dump_path) = std::env::var("RSTAR_V2_PARITY_DUMP") {
        let body = format!("[{}]\n", dump_rows.join(","));
        fs::write(&dump_path, body).expect("write parity dump");
    }

    assert!(
        failures.is_empty(),
        "v2 validation failures:\n{}",
        failures.join("\n")
    );

    for required_code in [
        "invalid_json",
        "json5_unsupported",
        "zip_unsupported",
        "file_too_large",
        "invalid_utf8",
        "unsupported_schema",
        "min_engine_required",
        "min_engine_too_new",
        "unsupported_rule_feature",
        "invalid_scene",
        "too_many_rules",
    ] {
        assert!(
            seen_codes.contains(required_code),
            "missing vector covering error code {required_code}"
        );
    }
}

/// 向量信封专用解析器：仅放宽顶层 `rawBase64` 长字符串与整体大小限制（测试夹具含 1 MiB+ 负例）。
fn parse_envelope_relaxed(input: &str) -> JsonValue {
    struct Mini<'a> {
        b: &'a [u8],
        p: usize,
    }
    impl<'a> Mini<'a> {
        fn ws(&mut self) {
            while self.p < self.b.len() && matches!(self.b[self.p], b' ' | b'\t' | b'\n' | b'\r') {
                self.p += 1;
            }
        }
        fn parse_val(&mut self) -> JsonValue {
            self.ws();
            match self.b[self.p] {
                b'{' => {
                    self.p += 1;
                    let mut out = Vec::new();
                    self.ws();
                    if self.b[self.p] == b'}' {
                        self.p += 1;
                        return JsonValue::Object(out);
                    }
                    loop {
                        self.ws();
                        let k = self.parse_str();
                        self.ws();
                        assert_eq!(self.b[self.p], b':');
                        self.p += 1;
                        let v = self.parse_val();
                        out.push((k, v));
                        self.ws();
                        if self.b[self.p] == b',' {
                            self.p += 1;
                        } else {
                            assert_eq!(self.b[self.p], b'}');
                            self.p += 1;
                            return JsonValue::Object(out);
                        }
                    }
                }
                b'[' => {
                    self.p += 1;
                    let mut out = Vec::new();
                    self.ws();
                    if self.b[self.p] == b']' {
                        self.p += 1;
                        return JsonValue::Array(out);
                    }
                    loop {
                        out.push(self.parse_val());
                        self.ws();
                        if self.b[self.p] == b',' {
                            self.p += 1;
                        } else {
                            assert_eq!(self.b[self.p], b']');
                            self.p += 1;
                            return JsonValue::Array(out);
                        }
                    }
                }
                b'"' => JsonValue::String(self.parse_str()),
                b't' => {
                    self.p += 4;
                    JsonValue::Bool(true)
                }
                b'f' => {
                    self.p += 5;
                    JsonValue::Bool(false)
                }
                b'n' => {
                    self.p += 4;
                    JsonValue::Null
                }
                _ => {
                    let start = self.p;
                    while self.p < self.b.len()
                        && matches!(self.b[self.p], b'-' | b'.' | b'0'..=b'9')
                    {
                        self.p += 1;
                    }
                    let raw = std::str::from_utf8(&self.b[start..self.p]).expect("num utf8");
                    JsonValue::Number(raw.to_string())
                }
            }
        }
        fn parse_str(&mut self) -> String {
            assert_eq!(self.b[self.p], b'"');
            self.p += 1;
            let mut out = String::new();
            while self.b[self.p] != b'"' {
                if self.b[self.p] == b'\\' {
                    self.p += 1;
                    let esc = self.b[self.p];
                    self.p += 1;
                    match esc {
                        b'"' => out.push('"'),
                        b'\\' => out.push('\\'),
                        b'/' => out.push('/'),
                        b'b' => out.push('\u{0008}'),
                        b'f' => out.push('\u{000c}'),
                        b'n' => out.push('\n'),
                        b'r' => out.push('\r'),
                        b't' => out.push('\t'),
                        b'u' => {
                            let hex =
                                std::str::from_utf8(&self.b[self.p..self.p + 4]).expect("hex");
                            self.p += 4;
                            let code = u16::from_str_radix(hex, 16).expect("u16");
                            out.push(char::from_u32(u32::from(code)).expect("char"));
                        }
                        other => panic!("unexpected escape: {other}"),
                    }
                } else {
                    let start = self.p;
                    while self.b[self.p] != b'"' && self.b[self.p] != b'\\' {
                        self.p += 1;
                    }
                    out.push_str(std::str::from_utf8(&self.b[start..self.p]).expect("str utf8"));
                }
            }
            self.p += 1;
            out
        }
    }
    let mut m = Mini {
        b: input.as_bytes(),
        p: 0,
    };
    let val = m.parse_val();
    m.ws();
    assert_eq!(m.p, m.b.len(), "trailing bytes in vector file");
    val
}
