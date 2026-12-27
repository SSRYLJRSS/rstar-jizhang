//! rule-pack-v2 P3 `transform` 原语：17 个有界字面清洗/数组切片操作与 4096 标量长度门（规范 §6.3）。

#![allow(dead_code)]

use crate::v2::budget::{Budget, ReasonCode};
use crate::v2::ir::{
    V2CompiledDefs, V2DefValue, V2OnMissing, V2ReplacePairsRef, V2SliceFallback, V2SplitTake,
    V2StringListRef, V2TransformOp, V2TransformSpec, V2TrimMode,
};
use crate::v2::value::{check_scalar_len, StepAbort, V2Value};

/// §3.5 冻结 ASCII 空白集合：`space`, `tab`, `LF`, `CR`, `VT`, `FF`。
pub(crate) fn trim_ascii(s: &str) -> &str {
    s.trim_matches(|c: char| matches!(c, ' ' | '\t' | '\n' | '\r' | '\x0B' | '\x0C'))
}

/// §3.5 冻结 Unicode 空白集合（恰等价 `char::is_whitespace()`，不含 `U+FEFF`）。
pub(crate) fn trim_unicode(s: &str) -> &str {
    s.trim_matches(char::is_whitespace)
}

/// 按 `V2TrimMode` 清洗字符串首尾空白。
pub(crate) fn apply_trim(s: &str, mode: V2TrimMode) -> &str {
    match mode {
        V2TrimMode::Ascii => trim_ascii(s),
        V2TrimMode::Unicode => trim_unicode(s),
        V2TrimMode::None => s,
    }
}

/// §6.3.1 `normalizeWidth`：`U+FF01..=FF5E` → `0x21..=0x7E`、`U+3000` → `0x20`。
pub(crate) fn normalize_width(s: &str) -> String {
    s.chars()
        .map(|c| match c {
            '\u{FF01}'..='\u{FF5E}' => char::from_u32(c as u32 - 0xFF01 + 0x21).unwrap_or(c),
            '\u{3000}' => ' ',
            _ => c,
        })
        .collect()
}

fn check_len(s: &str) -> Result<(), StepAbort> {
    check_scalar_len(s).map_err(|code| StepAbort::Reason { code, text: None })
}

fn charge_str(s: &str, budget: &mut Budget) -> Result<(), StepAbort> {
    let units = u32::try_from(s.chars().count().max(1)).unwrap_or(u32::MAX);
    budget.charge(units).map_err(StepAbort::Budget)
}

fn resolve_string_list<'a>(
    r: &'a V2StringListRef,
    defs: &'a V2CompiledDefs,
) -> Option<&'a [String]> {
    match r {
        V2StringListRef::Inline(items) => Some(items.as_slice()),
        V2StringListRef::ValueRef(key) => match defs.values.get(key) {
            Some(V2DefValue::StringArray(items)) => Some(items.as_slice()),
            _ => None,
        },
    }
}

fn resolve_replace_pairs(
    r: &V2ReplacePairsRef,
    defs: &V2CompiledDefs,
) -> Option<Vec<(String, String)>> {
    match r {
        V2ReplacePairsRef::Inline(pairs) => Some(pairs.clone()),
        V2ReplacePairsRef::ValueRef(key) => match defs.values.get(key) {
            Some(V2DefValue::StringArray(items)) if items.len() % 2 == 0 => {
                let mut out = Vec::with_capacity(items.len() / 2);
                for chunk in items.chunks_exact(2) {
                    out.push((chunk[0].clone(), chunk[1].clone()));
                }
                Some(out)
            }
            _ => None,
        },
    }
}

fn slice_scalars(s: &str, start: i64, end: Option<i64>) -> String {
    let chars: Vec<char> = s.chars().collect();
    let len = i64::try_from(chars.len()).unwrap_or(i64::MAX);
    let resolve = |idx: i64| -> usize {
        let raw = if idx < 0 {
            len.saturating_add(idx)
        } else {
            idx
        };
        if raw <= 0 {
            0
        } else if raw >= len {
            chars.len()
        } else {
            usize::try_from(raw).unwrap_or(chars.len())
        }
    };
    let s_idx = resolve(start);
    let e_idx = end.map_or(chars.len(), resolve);
    if s_idx >= e_idx {
        return String::new();
    }
    chars[s_idx..e_idx].iter().collect()
}

fn exec_op(
    op: &V2TransformOp,
    cur: V2Value,
    defs: &V2CompiledDefs,
    budget: &mut Budget,
    matched_index: &mut Option<i64>,
) -> Result<V2Value, StepAbort> {
    match op {
        V2TransformOp::Trim => match cur {
            V2Value::Missing => Ok(V2Value::Missing),
            V2Value::String(s) => {
                charge_str(&s, budget)?;
                let out = trim_unicode(&s).to_string();
                check_len(&out)?;
                Ok(V2Value::String(out))
            }
            _ => Err(StepAbort::Reason {
                code: ReasonCode::TransformFailed,
                text: None,
            }),
        },
        V2TransformOp::TrimAscii => match cur {
            V2Value::Missing => Ok(V2Value::Missing),
            V2Value::String(s) => {
                charge_str(&s, budget)?;
                let out = trim_ascii(&s).to_string();
                check_len(&out)?;
                Ok(V2Value::String(out))
            }
            _ => Err(StepAbort::Reason {
                code: ReasonCode::TransformFailed,
                text: None,
            }),
        },
        V2TransformOp::StripPrefix { text, require } => match cur {
            V2Value::Missing => Ok(V2Value::Missing),
            V2Value::String(s) => {
                charge_str(&s, budget)?;
                match s.strip_prefix(text.as_str()) {
                    Some(rest) => {
                        check_len(rest)?;
                        Ok(V2Value::String(rest.to_string()))
                    }
                    None if *require => Err(StepAbort::Reason {
                        code: ReasonCode::TransformFailed,
                        text: None,
                    }),
                    None => {
                        check_len(&s)?;
                        Ok(V2Value::String(s))
                    }
                }
            }
            _ => Err(StepAbort::Reason {
                code: ReasonCode::TransformFailed,
                text: None,
            }),
        },
        V2TransformOp::StripSuffix { text, require } => match cur {
            V2Value::Missing => Ok(V2Value::Missing),
            V2Value::String(s) => {
                charge_str(&s, budget)?;
                match s.strip_suffix(text.as_str()) {
                    Some(rest) => {
                        check_len(rest)?;
                        Ok(V2Value::String(rest.to_string()))
                    }
                    None if *require => Err(StepAbort::Reason {
                        code: ReasonCode::TransformFailed,
                        text: None,
                    }),
                    None => {
                        check_len(&s)?;
                        Ok(V2Value::String(s))
                    }
                }
            }
            _ => Err(StepAbort::Reason {
                code: ReasonCode::TransformFailed,
                text: None,
            }),
        },
        V2TransformOp::RemoveLiteral { text } => match cur {
            V2Value::Missing => Ok(V2Value::Missing),
            V2Value::String(s) => {
                charge_str(&s, budget)?;
                let out = if text.is_empty() {
                    s
                } else {
                    s.replace(text.as_str(), "")
                };
                check_len(&out)?;
                Ok(V2Value::String(out))
            }
            _ => Err(StepAbort::Reason {
                code: ReasonCode::TransformFailed,
                text: None,
            }),
        },
        V2TransformOp::RemoveChars { chars } => match cur {
            V2Value::Missing => Ok(V2Value::Missing),
            V2Value::String(s) => {
                charge_str(&s, budget)?;
                let out: String = s.chars().filter(|c| !chars.contains(*c)).collect();
                check_len(&out)?;
                Ok(V2Value::String(out))
            }
            _ => Err(StepAbort::Reason {
                code: ReasonCode::TransformFailed,
                text: None,
            }),
        },
        V2TransformOp::Replace { pairs } => match cur {
            V2Value::Missing => Ok(V2Value::Missing),
            V2Value::String(mut s) => {
                let Some(resolved) = resolve_replace_pairs(pairs, defs) else {
                    return Err(StepAbort::Reason {
                        code: ReasonCode::TransformFailed,
                        text: None,
                    });
                };
                for (from, to) in resolved {
                    budget.charge(1).map_err(StepAbort::Budget)?;
                    if from.is_empty() {
                        continue;
                    }
                    s = s.replace(&from, &to);
                    check_len(&s)?;
                }
                check_len(&s)?;
                Ok(V2Value::String(s))
            }
            _ => Err(StepAbort::Reason {
                code: ReasonCode::TransformFailed,
                text: None,
            }),
        },
        V2TransformOp::Split { sep, take, trim } => match cur {
            V2Value::Missing => Ok(V2Value::Missing),
            V2Value::String(s) => {
                charge_str(&s, budget)?;
                let parts: Vec<String> = s
                    .split(sep.as_str())
                    .map(|p| apply_trim(p, *trim).to_string())
                    .collect();
                match take {
                    None => {
                        for p in &parts {
                            check_len(p)?;
                        }
                        Ok(V2Value::Array(
                            parts.into_iter().map(V2Value::String).collect(),
                        ))
                    }
                    Some(V2SplitTake::First) => match parts.into_iter().next() {
                        Some(p) => {
                            check_len(&p)?;
                            Ok(V2Value::String(p))
                        }
                        None => Ok(V2Value::Missing),
                    },
                    Some(V2SplitTake::Last) => match parts.into_iter().last() {
                        Some(p) => {
                            check_len(&p)?;
                            Ok(V2Value::String(p))
                        }
                        None => Ok(V2Value::Missing),
                    },
                    Some(V2SplitTake::Index(idx)) => match parts.get(*idx) {
                        Some(p) => {
                            check_len(p)?;
                            Ok(V2Value::String(p.clone()))
                        }
                        None => Ok(V2Value::Missing),
                    },
                }
            }
            _ => Err(StepAbort::Reason {
                code: ReasonCode::TransformFailed,
                text: None,
            }),
        },
        V2TransformOp::Slice { start, end } => match cur {
            V2Value::Missing => Ok(V2Value::Missing),
            V2Value::String(s) => {
                charge_str(&s, budget)?;
                let out = slice_scalars(&s, *start, *end);
                check_len(&out)?;
                Ok(V2Value::String(out))
            }
            _ => Err(StepAbort::Reason {
                code: ReasonCode::TransformFailed,
                text: None,
            }),
        },
        V2TransformOp::SliceFromNode {
            titles,
            min_index,
            fallback,
        } => match cur {
            V2Value::Missing => {
                *matched_index = None;
                Ok(match fallback {
                    V2SliceFallback::Empty => V2Value::Array(Vec::new()),
                    V2SliceFallback::All => V2Value::Missing,
                })
            }
            V2Value::Array(items) => {
                let Some(title_list) = resolve_string_list(titles, defs) else {
                    return Err(StepAbort::Reason {
                        code: ReasonCode::TransformFailed,
                        text: None,
                    });
                };
                for title in title_list {
                    for (idx, item) in items.iter().enumerate().skip(*min_index) {
                        budget.charge(1).map_err(StepAbort::Budget)?;
                        if matches!(item, V2Value::String(s) if s == title) {
                            *matched_index = i64::try_from(idx).ok();
                            return Ok(V2Value::Array(items[idx..].to_vec()));
                        }
                    }
                }
                *matched_index = None;
                Ok(match fallback {
                    V2SliceFallback::All => V2Value::Array(items),
                    V2SliceFallback::Empty => V2Value::Array(Vec::new()),
                })
            }
            _ => Err(StepAbort::Reason {
                code: ReasonCode::TransformFailed,
                text: None,
            }),
        },
        V2TransformOp::AfterAnyKey { keys, strip_colon } => match cur {
            V2Value::Missing => Ok(V2Value::Missing),
            V2Value::String(s) => {
                let Some(key_list) = resolve_string_list(keys, defs) else {
                    return Err(StepAbort::Reason {
                        code: ReasonCode::TransformFailed,
                        text: None,
                    });
                };
                for k in key_list {
                    budget.charge(1).map_err(StepAbort::Budget)?;
                    if let Some(pos) = s.find(k.as_str()) {
                        let rest = &s[pos + k.len()..];
                        let trimmed = if *strip_colon {
                            trim_unicode(
                                rest.trim_start_matches([':', '：', ' ', '\t', '\u{3000}']),
                            )
                        } else {
                            trim_unicode(rest)
                        };
                        check_len(trimmed)?;
                        return Ok(V2Value::String(trimmed.to_string()));
                    }
                }
                Ok(V2Value::Missing)
            }
            _ => Err(StepAbort::Reason {
                code: ReasonCode::TransformFailed,
                text: None,
            }),
        },
        V2TransformOp::TruncateBefore { text } => match cur {
            V2Value::Missing => Ok(V2Value::Missing),
            V2Value::String(s) => {
                charge_str(&s, budget)?;
                let out = match s.find(text.as_str()) {
                    Some(pos) if !text.is_empty() => s[..pos].to_string(),
                    _ => s,
                };
                check_len(&out)?;
                Ok(V2Value::String(out))
            }
            _ => Err(StepAbort::Reason {
                code: ReasonCode::TransformFailed,
                text: None,
            }),
        },
        V2TransformOp::Join { sep } => match cur {
            V2Value::Missing => Ok(V2Value::Missing),
            V2Value::Array(items) => {
                let mut parts = Vec::with_capacity(items.len());
                for item in items {
                    budget.charge(1).map_err(StepAbort::Budget)?;
                    match item {
                        V2Value::String(s) => parts.push(s),
                        V2Value::Missing => {}
                        _ => {
                            return Err(StepAbort::Reason {
                                code: ReasonCode::TransformFailed,
                                text: None,
                            });
                        }
                    }
                }
                let out = parts.join(sep);
                check_len(&out)?;
                Ok(V2Value::String(out))
            }
            _ => Err(StepAbort::Reason {
                code: ReasonCode::TransformFailed,
                text: None,
            }),
        },
        V2TransformOp::NormalizeWidth => match cur {
            V2Value::Missing => Ok(V2Value::Missing),
            V2Value::String(s) => {
                charge_str(&s, budget)?;
                let out = normalize_width(&s);
                check_len(&out)?;
                Ok(V2Value::String(out))
            }
            _ => Err(StepAbort::Reason {
                code: ReasonCode::TransformFailed,
                text: None,
            }),
        },
        V2TransformOp::DropTrailing { suffixes } => match cur {
            V2Value::Missing => Ok(V2Value::Missing),
            V2Value::String(s) => {
                let Some(list) = resolve_string_list(suffixes, defs) else {
                    return Err(StepAbort::Reason {
                        code: ReasonCode::TransformFailed,
                        text: None,
                    });
                };
                for suf in list {
                    budget.charge(1).map_err(StepAbort::Budget)?;
                    if let Some(rest) = s.strip_suffix(suf.as_str()) {
                        check_len(rest)?;
                        return Ok(V2Value::String(rest.to_string()));
                    }
                }
                check_len(&s)?;
                Ok(V2Value::String(s))
            }
            _ => Err(StepAbort::Reason {
                code: ReasonCode::TransformFailed,
                text: None,
            }),
        },
        V2TransformOp::AsciiLower => match cur {
            V2Value::Missing => Ok(V2Value::Missing),
            V2Value::String(s) => {
                charge_str(&s, budget)?;
                let out = s.to_ascii_lowercase();
                check_len(&out)?;
                Ok(V2Value::String(out))
            }
            _ => Err(StepAbort::Reason {
                code: ReasonCode::TransformFailed,
                text: None,
            }),
        },
        V2TransformOp::AsciiUpper => match cur {
            V2Value::Missing => Ok(V2Value::Missing),
            V2Value::String(s) => {
                charge_str(&s, budget)?;
                let out = s.to_ascii_uppercase();
                check_len(&out)?;
                Ok(V2Value::String(out))
            }
            _ => Err(StepAbort::Reason {
                code: ReasonCode::TransformFailed,
                text: None,
            }),
        },
    }
}

/// `transform` 步骤执行结果。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct TransformOutput {
    /// `None` 表示 `onMissing == "keep"`（调用方保留原绑定）。
    pub(crate) value: Option<V2Value>,
    /// 仅当 `ops` 含 `sliceFromNode` 时绑定原始 0-based 起始索引。
    pub(crate) matched_index: Option<i64>,
}

/// 执行 P3 `transform` 步骤（全部 17 个 op + 标量长度门 + `onMissing`/`required`）。
pub(crate) fn exec_transform(
    spec: &V2TransformSpec,
    input: V2Value,
    defs: &V2CompiledDefs,
    budget: &mut Budget,
) -> Result<TransformOutput, StepAbort> {
    let mut cur = match &spec.literal_value {
        Some(lit) => V2Value::String(lit.clone()),
        None => input,
    };
    let mut matched_index: Option<i64> = None;
    for op in &spec.ops {
        cur = exec_op(op, cur, defs, budget, &mut matched_index)?;
    }
    if matches!(cur, V2Value::Missing) {
        let policy = if spec.required {
            V2OnMissing::Reject
        } else {
            spec.on_missing
        };
        return match policy {
            V2OnMissing::Empty => Ok(TransformOutput {
                value: Some(V2Value::Missing),
                matched_index,
            }),
            V2OnMissing::Keep => Ok(TransformOutput {
                value: None,
                matched_index,
            }),
            V2OnMissing::Reject => Err(StepAbort::Reason {
                code: ReasonCode::TransformFailed,
                text: None,
            }),
        };
    }
    Ok(TransformOutput {
        value: Some(cur),
        matched_index,
    })
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
mod tests {
    use super::*;
    use crate::v2::ir::V2SourceSpec;

    fn spec_with(ops: Vec<V2TransformOp>) -> V2TransformSpec {
        V2TransformSpec {
            as_name: "out".into(),
            source: V2SourceSpec::Literal,
            literal_value: None,
            ops,
            matched_index: None,
            on_missing: V2OnMissing::Empty,
            required: false,
        }
    }

    #[test]
    fn all_17_ops_and_value_too_long() {
        let defs = V2CompiledDefs::default();
        let mut b = Budget::new_event();

        let sp = spec_with(vec![
            V2TransformOp::NormalizeWidth,
            V2TransformOp::Trim,
            V2TransformOp::StripPrefix {
                text: "PRE:".into(),
                require: true,
            },
            V2TransformOp::StripSuffix {
                text: ":SUF".into(),
                require: false,
            },
            V2TransformOp::RemoveLiteral { text: "XX".into() },
            V2TransformOp::RemoveChars { chars: "-".into() },
            V2TransformOp::Replace {
                pairs: V2ReplacePairsRef::Inline(vec![("foo".into(), "bar".into())]),
            },
            V2TransformOp::TruncateBefore { text: "#".into() },
            V2TransformOp::DropTrailing {
                suffixes: V2StringListRef::Inline(vec!["!".into()]),
            },
            V2TransformOp::AsciiLower,
            V2TransformOp::AsciiUpper,
            V2TransformOp::TrimAscii,
            V2TransformOp::Slice {
                start: 0,
                end: Some(-1),
            },
        ]);
        let input = V2Value::String("\u{3000}ＰＲＥ：XXfoo-AB#!：ＳＵＦ\u{3000}".into());
        let out = exec_transform(&sp, input, &defs, &mut b).unwrap();
        assert_eq!(out.value, Some(V2Value::String("BARA".into())));

        // split + join
        let split_join = spec_with(vec![
            V2TransformOp::Split {
                sep: ",".into(),
                take: None,
                trim: V2TrimMode::Ascii,
            },
            V2TransformOp::Join { sep: "|".into() },
        ]);
        let sj = exec_transform(
            &split_join,
            V2Value::String(" a , b , c ".into()),
            &defs,
            &mut b,
        )
        .unwrap();
        assert_eq!(sj.value, Some(V2Value::String("a|b|c".into())));

        // split take Index / Last
        let split_idx = spec_with(vec![V2TransformOp::Split {
            sep: ",".into(),
            take: Some(V2SplitTake::Index(1)),
            trim: V2TrimMode::Unicode,
        }]);
        assert_eq!(
            exec_transform(&split_idx, V2Value::String("a, 中 ".into()), &defs, &mut b)
                .unwrap()
                .value,
            Some(V2Value::String("中".into()))
        );

        // afterAnyKey
        let after = spec_with(vec![V2TransformOp::AfterAnyKey {
            keys: V2StringListRef::Inline(vec!["实付".into(), "金额".into()]),
            strip_colon: true,
        }]);
        assert_eq!(
            exec_transform(
                &after,
                V2Value::String("订单实付：¥12.34".into()),
                &defs,
                &mut b
            )
            .unwrap()
            .value,
            Some(V2Value::String("¥12.34".into()))
        );

        // sliceFromNode matchedIndex
        let slice_arr = spec_with(vec![V2TransformOp::SliceFromNode {
            titles: V2StringListRef::Inline(vec!["账单详情".into()]),
            min_index: 1,
            fallback: V2SliceFallback::All,
        }]);
        let arr_in = V2Value::Array(vec![
            V2Value::String("账单详情".into()),
            V2Value::String("忽略".into()),
            V2Value::String("账单详情".into()),
            V2Value::String("¥9.99".into()),
        ]);
        let sr = exec_transform(&slice_arr, arr_in, &defs, &mut b).unwrap();
        assert_eq!(sr.matched_index, Some(2));
        assert_eq!(
            sr.value,
            Some(V2Value::Array(vec![
                V2Value::String("账单详情".into()),
                V2Value::String("¥9.99".into()),
            ]))
        );

        // 4096 标量长度门：不截断，直接 value_too_long
        let too_long = spec_with(vec![V2TransformOp::Trim]);
        let err = exec_transform(&too_long, V2Value::String("中".repeat(4097)), &defs, &mut b)
            .unwrap_err();
        assert_eq!(
            err,
            StepAbort::Reason {
                code: ReasonCode::ValueTooLong,
                text: None
            }
        );

        // B8：trim_unicode 不裁剪 U+FEFF（仅冻结集合 / char::is_whitespace()）
        assert_eq!(trim_unicode("\u{FEFF}abc\u{3000}"), "\u{FEFF}abc");
        assert_eq!(trim_unicode("\u{00A0}x\u{2009}"), "x");

        // N2：sliceFromNode 输入 Missing 且 fallback: empty -> []；all -> Missing
        let slice_empty = spec_with(vec![V2TransformOp::SliceFromNode {
            titles: V2StringListRef::Inline(vec!["账单详情".into()]),
            min_index: 1,
            fallback: V2SliceFallback::Empty,
        }]);
        assert_eq!(
            exec_transform(&slice_empty, V2Value::Missing, &defs, &mut b)
                .unwrap()
                .value,
            Some(V2Value::Array(Vec::new()))
        );
        let slice_all = spec_with(vec![V2TransformOp::SliceFromNode {
            titles: V2StringListRef::Inline(vec!["账单详情".into()]),
            min_index: 1,
            fallback: V2SliceFallback::All,
        }]);
        assert_eq!(
            exec_transform(&slice_all, V2Value::Missing, &defs, &mut b)
                .unwrap()
                .value,
            Some(V2Value::Missing)
        );

        // require:true 未命中 -> transform_failed
        let req_fail = spec_with(vec![V2TransformOp::StripPrefix {
            text: "NOPE".into(),
            require: true,
        }]);
        assert_eq!(
            exec_transform(&req_fail, V2Value::String("abc".into()), &defs, &mut b).unwrap_err(),
            StepAbort::Reason {
                code: ReasonCode::TransformFailed,
                text: None
            }
        );
    }
}
