//! rule-pack-v2 运行期值类型、内置记录、路径读取、模板渲染与标量长度门（规范 §4）。

use std::collections::BTreeMap;

use crate::v2::budget::{Budget, BudgetScope, ReasonCode, MAX_SCALAR_LEN};
use crate::v2::ir::{V2Template, V2TemplateSeg};
use crate::v2schema::{PathSeg, VarPath};

/// 步骤级中止原因（携带预算作用域或普通原因码）。
#[allow(dead_code)]
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum StepAbort {
    Budget(BudgetScope),
    Reason {
        code: ReasonCode,
        text: Option<String>,
    },
}

impl From<BudgetScope> for StepAbort {
    fn from(scope: BudgetScope) -> Self {
        StepAbort::Budget(scope)
    }
}

/// 7 种基础运行期值（禁浮点；几何结构使用 `Record`）。
#[allow(dead_code)]
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum V2Value {
    String(String),
    Int(i64),
    AmountCents(i64),
    Bool(bool),
    Array(Vec<V2Value>),
    Record(Box<V2Record>),
    Missing,
}

/// 7 种固定内置记录形状（规范 §4.1）。
#[allow(dead_code)]
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum V2Record {
    OcrLine {
        text: String,
        left: i64,
        top: i64,
        right: i64,
        bottom: i64,
        conf_permille: i64,
    },
    OrderedLines {
        lines: Vec<V2Record>,
        rows: Vec<Vec<i64>>,
        order: Vec<i64>,
        row_of: Vec<i64>,
    },
    OcrSignedAmount {
        cents: i64,
        sign: String,
    },
    GroupTotal {
        count: i64,
        amount_cents: i64,
    },
    TimeValue {
        epoch_ms: i64,
        hour: i64,
    },
    UnionpayState {
        kind: String,
        account: Option<String>,
        account2: Option<String>,
        remark: Option<String>,
        shop: Option<String>,
        amount: Option<i64>,
        found: bool,
    },
    PddSplitPay {
        multi: bool,
        account: Option<String>,
    },
}

/// 模板渲染与路径读取所需的只读事件上下文。
#[allow(dead_code)]
#[derive(Debug, Clone, Default)]
pub(crate) struct V2RuntimeCtx {
    pub(crate) now_ms: i64,
    pub(crate) event_hour: Option<i64>,
    pub(crate) utc_offset_ms: i64,
}

/// 校验字符串长度不超过 4096 Unicode 标量（不截断）。
#[allow(dead_code)]
pub(crate) fn check_scalar_len(s: &str) -> Result<(), ReasonCode> {
    if s.chars().count() > MAX_SCALAR_LEN {
        return Err(ReasonCode::ValueTooLong);
    }
    Ok(())
}

/// 按规范 §4.1 将 `amountCents` 格式化为固定两位小数 `X.XX`（保留负号）。
pub(crate) fn format_amount_cents(cents: i64) -> String {
    let neg = cents < 0;
    let abs = cents.unsigned_abs();
    let yuan = abs / 100;
    let fen = abs % 100;
    if neg {
        format!("-{yuan}.{fen:02}")
    } else {
        format!("{yuan}.{fen:02}")
    }
}

fn opt_str(v: &Option<String>) -> V2Value {
    match v {
        Some(s) => V2Value::String(s.clone()),
        None => V2Value::Missing,
    }
}

fn record_field(rec: &V2Record, field: &str) -> V2Value {
    match rec {
        V2Record::OcrLine {
            text,
            left,
            top,
            right,
            bottom,
            conf_permille,
        } => match field {
            "text" => V2Value::String(text.clone()),
            "left" => V2Value::Int(*left),
            "top" => V2Value::Int(*top),
            "right" => V2Value::Int(*right),
            "bottom" => V2Value::Int(*bottom),
            "confPermille" => V2Value::Int(*conf_permille),
            _ => V2Value::Missing,
        },
        V2Record::OrderedLines {
            lines,
            rows,
            order,
            row_of,
        } => match field {
            "lines" => V2Value::Array(
                lines
                    .iter()
                    .cloned()
                    .map(|l| V2Value::Record(Box::new(l)))
                    .collect(),
            ),
            "rows" => V2Value::Array(
                rows.iter()
                    .map(|r| V2Value::Array(r.iter().copied().map(V2Value::Int).collect()))
                    .collect(),
            ),
            "order" => V2Value::Array(order.iter().copied().map(V2Value::Int).collect()),
            "rowOf" => V2Value::Array(row_of.iter().copied().map(V2Value::Int).collect()),
            _ => V2Value::Missing,
        },
        V2Record::OcrSignedAmount { cents, sign } => match field {
            "cents" => V2Value::AmountCents(*cents),
            "sign" => V2Value::String(sign.clone()),
            _ => V2Value::Missing,
        },
        V2Record::GroupTotal {
            count,
            amount_cents,
        } => match field {
            "count" => V2Value::Int(*count),
            "amountCents" => V2Value::AmountCents(*amount_cents),
            _ => V2Value::Missing,
        },
        V2Record::TimeValue { epoch_ms, hour } => match field {
            "epochMs" => V2Value::Int(*epoch_ms),
            "hour" => V2Value::Int(*hour),
            _ => V2Value::Missing,
        },
        V2Record::UnionpayState {
            kind,
            account,
            account2,
            remark,
            shop,
            amount,
            found,
        } => match field {
            "kind" => V2Value::String(kind.clone()),
            "account" => opt_str(account),
            "account2" => opt_str(account2),
            "remark" => opt_str(remark),
            "shop" => opt_str(shop),
            "amount" => match amount {
                Some(a) => V2Value::AmountCents(*a),
                None => V2Value::Missing,
            },
            "found" => V2Value::Bool(*found),
            _ => V2Value::Missing,
        },
        V2Record::PddSplitPay { multi, account } => match field {
            "multi" => V2Value::Bool(*multi),
            "account" => opt_str(account),
            _ => V2Value::Missing,
        },
    }
}

/// 从变量帧与只读上下文解析变量路径（越界/字段不存在/根缺失返回 `Missing`）。
pub(crate) fn resolve_path(
    frame: &BTreeMap<String, V2Value>,
    ctx: &V2RuntimeCtx,
    path: &VarPath,
) -> V2Value {
    let mut cur = match path.root.as_str() {
        "now" if path.segments.is_empty() => return V2Value::Int(ctx.now_ms),
        root => match frame.get(root) {
            Some(v) => v.clone(),
            None => return V2Value::Missing,
        },
    };
    for seg in &path.segments {
        cur = match (cur, seg) {
            (V2Value::Array(items), PathSeg::Index(idx)) => {
                items.get(*idx).cloned().unwrap_or(V2Value::Missing)
            }
            (V2Value::Record(rec), PathSeg::Field(f)) => record_field(&rec, f),
            _ => return V2Value::Missing,
        };
    }
    cur
}

/// 将已解析模板渲染为文本；必选占位符缺失返回 `Ok(None)`，超 4096 标量返回 `value_too_long`。
#[allow(dead_code)]
pub(crate) fn render_template(
    tpl: &V2Template,
    frame: &BTreeMap<String, V2Value>,
    ctx: &V2RuntimeCtx,
    budget: &mut Budget,
) -> Result<Option<String>, StepAbort> {
    let mut out = String::new();
    for seg in &tpl.segments {
        budget.charge(1)?;
        match seg {
            V2TemplateSeg::Lit(s) => out.push_str(s),
            V2TemplateSeg::Placeholder { path, optional } => {
                let val = resolve_path(frame, ctx, path);
                match val {
                    V2Value::Missing => {
                        if !*optional {
                            return Ok(None);
                        }
                    }
                    V2Value::String(s) => out.push_str(&s),
                    V2Value::Int(n) => {
                        let rendered = if n == 0 {
                            "0".to_string()
                        } else {
                            n.to_string()
                        };
                        out.push_str(&rendered);
                    }
                    V2Value::AmountCents(c) => out.push_str(&format_amount_cents(c)),
                    V2Value::Bool(_) | V2Value::Array(_) | V2Value::Record(_) => {
                        return Err(StepAbort::Reason {
                            code: ReasonCode::TemplateFailed,
                            text: None,
                        });
                    }
                }
            }
        }
    }
    if let Err(code) = check_scalar_len(&out) {
        return Err(StepAbort::Reason { code, text: None });
    }
    Ok(Some(out))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::v2schema::parse_var_path;

    #[test]
    fn formats_amount_cents_and_renders_templates() {
        assert_eq!(format_amount_cents(-1235), "-12.35");
        assert_eq!(format_amount_cents(5), "0.05");
        assert_eq!(format_amount_cents(0), "0.00");

        let mut frame = BTreeMap::new();
        frame.insert(
            "amt".into(),
            V2Value::Record(Box::new(V2Record::OcrSignedAmount {
                cents: 1234,
                sign: "minus".into(),
            })),
        );
        let ctx = V2RuntimeCtx {
            now_ms: 1000,
            event_hour: Some(9),
            utc_offset_ms: 28_800_000,
        };
        let mut b = Budget::new_event();
        let cents_path = parse_var_path("amt.cents").unwrap_or(VarPath {
            root: String::new(),
            segments: Vec::new(),
        });
        assert_eq!(
            resolve_path(&frame, &ctx, &cents_path),
            V2Value::AmountCents(1234)
        );
        let tpl = V2Template {
            raw: "{amt.cents}{opt?}".into(),
            segments: vec![
                V2TemplateSeg::Placeholder {
                    path: cents_path,
                    optional: false,
                },
                V2TemplateSeg::Placeholder {
                    path: parse_var_path("opt").unwrap_or(VarPath {
                        root: String::new(),
                        segments: Vec::new(),
                    }),
                    optional: true,
                },
            ],
        };
        assert_eq!(
            render_template(&tpl, &frame, &ctx, &mut b),
            Ok(Some("12.34".into()))
        );

        let missing_req = V2Template {
            raw: "{opt}".into(),
            segments: vec![V2TemplateSeg::Placeholder {
                path: parse_var_path("opt").unwrap_or(VarPath {
                    root: String::new(),
                    segments: Vec::new(),
                }),
                optional: false,
            }],
        };
        assert_eq!(
            render_template(&missing_req, &frame, &ctx, &mut b),
            Ok(None)
        );
    }

    #[test]
    fn check_scalar_len_rejects_over_4096() {
        assert_eq!(check_scalar_len(&"中".repeat(4096)), Ok(()));
        assert_eq!(
            check_scalar_len(&"中".repeat(4097)),
            Err(ReasonCode::ValueTooLong)
        );
    }
}
