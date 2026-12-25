//! 自动记账规则文件解析（ADR-0058）。零依赖 INI，只消费纯数据。
//!
//! 语法（第一期）：`[meta]`、`[*.activities] extra = a, b`、`[categories] 分类 = 词1, 词2`。
//! - UTF-8、`#` 整行注释、`=` 分隔、无续行/插值/行内注释；
//! - 中文逗号 `，` 不作分隔符（`付款方式，零钱` 必须原样保留）；
//! - 未知 section/key 忽略（前向兼容）；页面谓词不在此文件里。

use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::SystemTime;

use rstar_autoparse::Ruleset;

/// 规则文件缓存：路径 + mtime+len 不变就不重读（ADR-0058）。
struct RulesCache {
    path: PathBuf,
    mtime: Option<SystemTime>,
    len: u64,
    rules: Ruleset,
}

static RULES: Mutex<Option<RulesCache>> = Mutex::new(None);

/// 读取规则文件：内部 `filesDir/rules/auto_rules.ini` 优先，外部候选存在时覆盖。
/// 缺失/解析失败回退内置（空覆盖）。
pub fn load_rules(internal: &Path, external: Option<&Path>) -> Ruleset {
    let mut path = internal.join("rules").join("auto_rules.ini");
    if let Some(ext) = external {
        let candidate = ext.join("rules").join("auto_rules.ini");
        if candidate.exists() {
            path = candidate;
        }
    }
    let meta = std::fs::metadata(&path).ok();
    let mtime = meta.as_ref().and_then(|m| m.modified().ok());
    let len = meta.as_ref().map(|m| m.len()).unwrap_or(0);
    let Ok(mut guard) = RULES.lock() else {
        return Ruleset::builtin();
    };
    if let Some(c) = guard.as_ref() {
        if c.path == path && c.mtime == mtime && c.len == len {
            return c.rules.clone();
        }
    }
    let rules = match std::fs::read_to_string(&path) {
        Ok(text) => parse_rules(&text).unwrap_or_else(|e| {
            log::warn!("自动记账规则解析失败，回退内置: {e}");
            Ruleset::builtin()
        }),
        Err(_) => Ruleset::builtin(),
    };
    *guard = Some(RulesCache {
        path,
        mtime,
        len,
        rules: rules.clone(),
    });
    rules
}

/// 清规则文件缓存（覆盖/订阅刷新后强制重读）。
pub fn clear_rules_cache() {
    if let Ok(mut guard) = RULES.lock() {
        *guard = None;
    }
}

/// 解析规则文件；语法错误返回带行号的错误，调用方回退内置规则。
pub fn parse_rules(text: &str) -> Result<Ruleset, String> {
    let mut rules = Ruleset::builtin();
    let mut section = String::new();
    for (idx, raw) in text.lines().enumerate() {
        let line = raw.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        if line.starts_with('[') {
            let Some(end) = line.find(']') else {
                return Err(format!("line {}: unclosed section", idx + 1));
            };
            if !line[end + 1..].trim().is_empty() {
                return Err(format!("line {}: trailing content after section", idx + 1));
            }
            section = line[1..end].trim().to_ascii_lowercase();
            continue;
        }
        let Some((k, v)) = line.split_once('=') else {
            return Err(format!("line {}: missing '='", idx + 1));
        };
        let key = k.trim().to_ascii_lowercase();
        let val = v.trim();
        if key.is_empty() {
            return Err(format!("line {}: empty key", idx + 1));
        }
        match section.as_str() {
            // schema/version 只做记录；加载层不因版本旧而拒绝（回滚需要）
            "meta" => {}
            s if s.ends_with(".activities") => {
                if key == "extra" {
                    for item in val.split(',') {
                        let a = item.trim();
                        if !a.is_empty() && !rules.extra_ali_activities.iter().any(|x| x == a) {
                            rules.extra_ali_activities.push(a.to_string());
                        }
                    }
                }
            }
            "categories" => {
                let kws: Vec<String> = val
                    .split(',')
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string)
                    .collect();
                if !kws.is_empty() {
                    rules.category_overrides.push((key, kws));
                }
            }
            _ => {}
        }
    }
    Ok(rules)
}

/// JNI 入口仅安卓目标编译；纯参数/诊断映射留在此处，供宿主单测覆盖实际接线。
#[cfg_attr(not(target_os = "android"), allow(dead_code))]
pub(crate) mod bridge_wiring {
    use super::Ruleset;
    use rstar_autoparse::ocr::{OcrEvalDiag, OcrParsed};
    use rstar_autoparse::{RuleCandidates, V1RulePack};

    /// 取规则文件中的支付宝扩展 activity，供 a11y 解析输入直接借用。
    pub(crate) fn extra_ali_activities(rules: &Ruleset) -> &[String] {
        &rules.extra_ali_activities
    }

    /// 为通知解析提供规则覆盖层，同时保留 builtin 兜底。
    pub(crate) fn notice_candidates<'a>(
        rules: &'a Ruleset,
        subscriptions: &'a [V1RulePack],
        preferred_pack_id: Option<&'a str>,
    ) -> RuleCandidates<'a> {
        RuleCandidates {
            builtin: Some(rules),
            subscriptions,
            preferred_pack_id,
        }
    }

    /// OCR 解析结果中供 JNI 诊断与入库使用的字段。
    #[derive(Debug, Clone, Copy, PartialEq, Eq)]
    pub(crate) struct OcrDiagFields<'a> {
        pub(crate) rule_id: &'a str,
        pub(crate) min_conf_permille: i32,
        pub(crate) low_confidence: bool,
        pub(crate) budget_exceeded: bool,
        pub(crate) reason: &'a str,
    }

    /// 优先采用 additive 诊断，并为既有 v1/builtin 路径保留原字段语义。
    pub(crate) fn ocr_diag_fields<'a>(
        parsed: &'a OcrParsed,
        diag: &'a OcrEvalDiag,
    ) -> OcrDiagFields<'a> {
        let rule_id = diag.rule_id.as_deref().or(parsed.rule_id).unwrap_or("-");
        let fallback_reason = if diag.low_confidence {
            "LowConfidence"
        } else if parsed.notes.version_unknown {
            "VersionUnknown"
        } else {
            "Ok"
        };
        let reason = diag
            .reason
            .as_deref()
            .filter(|value| !value.is_empty())
            .unwrap_or(fallback_reason);
        OcrDiagFields {
            rule_id,
            min_conf_permille: diag.min_conf_permille,
            low_confidence: diag.low_confidence,
            budget_exceeded: diag.budget_exceeded,
            reason,
        }
    }
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used, clippy::expect_used)]
    use super::*;
    use rstar_autoparse::ocr::{
        parse_ocr_candidates_with_diag, OcrCandidates, OcrInput, OcrLine, OCR_RULES,
    };
    use rstar_autoparse::overrides::Overrides;
    use rstar_autoparse::v1json;
    use rstar_autoparse::v1rules::{compile_pack, V1RulePack};
    use rstar_autoparse::{
        parse_candidates_with_overrides, parse_notification_candidates_with_overrides, PageInput,
        RuleCandidates, VersionInfo,
    };

    #[test]
    fn parses_extra_activities_and_categories() {
        let text = "\
[meta]
schema = 1
version = 2026120701

[alipay.activities]
extra = com.example.PayActivity, com.example.OtherActivity

[categories]
咖啡 = 星巴克, 瑞幸
";
        let r = parse_rules(text).expect("parse");
        assert_eq!(r.extra_ali_activities.len(), 2);
        assert_eq!(r.category_overrides.len(), 1);
        assert_eq!(r.category_overrides[0].0, "咖啡");
        assert_eq!(r.category_overrides[0].1, vec!["星巴克", "瑞幸"]);
    }

    #[test]
    fn chinese_comma_is_not_a_separator() {
        let r = parse_rules("[categories]\n餐饮 = 付款方式，零钱, 餐\n").expect("parse");
        assert_eq!(r.category_overrides[0].1[0], "付款方式，零钱");
        assert_eq!(r.category_overrides[0].1[1], "餐");
    }

    #[test]
    fn unknown_sections_are_ignored() {
        let r = parse_rules("[future]\nkey = value\n").expect("parse");
        assert!(r.is_empty());
    }

    #[test]
    fn missing_equals_is_an_error() {
        assert!(parse_rules("[categories]\n餐饮\n").is_err());
    }

    #[test]
    fn currency_sections_are_ignored() {
        let r = parse_rules(
            "\
[currency]
code = CNY
decimals = 2
extra = com.example.ShouldNotBeAdded

[categories]
咖啡 = 星巴克
",
        )
        .expect("parse");
        assert_eq!(
            r,
            Ruleset {
                extra_ali_activities: Vec::new(),
                category_overrides: vec![("咖啡".to_string(), vec!["星巴克".to_string()])],
            }
        );
    }

    #[test]
    fn legacy_rules_sample_output_is_unchanged() {
        // 旧规则样例逐字段回归：预留段不得改变既有规则输出。
        let text = "\
[meta]
schema = 1
version = 2026120701

[alipay.activities]
extra = com.example.PayActivity, com.example.OtherActivity

[categories]
咖啡 = 星巴克, 瑞幸
餐饮 = 外卖, 堂食
";
        let r = parse_rules(text).expect("parse");
        assert_eq!(
            r,
            Ruleset {
                extra_ali_activities: vec![
                    "com.example.PayActivity".to_string(),
                    "com.example.OtherActivity".to_string(),
                ],
                category_overrides: vec![
                    (
                        "咖啡".to_string(),
                        vec!["星巴克".to_string(), "瑞幸".to_string()],
                    ),
                    (
                        "餐饮".to_string(),
                        vec!["外卖".to_string(), "堂食".to_string()],
                    ),
                ],
            }
        );
    }

    fn synthetic_pack(json: &str) -> V1RulePack {
        compile_pack(&v1json::parse(json).expect("synthetic pack json")).expect("synthetic pack")
    }

    #[test]
    fn a11y_wiring_carries_rules_extra_activities_once() {
        let rules = parse_rules(
            "\
[alipay.activities]
extra = com.example.SyntheticPay, com.example.SyntheticPay

[categories]
咖啡 = 星巴克
",
        )
        .expect("rules");
        assert_eq!(rules.extra_ali_activities, ["com.example.SyntheticPay"]);
        let pack = synthetic_pack(
            r#"{
              "schema": 2, "id": "sub.bridge.a11y", "name": "Bridge", "version": 1, "minEngine": 2,
              "apps": [{
                "packageNames": ["com.eg.android.AlipayGphone"],
                "scenes": [{ "id": "alipay.pay_success", "name": "PS" }],
                "rules": [{
                  "id": "r_bridge_activity", "mode": "a11y", "scene": "alipay.pay_success",
                  "when": { "source": "a11y.activity", "op": "in", "values": { "source": "a11y.extraActivities" } },
                  "steps": [{ "op": "extract", "as": "amt", "source": "a11y.texts", "kind": "builtinMoney" }],
                  "emit": { "type": "expense", "amount": "{amt}", "note": "星巴克消费" }
                }]
              }]
            }"#,
        );
        let subscriptions = [pack];
        let texts = ["付款成功".to_string(), "¥32.00".to_string()];
        let input = PageInput {
            package: "com.eg.android.AlipayGphone",
            activity: "com.example.SyntheticPay",
            version: VersionInfo::default(),
            texts: &texts,
            now_ms: 1_760_000_000_000,
            utc_offset_ms: 28_800_000,
            hour: 12,
            extra_ali_activities: bridge_wiring::extra_ali_activities(&rules),
        };
        assert_eq!(
            input.extra_ali_activities,
            rules.extra_ali_activities.as_slice()
        );
        let candidates = RuleCandidates {
            builtin: Some(&rules),
            subscriptions: &subscriptions,
            preferred_pack_id: None,
        };
        let outcome = parse_candidates_with_overrides(input, &candidates, &Overrides::empty());
        assert_eq!(outcome.draft.expect("draft").amount, 3200);
        assert_eq!(outcome.category_name.as_deref(), Some("咖啡"));
    }

    #[test]
    fn notice_wiring_keeps_builtin_fallback_and_v2_category_overrides() {
        let rules = parse_rules("[categories]\n咖啡 = 星巴克\n").expect("rules");
        let pack = synthetic_pack(
            r#"{
              "schema": 2, "id": "sub.bridge.notice", "name": "Bridge", "version": 1, "minEngine": 2,
              "apps": [{
                "packageNames": ["com.tencent.mm"],
                "scenes": [{ "id": "wechat.pay_success", "name": "PS" }],
                "rules": [{
                  "id": "r_bridge_notice", "mode": "notice", "scene": "wechat.pay_success",
                  "when": { "source": "notice.texts", "op": "contains", "text": "付款" },
                  "steps": [{ "op": "extract", "as": "amt", "source": "notice.texts", "kind": "notificationAmount" }],
                  "emit": { "type": "expense", "amount": "{amt}", "note": "星巴克付款" }
                }]
              }]
            }"#,
        );
        let subscriptions = [pack];
        let candidates = bridge_wiring::notice_candidates(&rules, &subscriptions, None);
        assert_eq!(candidates.builtin, Some(&rules));
        let texts = ["微信支付".to_string(), "付款32.00元".to_string()];
        let v2 = parse_notification_candidates_with_overrides(
            "com.tencent.mm",
            &texts,
            1_760_000_000_000,
            12,
            VersionInfo::default(),
            &candidates,
            &Overrides::empty(),
        );
        assert_eq!(v2.draft.expect("v2 draft").amount, 3200);
        assert_eq!(v2.category_name.as_deref(), Some("咖啡"));

        let builtin_candidates = bridge_wiring::notice_candidates(&rules, &[], None);
        let builtin_texts = [
            "微信支付".to_string(),
            "支付成功 星巴克 32.00元".to_string(),
        ];
        let builtin = parse_notification_candidates_with_overrides(
            "com.tencent.mm",
            &builtin_texts,
            1_760_000_000_000,
            12,
            VersionInfo::default(),
            &builtin_candidates,
            &Overrides::empty(),
        );
        assert_eq!(builtin.draft.expect("builtin draft").amount, 3200);
        assert_ne!(builtin.category_name.as_deref(), Some("咖啡"));
    }

    #[test]
    fn ocr_wiring_maps_dynamic_rule_and_diagnostics_for_jni() {
        let pack = synthetic_pack(
            r#"{
              "schema": 2, "id": "sub.bridge.ocr", "name": "Bridge", "version": 1, "minEngine": 2,
              "apps": [{
                "packageNames": ["com.tencent.mm"],
                "scenes": [{ "id": "s_first", "name": "First" }],
                "rules": [{
                  "id": "ro1", "mode": "ocr", "scene": "s_first", "when": {},
                  "steps": [
                    { "op": "extract", "as": "amt", "source": "ocr.lines", "kind": "standaloneAmount" },
                    { "op": "time", "as": "tm", "source": "ocr.lines", "kind": "builtinPage" }
                  ],
                  "emit": { "type": "expense", "amount": "{amt.cents}", "currency": "CNY", "time": "{tm.epochMs}", "timeFallback": "reject" }
                }]
              }]
            }"#,
        );
        let subscriptions = [pack];
        let lines = vec![
            OcrLine {
                text: "账单详情".into(),
                left: 0,
                top: 0,
                right: 100,
                bottom: 20,
                conf_permille: 900,
            },
            OcrLine {
                text: "¥12.00".into(),
                left: 0,
                top: 40,
                right: 100,
                bottom: 60,
                conf_permille: 520,
            },
            OcrLine {
                text: "支付时间 2026-01-02 10:00:00".into(),
                left: 0,
                top: 80,
                right: 200,
                bottom: 100,
                conf_permille: 900,
            },
        ];
        let input = OcrInput {
            package: "com.tencent.mm",
            version: VersionInfo::default(),
            lines: &lines,
            now_ms: 1_760_000_000_000,
            utc_offset_ms: 28_800_000,
            hour: 10,
        };
        let candidates = OcrCandidates {
            builtin: OCR_RULES,
            subscriptions: &subscriptions,
            preferred_pack_id: None,
        };
        let parsed =
            parse_ocr_candidates_with_diag(&input, &candidates, &Overrides::empty()).expect("ocr");
        assert_eq!(parsed.parsed.rule_id, None);
        let mapped = bridge_wiring::ocr_diag_fields(&parsed.parsed, &parsed.diag);
        assert_eq!(mapped.rule_id, "ro1");
        assert_eq!(mapped.min_conf_permille, 520);
        assert!(mapped.low_confidence);
        assert!(!mapped.budget_exceeded);
        assert_eq!(mapped.reason, "LowConfidence");

        let mut extended = parsed.diag.clone();
        extended.budget_exceeded = true;
        extended.reason = Some("budget_exceeded".into());
        let mapped = bridge_wiring::ocr_diag_fields(&parsed.parsed, &extended);
        assert!(mapped.budget_exceeded);
        assert_eq!(mapped.reason, "budget_exceeded");

        let builtin_candidates = OcrCandidates {
            builtin: OCR_RULES,
            subscriptions: &[],
            preferred_pack_id: None,
        };
        let mut builtin_lines = Vec::new();
        let rows = [
            ("支付成功", ""),
            ("支付金额", "-35.20"),
            ("商户全称", "合成商户"),
            ("支付时间", "2026-12-16 12:34:56"),
            ("交易单号", "4200001234567890"),
        ];
        for (index, (label, value)) in rows.into_iter().enumerate() {
            let top = 100 + index as i32 * 60;
            builtin_lines.push(OcrLine {
                text: label.into(),
                left: 80,
                top,
                right: 220,
                bottom: top + 20,
                conf_permille: 900,
            });
            if !value.is_empty() {
                builtin_lines.push(OcrLine {
                    text: value.into(),
                    left: 320,
                    top,
                    right: 500,
                    bottom: top + 20,
                    conf_permille: 900,
                });
            }
        }
        let builtin_input = OcrInput {
            package: "com.tencent.mm",
            version: VersionInfo::normalized(Some("8.0.50"), Some(100)),
            lines: &builtin_lines,
            now_ms: 1_760_000_000_000,
            utc_offset_ms: 28_800_000,
            hour: 12,
        };
        let builtin = parse_ocr_candidates_with_diag(
            &builtin_input,
            &builtin_candidates,
            &Overrides::empty(),
        )
        .expect("builtin ocr");
        let mapped = bridge_wiring::ocr_diag_fields(&builtin.parsed, &builtin.diag);
        assert_eq!(mapped.rule_id, "wechat.ocr.pay_detail");
        assert_eq!(mapped.min_conf_permille, 900);
        assert!(!mapped.low_confidence);
        assert!(!mapped.budget_exceeded);
        assert_eq!(mapped.reason, "Ok");
    }
}
