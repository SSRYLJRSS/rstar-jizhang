//! 内置规则导出为 v1 形状 JSON（ADR-0082 / ADR-0084 §6）。
//!
//! 产物只是结构样例（不保证与内置求值等价），不是可消费订阅包：只输出 v1 允许的字段，
//! 省略空数组，`when` 仅保留文本条件与 `pageKind`，`emit` 使用字面量 `type` 与已声明变量
//! 一致的模板。包名、场景文本与规则 id 来自内置目录，本模块不写任何中文/用户文案。

use crate::catalog::{self, RuleMode, SceneSpec, VersionSpec};
use crate::ocr::{OcrRule, PairField, PairMode};

/// 调用方传入的内置场景显示文本（由 l10n 提供）。
pub struct BuiltinSceneText<'a> {
    /// 稳定 scene_id。
    pub scene_id: &'a str,
    /// 默认/中文显示名。
    pub name: &'a str,
    /// 英文显示名。
    pub name_en: &'a str,
    /// 搜索/技术详情别名。
    pub aliases: &'a [&'a str],
}

/// 导出内置规则为严格 v1 形状 JSON。
pub fn export_builtin_v1_json(name: &str, scene_texts: &[BuiltinSceneText<'_>]) -> String {
    let mut out = String::new();
    out.push_str("{\"schema\":1,\"id\":\"rstar.builtin\",\"name\":");
    push_json_string(&mut out, name);
    out.push_str(",\"version\":1,\"minEngine\":1,\"apps\":[");
    let mut first_app = true;
    for app in catalog::CANONICAL_APPS {
        let scenes: Vec<&SceneSpec> = catalog::scenes_for_app(app.key).collect();
        let has_rules = scenes.iter().any(|scene| !scene.rules.is_empty());
        if !has_rules {
            continue;
        }
        if !first_app {
            out.push(',');
        }
        first_app = false;
        out.push_str("{\"packageNames\":[");
        for (i, spec) in app.packages.iter().enumerate() {
            if i > 0 {
                out.push(',');
            }
            push_json_string(&mut out, spec.pattern());
        }
        out.push_str("],\"name\":");
        push_json_string(&mut out, app.key);
        out.push_str(",\"scenes\":[");
        let mut first_scene = true;
        for scene in &scenes {
            if scene.rules.is_empty() {
                continue;
            }
            if !first_scene {
                out.push(',');
            }
            first_scene = false;
            push_scene(&mut out, scene, scene_texts);
        }
        out.push_str("],\"rules\":[");
        let mut first_rule = true;
        for scene in &scenes {
            for meta in scene.rules {
                if !first_rule {
                    out.push(',');
                }
                first_rule = false;
                if let Some(ocr_rule) = crate::ocr::OCR_RULES
                    .iter()
                    .find(|rule| rule.id == meta.rule_id)
                {
                    push_ocr_rule(&mut out, scene, ocr_rule);
                } else {
                    push_meta_rule(&mut out, scene, meta.rule_id, meta.mode, meta.version);
                }
            }
        }
        out.push_str("]}");
    }
    out.push_str("]}");
    out
}

fn push_scene(out: &mut String, scene: &SceneSpec, texts: &[BuiltinSceneText<'_>]) {
    let text = texts.iter().find(|t| t.scene_id == scene.id);
    out.push_str("{\"id\":");
    push_json_string(out, scene.id);
    out.push_str(",\"name\":");
    let name = text.map(|t| t.name.trim()).filter(|v| !v.is_empty());
    push_json_string(out, name.unwrap_or(scene.id));
    out.push_str(",\"nameEn\":");
    let name_en = text.map(|t| t.name_en.trim()).filter(|v| !v.is_empty());
    push_json_string(out, name_en.unwrap_or(scene.id));
    let mut aliases: Vec<&str> = Vec::new();
    if let Some(text) = text {
        for alias in text.aliases {
            let trimmed = alias.trim();
            if !trimmed.is_empty() && !aliases.contains(&trimmed) {
                aliases.push(trimmed);
            }
        }
    }
    if !aliases.is_empty() {
        out.push_str(",\"aliases\":[");
        for (i, alias) in aliases.iter().enumerate() {
            if i > 0 {
                out.push(',');
            }
            push_json_string(out, alias);
        }
        out.push(']');
    }
    out.push('}');
}

fn push_meta_rule(
    out: &mut String,
    scene: &SceneSpec,
    rule_id: &str,
    mode: RuleMode,
    version: VersionSpec,
) {
    out.push_str("{\"id\":");
    push_json_string(out, rule_id);
    out.push_str(",\"name\":");
    push_json_string(out, rule_id);
    out.push_str(",\"mode\":");
    push_json_string(out, mode.as_str());
    out.push_str(",\"scene\":");
    push_json_string(out, scene.id);
    if let VersionSpec::Prefix(prefix) = version {
        out.push_str(",\"version\":{\"names\":{\"prefix\":");
        push_json_string(out, prefix);
        out.push_str("}}");
    }
    out.push_str(",\"when\":{},\"emit\":{\"type\":\"expense\",\"amount\":\"0\"}}");
}

fn push_ocr_rule(out: &mut String, scene: &SceneSpec, rule: &OcrRule) {
    out.push_str("{\"id\":");
    push_json_string(out, rule.id);
    out.push_str(",\"name\":");
    push_json_string(out, rule.id);
    out.push_str(",\"mode\":\"ocr\",\"scene\":");
    push_json_string(out, scene.id);
    if let Some(prefix) = rule.version_prefix {
        out.push_str(",\"version\":{\"names\":{\"prefix\":");
        push_json_string(out, prefix);
        out.push_str("}}");
    }
    out.push_str(",\"when\":{");
    let mut first_when = true;
    if !rule.all_text.is_empty() {
        push_condition_array(out, "all", rule.all_text, &mut first_when);
    }
    if !rule.status_any.is_empty() {
        push_condition_array(out, "any", rule.status_any, &mut first_when);
    }
    if !rule.none_text.is_empty() {
        push_condition_array(out, "none", rule.none_text, &mut first_when);
    }
    if !first_when {
        out.push(',');
    }
    out.push_str("\"pageKind\":");
    push_json_string(out, page_kind_name(rule.page_kind));
    out.push('}');

    let extract_fields = ocr_extract_fields(rule);
    if !extract_fields.is_empty() {
        out.push_str(",\"extract\":{");
        for (i, (name, field)) in extract_fields.iter().enumerate() {
            if i > 0 {
                out.push(',');
            }
            push_json_string(out, name);
            out.push_str(":{\"from\":\"label\",\"label\":");
            push_json_string(out, field.label);
            out.push_str(",\"type\":");
            push_json_string(out, field.value_type);
            out.push_str(",\"take\":");
            push_json_string(
                out,
                match field.mode {
                    PairMode::SameLine => "sameLine",
                    PairMode::NextLine => "nextLine",
                },
            );
            if field.optional {
                out.push_str(",\"optional\":true");
            }
            out.push('}');
        }
        out.push('}');
    }

    let kind = match rule.emit_kind {
        Some(rstar_core::BillKind::Income) => "income",
        Some(rstar_core::BillKind::Transfer) => "transfer",
        _ => "expense",
    };
    out.push_str(",\"emit\":{\"type\":");
    push_json_string(out, kind);
    out.push_str(",\"amount\":");
    if extract_fields.iter().any(|(name, _)| *name == "amount") {
        out.push_str("\"{amount}\"");
    } else {
        out.push_str("\"0\"");
    }
    if let Some(currency) = rule.currency {
        if crate::ocr::is_iso_currency_code(currency) {
            out.push_str(",\"currency\":");
            push_json_string(out, currency);
        }
    }
    out.push_str("}}");
}

fn push_condition_array(out: &mut String, key: &str, texts: &[&str], first_when: &mut bool) {
    if !*first_when {
        out.push(',');
    }
    *first_when = false;
    push_json_string(out, key);
    out.push_str(":[");
    for (i, text) in texts.iter().enumerate() {
        if i > 0 {
            out.push(',');
        }
        out.push_str("{\"text\":");
        push_json_string(out, text);
        out.push('}');
    }
    out.push(']');
}

struct ExtractedPair {
    label: &'static str,
    mode: PairMode,
    value_type: &'static str,
    optional: bool,
}

fn ocr_extract_fields(rule: &OcrRule) -> Vec<(&'static str, ExtractedPair)> {
    let mut out: Vec<(&'static str, ExtractedPair)> = Vec::new();
    for pair in rule.pairs {
        let (key, value_type) = match pair.field {
            PairField::Amount => ("amount", "decimal"),
            PairField::Merchant => ("merchant", "string"),
            PairField::OrderId => ("orderId", "string"),
            PairField::Time => ("time", "epochMs"),
            PairField::Account => ("account", "string"),
            PairField::Remark => ("note", "string"),
            PairField::Status => continue,
        };
        if out.iter().any(|(existing, _)| *existing == key) {
            continue;
        }
        out.push((
            key,
            ExtractedPair {
                label: pair.label,
                mode: pair.mode,
                value_type,
                optional: pair.optional,
            },
        ));
    }
    let order = [
        "amount",
        "merchant",
        "orderId",
        "time",
        "account",
        "accountTo",
        "note",
    ];
    out.sort_by_key(|(key, _)| {
        order
            .iter()
            .position(|candidate| candidate == key)
            .unwrap_or(order.len())
    });
    out
}

fn page_kind_name(page: crate::PageKind) -> &'static str {
    match page {
        crate::PageKind::PaySuccess => "PaySuccess",
        crate::PageKind::ReceiveSuccess => "ReceiveSuccess",
        crate::PageKind::TransferSuccess => "TransferSuccess",
        crate::PageKind::BillDetail => "BillDetail",
        crate::PageKind::Unknown => "Unknown",
    }
}

fn push_json_string(out: &mut String, value: &str) {
    out.push('"');
    for ch in value.chars() {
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
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used, clippy::expect_used)]
    use super::*;
    use crate::v1json::{self, JsonValue};

    fn assert_no_empty_arrays(value: &JsonValue) {
        match value {
            JsonValue::Array(items) => {
                assert!(!items.is_empty(), "export must omit empty arrays");
                for item in items {
                    assert_no_empty_arrays(item);
                }
            }
            JsonValue::Object(entries) => {
                for (_, child) in entries {
                    assert_no_empty_arrays(child);
                }
            }
            _ => {}
        }
    }

    #[test]
    fn export_has_scene_contract_and_six_ocr_rules() {
        let json = export_builtin_v1_json("Builtin", &[]);
        let value =
            v1json::parse_raw(json.as_bytes(), v1json::MAX_JSON_BYTES).expect("strict json");
        let pack = crate::v1rules::compile_pack(&value).expect("compile_pack(export)");
        assert_eq!(pack.id, "rstar.builtin");
        assert_no_empty_arrays(&value);
        let apps = value.get("apps").and_then(|v| v.as_array()).expect("apps");
        assert!(!apps.is_empty());
        let mut rule_ids = Vec::new();
        let mut scene_ok = true;
        for app in apps {
            assert!(app.get("modes").is_none());
            assert!(app.get("icon").is_none());
            let scene_ids: Vec<&str> = app
                .get("scenes")
                .and_then(|v| v.as_array())
                .expect("scenes")
                .iter()
                .map(|scene| scene.get("id").and_then(|v| v.as_str()).expect("id"))
                .collect();
            for scene in app
                .get("scenes")
                .and_then(|v| v.as_array())
                .expect("scenes")
            {
                assert!(scene.get("id").and_then(|v| v.as_str()).is_some());
                assert!(scene.get("name").and_then(|v| v.as_str()).is_some());
                assert!(scene.get("nameEn").and_then(|v| v.as_str()).is_some());
            }
            for rule in app.get("rules").and_then(|v| v.as_array()).expect("rules") {
                let rid = rule.get("id").and_then(|v| v.as_str()).expect("rule id");
                rule_ids.push(rid.to_string());
                let scene = rule.get("scene").and_then(|v| v.as_str()).expect("scene");
                if !scene_ids.contains(&scene) {
                    scene_ok = false;
                }
                assert!(rule.get("modes").is_none());
                assert!(rule.get("direction").is_none());
                assert!(rule.get("locale").is_none());
                let when = rule.get("when").and_then(|v| v.as_object()).expect("when");
                for (key, _) in when {
                    assert!(
                        matches!(
                            key.as_str(),
                            "activityIds"
                                | "excludeActivityIds"
                                | "all"
                                | "any"
                                | "none"
                                | "pageKind"
                        ),
                        "unexpected when key {key}"
                    );
                }
                let emit = rule.get("emit").and_then(|v| v.as_object()).expect("emit");
                for (key, _) in emit {
                    assert!(matches!(
                        key.as_str(),
                        "type"
                            | "amount"
                            | "currency"
                            | "time"
                            | "merchant"
                            | "note"
                            | "accountFrom"
                            | "accountTo"
                            | "orderId"
                            | "categoryHint"
                    ));
                }
                if rule.get("mode").and_then(|v| v.as_str()) != Some("ocr") {
                    assert!(emit.iter().all(|(k, _)| k != "currency"));
                }
            }
        }
        assert!(scene_ok);
        assert!(rule_ids.iter().any(|id| id == "wechat.a11y.pay_success"));
        assert!(rule_ids.iter().any(|id| id == "wechat.notice.pay_success"));
        for ocr_id in [
            "wechat.ocr.pay_detail",
            "wechat.ocr.pay_detail_en",
            "wechat.ocr.receive_detail_en",
            "wechat.ocr.bill_detail",
            "wechat.ocr.merchant_transfer",
            "alipay.ocr.bill_detail",
        ] {
            assert!(rule_ids.iter().any(|id| id == ocr_id), "missing {ocr_id}");
        }
    }

    #[test]
    fn export_uses_caller_supplied_scene_text() {
        let texts = [BuiltinSceneText {
            scene_id: "wechat.pay_success",
            name: "Pay \"OK\"",
            name_en: "Pay OK",
            aliases: &["pay"],
        }];
        let json = export_builtin_v1_json("Builtin", &texts);
        let value = v1json::parse(&json).expect("strict json");
        let wechat = value
            .get("apps")
            .and_then(|v| v.as_array())
            .and_then(|apps| {
                apps.iter()
                    .find(|a| a.get("name").and_then(|v| v.as_str()) == Some("wechat"))
            })
            .expect("wechat app");
        let scene = wechat
            .get("scenes")
            .and_then(|v| v.as_array())
            .and_then(|scenes| {
                scenes
                    .iter()
                    .find(|s| s.get("id").and_then(|v| v.as_str()) == Some("wechat.pay_success"))
            })
            .expect("scene");
        assert_eq!(
            scene.get("name").and_then(|v| v.as_str()),
            Some("Pay \"OK\"")
        );
        assert_eq!(scene.get("nameEn").and_then(|v| v.as_str()), Some("Pay OK"));
        assert_eq!(
            scene
                .get("aliases")
                .and_then(|v| v.as_array())
                .map(|a| a.len()),
            Some(1)
        );
        // 空别名数组必须省略。
        let no_alias = [BuiltinSceneText {
            scene_id: "wechat.pay_success",
            name: "Pay",
            name_en: "Pay",
            aliases: &[],
        }];
        let json2 = export_builtin_v1_json("Builtin", &no_alias);
        let value2 = v1json::parse(&json2).expect("strict json2");
        assert_no_empty_arrays(&value2);
        crate::v1rules::compile_pack(&value2).expect("compile");
    }

    #[test]
    fn frozen_examples_compile_with_strict_validator() {
        for (label, raw) in [
            (
                "minimal",
                include_str!("../../../docs/rules/examples/minimal.json"),
            ),
            (
                "multi-version",
                include_str!("../../../docs/rules/examples/multi-version.json"),
            ),
        ] {
            let value = v1json::parse_raw(raw.as_bytes(), v1json::MAX_JSON_BYTES)
                .unwrap_or_else(|e| panic!("{label}: {e}"));
            crate::v1rules::compile_pack(&value).unwrap_or_else(|e| panic!("{label}: {e}"));
        }
    }
}
