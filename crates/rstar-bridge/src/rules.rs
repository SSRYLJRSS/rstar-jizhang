//! 自动记账规则文件解析（ADR-0058）。零依赖 INI，只消费纯数据。
//!
//! 语法（第一期）：`[meta]`、`[*.activities] extra = a, b`、`[categories] 分类 = 词1, 词2`。
//! - UTF-8、`#` 整行注释、`=` 分隔、无续行/插值/行内注释；
//! - 中文逗号 `，` 不作分隔符（`付款方式，零钱` 必须原样保留）；
//! - 未知 section/key 忽略（前向兼容）；页面谓词不在此文件里。

use rstar_autoparse::Ruleset;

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

#[cfg(test)]
mod tests {
    use super::*;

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
}
