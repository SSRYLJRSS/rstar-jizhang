//! rule-pack-v2 运行期 `defs` 只读查询与 token 子序列匹配（规范 §6.1.2 / §6.5）。

use crate::v2::budget::{Budget, BudgetScope};
use crate::v2::ir::{V2CompiledDefs, V2DefValue, V2TableDef, V2TableFallback, V2TableMatch};
use crate::v2::value::V2Value;

/// `eval_table` 匹配结果。
#[allow(dead_code)]
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum TableMatch {
    /// 命中表项或字面量 `fallback`。
    Value(String),
    /// `fallback == "keep"`（调用方保留原输入值）。
    Keep,
    /// `fallback == "empty"`（调用方视作缺失，继续走 `byHour`/`onMissing`）。
    Empty,
}

/// 按键查询 `defs.values` 并转换为运行期 `V2Value`。
#[allow(dead_code)]
pub(crate) fn lookup_def_value(defs: &V2CompiledDefs, key: &str) -> Option<V2Value> {
    defs.values.get(key).map(|v| match v {
        V2DefValue::String(s) => V2Value::String(s.clone()),
        V2DefValue::Int(n) => V2Value::Int(*n),
        V2DefValue::StringArray(items) => {
            V2Value::Array(items.iter().cloned().map(V2Value::String).collect())
        }
        V2DefValue::IntArray(items) => {
            V2Value::Array(items.iter().copied().map(V2Value::Int).collect())
        }
    })
}

fn fold_ascii(s: &str, ci: bool) -> String {
    if ci {
        s.to_ascii_lowercase()
    } else {
        s.to_string()
    }
}

/// 按非 ASCII 字母数字切分连续 ASCII 字母数字 token。
fn tokenize_ascii_alnum(s: &str) -> Vec<&str> {
    let mut out = Vec::new();
    let bytes = s.as_bytes();
    let mut i = 0usize;
    while i < bytes.len() {
        while i < bytes.len() && !bytes[i].is_ascii_alphanumeric() {
            i += 1;
        }
        let start = i;
        while i < bytes.len() && bytes[i].is_ascii_alphanumeric() {
            i += 1;
        }
        if i > start {
            if let Some(tok) = s.get(start..i) {
                out.push(tok);
            }
        }
    }
    out
}

/// 连续 token 子序列匹配（规范 §6.1.2 / §6.5，`ci` 仅折叠 ASCII）。
pub(crate) fn match_tokens(
    haystack: &str,
    needle: &str,
    ci: bool,
    budget: &mut Budget,
) -> Result<bool, BudgetScope> {
    budget.charge(1)?;
    let hay_s = fold_ascii(haystack, ci);
    let ndl_s = fold_ascii(needle, ci);
    let hay = tokenize_ascii_alnum(&hay_s);
    let ndl = tokenize_ascii_alnum(&ndl_s);
    if ndl.is_empty() || ndl.len() > hay.len() {
        return Ok(false);
    }
    for start in 0..=(hay.len() - ndl.len()) {
        budget.charge(1)?;
        if hay[start..start + ndl.len()] == ndl[..] {
            return Ok(true);
        }
    }
    Ok(false)
}

/// 在有序表中查找 `input`（输入须已完成 `map.trim`；顺序敏感，首匹配胜）。
#[allow(dead_code)]
pub(crate) fn eval_table(
    table: &V2TableDef,
    input: &str,
    budget: &mut Budget,
) -> Result<TableMatch, BudgetScope> {
    let ci = table.ascii_case_insensitive;
    let hay = fold_ascii(input, ci);
    for (k, v) in &table.entries {
        budget.charge(1)?;
        let matched = match table.match_kind {
            V2TableMatch::Exact => hay == fold_ascii(k, ci),
            V2TableMatch::Contains => hay.contains(&fold_ascii(k, ci)),
            V2TableMatch::Prefix => hay.starts_with(&fold_ascii(k, ci)),
            V2TableMatch::Suffix => hay.ends_with(&fold_ascii(k, ci)),
            V2TableMatch::Token => match_tokens(input, k, ci, budget)?,
        };
        if matched {
            return Ok(TableMatch::Value(v.clone()));
        }
    }
    Ok(match &table.fallback {
        V2TableFallback::Keep => TableMatch::Keep,
        V2TableFallback::Empty => TableMatch::Empty,
        V2TableFallback::Literal(lit) => TableMatch::Value(lit.clone()),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn match_tokens_requires_contiguous_ascii_tokens() {
        let mut b = Budget::new_event();
        assert_eq!(
            match_tokens(
                "Payment Received Successfully!",
                "received successfully",
                true,
                &mut b
            ),
            Ok(true)
        );
        assert_eq!(
            match_tokens(
                "Payment Received Today Successfully",
                "received successfully",
                true,
                &mut b
            ),
            Ok(false)
        );
        assert_eq!(
            match_tokens("Transaction ID: 123", "transaction id", false, &mut b),
            Ok(false)
        );
    }

    #[test]
    fn eval_table_first_match_and_fallback() {
        let mut b = Budget::new_event();
        let table = V2TableDef {
            match_kind: V2TableMatch::Contains,
            ascii_case_insensitive: true,
            entries: vec![
                ("pay".into(), "first".into()),
                ("payment".into(), "second".into()),
            ],
            fallback: V2TableFallback::Literal("other".into()),
        };
        assert_eq!(
            eval_table(&table, "PAYMENT OK", &mut b),
            Ok(TableMatch::Value("first".into()))
        );
        assert_eq!(
            eval_table(&table, "refund", &mut b),
            Ok(TableMatch::Value("other".into()))
        );
    }
}
