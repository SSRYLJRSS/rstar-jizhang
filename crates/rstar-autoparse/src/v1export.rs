//! 内置规则导出为 v1 形状 JSON（ADR-0082）。
//!
//! 产物仅用于结构锁定/接口契约样例，**不是可消费订阅包**：a11y/notice 规则用
//! `when.engine="builtin"` 占位，订阅运行时不解析该产物。包名与场景文本由调用方传入，
//! 本模块不写任何中文/用户文案。

use crate::catalog::{self, RuleMode, SceneSpec, VersionSpec};
use crate::ocr::{OcrRule, PairField, PairMode, RuleLocale, OCR_RULES};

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
        if scenes.is_empty() {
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
        out.push_str(",\"modes\":[");
        let modes = app_modes(&scenes);
        for (i, mode) in modes.iter().enumerate() {
            if i > 0 {
                out.push(',');
            }
            push_json_string(&mut out, mode.as_str());
        }
        out.push_str("],\"scenes\":[");
        for (i, scene) in scenes.iter().enumerate() {
            if i > 0 {
                out.push(',');
            }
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
                if let Some(ocr_rule) = OCR_RULES.iter().find(|rule| rule.id == meta.rule_id) {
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

fn app_modes(scenes: &[&SceneSpec]) -> Vec<RuleMode> {
    let mut out = Vec::new();
    for mode in [RuleMode::A11y, RuleMode::Notice, RuleMode::Ocr] {
        if scenes.iter().any(|scene| scene.modes.contains(&mode)) {
            out.push(mode);
        }
    }
    out
}

fn push_scene(out: &mut String, scene: &SceneSpec, texts: &[BuiltinSceneText<'_>]) {
    let text = texts.iter().find(|t| t.scene_id == scene.id);
    out.push_str("{\"id\":");
    push_json_string(out, scene.id);
    out.push_str(",\"name\":");
    push_json_string(out, text.map(|t| t.name).unwrap_or(scene.id));
    out.push_str(",\"nameEn\":");
    push_json_string(out, text.map(|t| t.name_en).unwrap_or(scene.id));
    out.push_str(",\"aliases\":[");
    if let Some(text) = text {
        for (i, alias) in text.aliases.iter().enumerate() {
            if i > 0 {
                out.push(',');
            }
            push_json_string(out, alias);
        }
    }
    out.push_str("]}");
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
    out.push_str(",\"when\":{\"engine\":\"builtin\",\"scene\":");
    push_json_string(out, scene.id);
    out.push_str("},\"extract\":{},\"emit\":{}}");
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
    out.push_str(",\"when\":{\"engine\":\"builtin\",\"scene\":");
    push_json_string(out, scene.id);
    out.push_str(",\"all\":[");
    for (i, text) in rule.all_text.iter().enumerate() {
        if i > 0 {
            out.push(',');
        }
        out.push_str("{\"text\":");
        push_json_string(out, text);
        out.push('}');
    }
    out.push_str("],\"any\":[");
    for (i, text) in rule.status_any.iter().enumerate() {
        if i > 0 {
            out.push(',');
        }
        out.push_str("{\"text\":");
        push_json_string(out, text);
        out.push('}');
    }
    out.push_str("],\"none\":[");
    for (i, text) in rule.none_text.iter().enumerate() {
        if i > 0 {
            out.push(',');
        }
        out.push_str("{\"text\":");
        push_json_string(out, text);
        out.push('}');
    }
    out.push_str("],\"pairs\":[");
    for (i, pair) in rule.pairs.iter().enumerate() {
        if i > 0 {
            out.push(',');
        }
        out.push_str("{\"label\":");
        push_json_string(out, pair.label);
        out.push_str(",\"value\":");
        push_json_string(
            out,
            match pair.mode {
                PairMode::SameLine => "sameLine",
                PairMode::NextLine => "nextLine",
            },
        );
        out.push_str(",\"field\":");
        push_json_string(
            out,
            match pair.field {
                PairField::Status => "status",
                PairField::Amount => "amount",
                PairField::Merchant => "merchant",
                PairField::Remark => "remark",
                PairField::Account => "account",
                PairField::Time => "time",
                PairField::OrderId => "orderId",
            },
        );
        out.push_str(",\"optional\":");
        out.push_str(if pair.optional { "true" } else { "false" });
        out.push('}');
    }
    out.push_str("],\"pageKind\":");
    push_json_string(out, page_kind_name(rule.page_kind));
    out.push_str(",\"direction\":{\"expenseAnchors\":[");
    for (i, text) in rule.direction.expense_anchors.iter().enumerate() {
        if i > 0 {
            out.push(',');
        }
        push_json_string(out, text);
    }
    out.push_str("],\"incomeAnchors\":[");
    for (i, text) in rule.direction.income_anchors.iter().enumerate() {
        if i > 0 {
            out.push(',');
        }
        push_json_string(out, text);
    }
    out.push_str("],\"english\":");
    out.push_str(if rule.direction.english {
        "true"
    } else {
        "false"
    });
    out.push_str("},\"currency\":");
    match rule.currency {
        Some(currency) => push_json_string(out, currency),
        None => out.push_str("null"),
    }
    out.push_str(",\"locale\":");
    push_json_string(
        out,
        match rule.locale {
            RuleLocale::Zh => "zh",
            RuleLocale::En => "en",
        },
    );
    out.push_str("},\"extract\":{},\"emit\":{}}");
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
    use crate::v1json;

    #[test]
    fn export_has_scene_contract_and_six_ocr_rules() {
        let json = export_builtin_v1_json("Builtin", &[]);
        let value = v1json::parse(&json).expect("strict json");
        let apps = value.get("apps").and_then(|v| v.as_array()).expect("apps");
        assert!(!apps.is_empty());
        let mut rule_ids = Vec::new();
        let mut scene_ok = true;
        for app in apps {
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
                assert!(scene.get("aliases").and_then(|v| v.as_array()).is_some());
            }
            for rule in app.get("rules").and_then(|v| v.as_array()).expect("rules") {
                let rid = rule.get("id").and_then(|v| v.as_str()).expect("rule id");
                rule_ids.push(rid.to_string());
                let scene = rule.get("scene").and_then(|v| v.as_str()).expect("scene");
                if !scene_ids.contains(&scene) {
                    scene_ok = false;
                }
            }
        }
        assert!(scene_ok);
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
    }
}
