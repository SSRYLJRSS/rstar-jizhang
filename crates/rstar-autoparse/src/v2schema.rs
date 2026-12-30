//! 规则包 v2（`schema: 2`、`minEngine: 2`）静态 Schema 常量、类型表示与校验辅助。
//!
//! 规范唯一事实源：`docs/rules/v2/rule-pack-v2.md`（冻结）。
//! 本模块零 IO、零 regex、零浮点；仅承载固定字段顺序表、`ISO_4217_ACTIVE`、`CANONICAL_APPS`
//! 与 P1 全 App 包名护栏、模板文法与变量路径解析等静态基础设施。

use crate::catalog::{self, RuleMode};
use crate::rule_common::RuleError;
use crate::v1json::JsonValue;

/// v2 引擎版本号。
pub const ENGINE_V2: u32 = 2;
/// `defs` 单类最大条目数。
pub const MAX_DEFS_PER_CATEGORY: usize = 200;
/// `defs` 四类合计最大条目数。
pub const MAX_DEFS_TOTAL: usize = 400;
/// `defs.tables` 单表最大条目数。
pub const MAX_TABLE_ENTRIES: usize = 256;
/// `defs.tables` 键/值最大 Unicode 标量数。
pub const MAX_TABLE_SCALARS: usize = 128;
/// `defs` DAG 最大深度（不含环）。
pub const MAX_DEFS_DAG_DEPTH: usize = 8;
/// 单条规则展开后的最大步骤数（含 `branch` 展开）。
pub const MAX_STEPS_PER_RULE: usize = 192;
/// `branch` 最大嵌套深度。
pub const MAX_BRANCH_DEPTH: usize = 4;
/// 单条规则最大 `branch` 节点数。
pub const MAX_BRANCH_NODES: usize = 16;
/// 单条规则最大选择器数（`when` 内选择器 + `select` 步）。
pub const MAX_SELECTORS_PER_RULE: usize = 64;
/// `transform` 单步最大操作数。
pub const MAX_TRANSFORM_OPS: usize = 16;
/// `transform.replace` 最大替换对数。
pub const MAX_REPLACE_PAIRS: usize = 32;
/// 单条规则最大 `validate.checks` 总数。
pub const MAX_VALIDATE_CHECKS: usize = 32;
/// `when` 组合数组最大长度。
pub const MAX_WHEN_ARRAY_LEN: usize = 32;
/// `when` 组合最大嵌套深度。
pub const MAX_WHEN_DEPTH: usize = 4;
/// `select.occurrence` 最大值。
pub const MAX_SELECT_OCCURRENCE: i64 = 64;
/// `select.require` `exact:<N>` 最大值。
pub const MAX_SELECT_EXACT: i64 = 256;
/// `select.anchor.at` 最大索引。
pub const MAX_ANCHOR_AT: i64 = 1023;
/// `direction` `skipLabels`/`skipNodes` 最大项数。
pub const MAX_DIRECTION_SKIP_ITEMS: usize = 64;
/// `standaloneAmount` `excludePairs` 最大项数（ADR-0103）。
pub const MAX_STANDALONE_EXCLUDE_PAIRS: usize = 64;
/// `standaloneAmount` `contextAnchors` 最大项数（ADR-0103）。
pub const MAX_STANDALONE_CONTEXT_ANCHORS: usize = 256;
/// `standaloneAmount` `contextAnchors` 单条最大 Unicode 标量数（ADR-0103）。
pub const MAX_STANDALONE_ANCHOR_SCALARS: usize = 128;
/// `emit` 与 `defs.templates` 模板最大 Unicode 标量数。
pub const MAX_TEMPLATE_SCALARS: usize = 512;
/// `defs.values` 数组最大长度。
pub const MAX_DEF_VALUE_ARRAY_LEN: usize = 256;
/// `map.byHour` 最大条数。
pub const MAX_BY_HOUR_ENTRIES: usize = 24;
/// `packageNames` 单包去重后最大条数。
pub const MAX_UNIQUE_PKGS_PER_PACK: usize = 100;
/// `extract.ocrContinuation.maxLines` 最大行数。
pub const MAX_CONTINUATION_LINES: i64 = 8;

/// 官方保留包 id（仅该包可使用 `emit.sourcePolicy` 红包策略）。
pub const OFFICIAL_PACK_ID: &str = "rstar.official";

// ---------------------------------------------------------------------------
// 全对象白名单与固定字段顺序表（规范 §3.1、§3.6）
// ---------------------------------------------------------------------------

pub const V2_TOP_KEYS: &[&str] = &[
    "schema",
    "id",
    "name",
    "version",
    "minEngine",
    "defs",
    "apps",
    "updateUrl",
    "checkUpdateUrl",
    "author",
    "supportUri",
];
pub const V2_DEFS_KEYS: &[&str] = &["tables", "values", "selectors", "templates"];
pub const V2_TABLE_KEYS: &[&str] = &["match", "asciiCaseInsensitive", "entries", "fallback"];
pub const V2_SELECTOR_KEYS: &[&str] = &[
    "source",
    "where",
    "anchor",
    "offset",
    "afterIndex",
    "afterIndexMissing",
    "take",
    "occurrence",
    "require",
    "sort",
    "onMissing",
];
pub const V2_APP_KEYS: &[&str] = &["packageNames", "scenes", "rules", "name"];
pub const V2_SCENE_KEYS: &[&str] = &["id", "name", "nameEn", "aliases"];
pub const V2_RULE_KEYS: &[&str] = &[
    "id", "name", "mode", "scene", "version", "when", "steps", "emit", "examples",
];
pub const V2_VERSION_KEYS: &[&str] = &["names", "codes", "excludeCodes"];
pub const V2_NAMES_KEYS: &[&str] = &["prefix", "any"];
pub const V2_CODES_KEYS: &[&str] = &["min", "max", "any"];
pub const V2_EXAMPLE_KEYS: &[&str] = &["name", "texts"];

pub const V2_WHEN_V1_KEYS: &[&str] = &[
    "activityIds",
    "excludeActivityIds",
    "all",
    "any",
    "none",
    "pageKind",
];
pub const V2_WHEN_COMBINATOR_KEYS: &[&str] = &["all", "any", "none", "not"];
pub const V2_WHEN_ATOMIC_KEYS: &[&str] = &[
    "source",
    "op",
    "text",
    "asciiCaseInsensitive",
    "guard",
    "values",
    "where",
    "cmp",
    "value",
    "cond",
    "index",
    "left",
    "right",
];
pub const V2_PAIR_KEYS: &[&str] = &["label", "value"];

pub const V2_SELECT_STEP_KEYS: &[&str] = &[
    "op",
    "as",
    "source",
    "where",
    "anchor",
    "offset",
    "afterIndex",
    "afterIndexMissing",
    "matchedIndex",
    "take",
    "occurrence",
    "require",
    "sort",
    "onMissing",
    "required",
];
pub const V2_ANCHOR_LABEL_KEYS: &[&str] = &["label", "dir", "offset"];
pub const V2_ANCHOR_INDEX_KEYS: &[&str] = &["at"];
pub const V2_ANCHOR_OCR_KEYS: &[&str] = &["ocr", "ref", "terminal"];
pub const V2_TRANSFORM_STEP_KEYS: &[&str] = &[
    "op",
    "as",
    "source",
    "value",
    "ops",
    "matchedIndex",
    "onMissing",
    "required",
];
pub const V2_EXTRACT_STEP_KEYS: &[&str] = &[
    "op",
    "as",
    "source",
    "kind",
    "params",
    "onMultiple",
    "onMissing",
    "required",
];
pub const V2_MAP_STEP_KEYS: &[&str] = &[
    "op",
    "as",
    "source",
    "value",
    "table",
    "byHour",
    "byHourMode",
    "trim",
    "onMissing",
    "required",
];
pub const V2_BY_HOUR_KEYS: &[&str] = &["from", "to", "value"];
pub const V2_DIRECTION_STEP_KEYS: &[&str] = &[
    "op",
    "as",
    "strategy",
    "target",
    "source",
    "tokens",
    "skipLabels",
    "skipValuesOfLabels",
    "skipNodes",
    "conflict",
    "onMissing",
    "default",
];
pub const V2_DIRECTION_TOKENS_KEYS: &[&str] = &["expense", "income", "transfer"];
pub const V2_TIME_STEP_KEYS: &[&str] = &[
    "op",
    "as",
    "source",
    "kind",
    "labels",
    "fallback",
    "stale",
    "onMissing",
    "required",
];
pub const V2_TIME_STALE_KEYS: &[&str] = &["maxAgeMs", "onStale", "onlyIfTimePresent"];
pub const V2_OCR_STEP_KEYS: &[&str] = &[
    "op", "as", "action", "template", "lines", "pairs", "ref", "terminal",
];
pub const V2_OCR_PAIR_KEYS: &[&str] = &["field", "labelLine", "valueLines"];
/// `extract.params`（`standaloneAmount`）允许键与固定顺序（ADR-0103）。
pub const V2_STANDALONE_AMOUNT_PARAM_KEYS: &[&str] = &["excludePairs", "contextAnchors"];
/// `in`/`notIn` `values` 对象允许键（互斥单键，ADR-0103）。
pub const V2_IN_VALUES_OBJECT_KEYS: &[&str] = &["valueRef", "source"];
pub const V2_VALIDATE_STEP_KEYS: &[&str] = &["op", "checks", "onFail", "reason"];
pub const V2_STEP_ALL_KEYS: &[&str] = &[
    "op",
    "as",
    "source",
    "where",
    "anchor",
    "offset",
    "afterIndex",
    "afterIndexMissing",
    "matchedIndex",
    "take",
    "occurrence",
    "require",
    "sort",
    "onMissing",
    "required",
    "value",
    "ops",
    "kind",
    "params",
    "onMultiple",
    "table",
    "byHour",
    "byHourMode",
    "trim",
    "strategy",
    "target",
    "tokens",
    "skipLabels",
    "skipValuesOfLabels",
    "skipNodes",
    "conflict",
    "default",
    "labels",
    "fallback",
    "stale",
    "action",
    "template",
    "lines",
    "pairs",
    "ref",
    "terminal",
    "checks",
    "onFail",
    "reason",
    "when",
    "then",
    "else",
    "emit",
];
pub const V2_VALIDATE_CHECK_ALL_KEYS: &[&str] = &[
    "kind",
    "ref",
    "left",
    "right",
    "field",
    "requireNonEmpty",
    "value",
    "cond",
    "values",
];
pub const V2_TRANSFORM_OP_ALL_KEYS: &[&str] = &[
    "op",
    "text",
    "require",
    "chars",
    "pairs",
    "sep",
    "take",
    "trim",
    "start",
    "end",
    "titles",
    "minIndex",
    "fallback",
    "keys",
    "stripColon",
    "suffixes",
];
pub const V2_BRANCH_STEP_KEYS: &[&str] = &["op", "when", "then", "else"];
pub const V2_EMIT_STEP_KEYS: &[&str] = &["op", "emit"];
pub const V2_EMIT_KEYS: &[&str] = &[
    "type",
    "amount",
    "currency",
    "time",
    "timeFallback",
    "merchant",
    "note",
    "accountFrom",
    "accountTo",
    "orderId",
    "categoryHint",
    "pageKind",
    "sourcePolicy",
    "empty",
    "fallbacks",
];
pub const V2_FALLBACKS_KEYS: &[&str] = &[
    "merchant",
    "note",
    "accountFrom",
    "accountTo",
    "orderId",
    "categoryHint",
];

pub const V2_REF_KEYS_VALUE: &[&str] = &["valueRef"];
pub const V2_REF_KEYS_TEMPLATE: &[&str] = &["templateRef"];
pub const V2_REF_KEYS_DEF: &[&str] = &["def"];
pub const V2_REF_KEYS_KIND: &[&str] = &["kind"];
pub const V2_REF_KEYS_EQUAL_REF: &[&str] = &["ref"];

pub const V2_RESERVED_CATEGORY_TABLES: &[&str] = &[
    "categoryTransfer",
    "categoryBorrow",
    "categoryIncome",
    "categoryExpense",
];

/// 冻结 `ISO_4217_ACTIVE`（163 项，与规范 §8.1 逐字一致）。
pub const ISO_4217_ACTIVE: &[&str] = &[
    "AED", "AFN", "ALL", "AMD", "ANG", "AOA", "ARS", "AUD", "AWG", "AZN", "BAM", "BBD", "BDT",
    "BGN", "BHD", "BIF", "BMD", "BND", "BOB", "BOV", "BRL", "BSD", "BTN", "BWP", "BYN", "BZD",
    "CAD", "CDF", "CHE", "CHF", "CHW", "CLP", "CNY", "COP", "COU", "CRC", "CUP", "CVE", "CZK",
    "DJF", "DKK", "DOP", "DZD", "EGP", "ERN", "ETB", "EUR", "FJD", "FKP", "GBP", "GEL", "GHS",
    "GIP", "GMD", "GNF", "GTQ", "GYD", "HKD", "HNL", "HTG", "HUF", "IDR", "ILS", "INR", "IQD",
    "IRR", "ISK", "JMD", "JOD", "JPY", "KES", "KGS", "KHR", "KMF", "KPW", "KRW", "KWD", "KYD",
    "KZT", "LAK", "LBP", "LKR", "LRD", "LSL", "LYD", "MAD", "MDL", "MGA", "MKD", "MMK", "MNT",
    "MOP", "MRU", "MUR", "MVR", "MWK", "MXN", "MXV", "MYR", "MZN", "NAD", "NGN", "NIO", "NOK",
    "NPR", "NZD", "OMR", "PAB", "PEN", "PGK", "PHP", "PKR", "PLN", "PYG", "QAR", "RON", "RSD",
    "RUB", "RWF", "SAR", "SBD", "SCR", "SDG", "SEK", "SGD", "SHP", "SLE", "SOS", "SRD", "SSP",
    "STN", "SVC", "SYP", "SZL", "THB", "TJS", "TMT", "TND", "TOP", "TRY", "TTD", "TWD", "TZS",
    "UAH", "UGX", "USD", "USN", "UYU", "UZS", "VED", "VES", "VND", "VUV", "WST", "XAF", "XCD",
    "XCG", "XOF", "XPF", "YER", "ZAR", "ZMW", "ZWG",
];

// ---------------------------------------------------------------------------
// 编译期类型系统（规范 §4.1）
// ---------------------------------------------------------------------------

/// 固定内置记录形状（规范 §4.1）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RecordKind {
    OcrLine,
    OrderedLines,
    OcrSignedAmount,
    GroupTotal,
    TimeValue,
    UnionpayState,
    PddSplitPay,
}

/// 静态基础值类型（不含 `missing` 外层标志）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum BaseType {
    String,
    Int,
    AmountCents,
    Bool,
    Array(Box<BaseType>),
    Record(RecordKind),
}

/// 带可选 `missing` 的编译期类型。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct V2Type {
    /// 基础值类型。
    pub base: BaseType,
    /// 运行期是否可能为 `missing`。
    pub nullable: bool,
}

impl V2Type {
    pub fn non_null(base: BaseType) -> Self {
        Self {
            base,
            nullable: false,
        }
    }

    pub fn nullable(base: BaseType) -> Self {
        Self {
            base,
            nullable: true,
        }
    }

    pub fn is_array(&self) -> bool {
        matches!(self.base, BaseType::Array(_))
    }

    pub fn elem_type(&self) -> Option<&BaseType> {
        match &self.base {
            BaseType::Array(inner) => Some(inner.as_ref()),
            _ => None,
        }
    }

    pub fn can_interpolate(&self) -> bool {
        matches!(
            self.base,
            BaseType::String | BaseType::Int | BaseType::AmountCents
        )
    }
}

/// 解析内置记录字段类型（规范 §4.1）。
pub fn record_field_type(kind: RecordKind, field: &str) -> Option<V2Type> {
    match (kind, field) {
        (RecordKind::OcrLine, "text") => Some(V2Type::non_null(BaseType::String)),
        (RecordKind::OcrLine, "left" | "top" | "right" | "bottom" | "confPermille") => {
            Some(V2Type::non_null(BaseType::Int))
        }
        (RecordKind::OrderedLines, "lines") => Some(V2Type::non_null(BaseType::Array(Box::new(
            BaseType::Record(RecordKind::OcrLine),
        )))),
        (RecordKind::OrderedLines, "rows") => Some(V2Type::non_null(BaseType::Array(Box::new(
            BaseType::Array(Box::new(BaseType::Int)),
        )))),
        (RecordKind::OrderedLines, "order" | "rowOf") => {
            Some(V2Type::non_null(BaseType::Array(Box::new(BaseType::Int))))
        }
        (RecordKind::OcrSignedAmount, "cents") => Some(V2Type::non_null(BaseType::AmountCents)),
        (RecordKind::OcrSignedAmount, "sign") => Some(V2Type::non_null(BaseType::String)),
        (RecordKind::GroupTotal, "count") => Some(V2Type::non_null(BaseType::Int)),
        (RecordKind::GroupTotal, "amountCents") => Some(V2Type::non_null(BaseType::AmountCents)),
        (RecordKind::TimeValue, "epochMs" | "hour") => Some(V2Type::non_null(BaseType::Int)),
        (RecordKind::UnionpayState, "kind") => Some(V2Type::non_null(BaseType::String)),
        (RecordKind::UnionpayState, "account" | "account2" | "remark" | "shop") => {
            Some(V2Type::nullable(BaseType::String))
        }
        (RecordKind::UnionpayState, "amount") => Some(V2Type::nullable(BaseType::AmountCents)),
        (RecordKind::UnionpayState, "found") => Some(V2Type::non_null(BaseType::Bool)),
        (RecordKind::PddSplitPay, "multi") => Some(V2Type::non_null(BaseType::Bool)),
        (RecordKind::PddSplitPay, "account") => Some(V2Type::nullable(BaseType::String)),
        _ => None,
    }
}

// ---------------------------------------------------------------------------
// 字符/标识符/路径/模板辅助
// ---------------------------------------------------------------------------

pub fn is_ascii_ws(c: char) -> bool {
    matches!(
        c,
        '\u{0009}' | '\u{000A}' | '\u{000B}' | '\u{000C}' | '\u{000D}' | '\u{0020}'
    )
}

pub fn ascii_trim(s: &str) -> &str {
    s.trim_matches(is_ascii_ws)
}

pub fn is_forbidden_control(c: char) -> bool {
    let code = c as u32;
    code <= 0x1F || (0x7F..=0x9F).contains(&code)
}

pub fn join_path(prefix: &str, key: &str) -> String {
    if prefix.is_empty() {
        key.to_string()
    } else {
        format!("{prefix}.{key}")
    }
}

pub fn err_at(
    code: &'static str,
    field: impl Into<String>,
    detail: impl Into<String>,
) -> RuleError {
    RuleError::at(code, field, detail)
}

pub fn check_no_controls(value: &JsonValue, path: &str) -> Result<(), RuleError> {
    match value {
        JsonValue::String(s) => {
            if s.chars().any(is_forbidden_control) {
                return Err(err_at(
                    "invalid_json",
                    path,
                    "string contains control character",
                ));
            }
            Ok(())
        }
        JsonValue::Array(items) => {
            for (i, item) in items.iter().enumerate() {
                check_no_controls(item, &format!("{path}[{i}]"))?;
            }
            Ok(())
        }
        JsonValue::Object(entries) => {
            for (key, child) in entries {
                if key.chars().any(is_forbidden_control) {
                    return Err(err_at(
                        "invalid_json",
                        path,
                        "object key contains control character",
                    ));
                }
                check_no_controls(child, &join_path(path, key))?;
            }
            Ok(())
        }
        _ => Ok(()),
    }
}

pub fn check_unknown_keys(
    entries: &[(String, JsonValue)],
    allowed: &[&str],
    prefix: &str,
) -> Result<(), RuleError> {
    for (key, _) in entries {
        if !allowed.contains(&key.as_str()) {
            return Err(err_at(
                "unsupported_rule_feature",
                join_path(prefix, key),
                "unknown field",
            ));
        }
    }
    Ok(())
}

pub fn require_object<'a>(
    value: &'a JsonValue,
    field: &str,
    detail: &str,
) -> Result<&'a [(String, JsonValue)], RuleError> {
    value
        .as_object()
        .ok_or_else(|| err_at("invalid_json", field, detail))
}

pub fn check_trimmed_string(
    value: &JsonValue,
    field: &str,
    max_chars: usize,
) -> Result<String, RuleError> {
    let Some(raw) = value.as_str() else {
        return Err(err_at("invalid_json", field, "expected string"));
    };
    if raw.chars().any(is_forbidden_control) {
        return Err(err_at(
            "invalid_json",
            field,
            "string contains control character",
        ));
    }
    let trimmed = ascii_trim(raw);
    let len = trimmed.chars().count();
    if len == 0 || len > max_chars {
        return Err(err_at(
            "invalid_json",
            field,
            "trimmed string length out of range",
        ));
    }
    Ok(trimmed.to_string())
}

pub fn optional_trimmed(
    value: Option<&JsonValue>,
    field: &str,
    max_chars: usize,
) -> Result<Option<String>, RuleError> {
    match value {
        None => Ok(None),
        Some(v) => check_trimmed_string(v, field, max_chars).map(Some),
    }
}

pub fn check_original_string(
    value: &JsonValue,
    field: &str,
    min_chars: usize,
    max_chars: usize,
) -> Result<String, RuleError> {
    let Some(raw) = value.as_str() else {
        return Err(err_at("invalid_json", field, "expected string"));
    };
    if raw.chars().any(is_forbidden_control) {
        return Err(err_at(
            "invalid_json",
            field,
            "string contains control character",
        ));
    }
    let len = raw.chars().count();
    if len < min_chars || len > max_chars {
        return Err(err_at("invalid_json", field, "string length out of range"));
    }
    Ok(raw.to_string())
}

pub fn check_url_string(value: &JsonValue, field: &str) -> Result<String, RuleError> {
    let Some(raw) = value.as_str() else {
        return Err(err_at("invalid_json", field, "expected string"));
    };
    let len = raw.chars().count();
    if len == 0 || len > 2048 {
        return Err(err_at("invalid_json", field, "url length out of range"));
    }
    if raw.chars().any(is_forbidden_control) {
        return Err(err_at(
            "invalid_json",
            field,
            "string contains control character",
        ));
    }
    if raw.chars().next().is_some_and(is_ascii_ws)
        || raw.chars().next_back().is_some_and(is_ascii_ws)
    {
        return Err(err_at(
            "invalid_json",
            field,
            "url outer whitespace not allowed",
        ));
    }
    Ok(raw.to_string())
}

pub fn require_i64(value: &JsonValue, field: &str) -> Result<i64, RuleError> {
    value
        .as_i64()
        .ok_or_else(|| err_at("invalid_json", field, "expected integer"))
}

pub fn require_nonneg_i64(value: &JsonValue, field: &str) -> Result<i64, RuleError> {
    let n = require_i64(value, field)?;
    if n < 0 {
        return Err(err_at(
            "invalid_json",
            field,
            "expected non-negative integer",
        ));
    }
    Ok(n)
}

pub fn require_bool(value: &JsonValue, field: &str) -> Result<bool, RuleError> {
    value
        .as_bool()
        .ok_or_else(|| err_at("invalid_json", field, "expected boolean"))
}

pub fn valid_pack_id(id: &str) -> bool {
    if id.is_empty() || id.len() > 64 {
        return false;
    }
    let bytes = id.as_bytes();
    bytes[0].is_ascii_alphanumeric()
        && bytes
            .iter()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
}

pub fn valid_rule_id(id: &str) -> bool {
    if id.is_empty() || id.len() > 128 {
        return false;
    }
    let bytes = id.as_bytes();
    bytes[0].is_ascii_alphanumeric()
        && bytes
            .iter()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
}

/// 标识符正则 `^[a-z][A-Za-z0-9_]{0,63}$`（用于 `as`、`matchedIndex`、`defs` 键名与模板根）。
pub fn valid_ident(s: &str) -> bool {
    if s.is_empty() || s.len() > 64 {
        return false;
    }
    let bytes = s.as_bytes();
    bytes[0].is_ascii_lowercase()
        && bytes
            .iter()
            .all(|b| b.is_ascii_alphanumeric() || *b == b'_')
}

/// 变量名校验：合法标识符且不能为保留字。
pub fn valid_var_name(s: &str) -> bool {
    valid_ident(s) && !matches!(s, "now" | "true" | "false" | "null")
}

/// 是否为 `CANONICAL_APPS` 中的某个包名或前缀 spec。
pub fn is_canonical_pkg_spec(spec: &str) -> bool {
    catalog::CANONICAL_APPS
        .iter()
        .any(|app| app.packages.iter().any(|p| p.pattern() == spec))
}

/// 静态护栏（全模式共用）：合法包名 spec、可判定且不吞并 canonical。
pub fn is_allowed_v2_pkg_spec(spec: &str) -> bool {
    if !catalog::is_valid_pkg_spec(spec) || !spec.contains('.') {
        return false;
    }
    if spec.ends_with('.') {
        let body = spec.strip_suffix('.').unwrap_or(spec);
        if body.split('.').filter(|part| !part.is_empty()).count() < 2 {
            return false;
        }
    }
    let own_pkg = "com.cxincx.rstar";
    if catalog::package_specs_overlap(spec, own_pkg) || spec.starts_with("com.cxincx.rstar.") {
        return false;
    }
    let lower = spec.to_ascii_lowercase();
    if lower.contains("systemui") || lower.contains("inputmethod") {
        return false;
    }
    if spec.ends_with('.') && "com.android.systemui".starts_with(spec) {
        return false;
    }
    if !is_canonical_pkg_spec(spec)
        && spec.ends_with('.')
        && catalog::CANONICAL_APPS.iter().any(|app| {
            app.packages
                .iter()
                .any(|p| catalog::package_spec_contains(spec, p.pattern()))
        })
    {
        return false;
    }
    true
}

/// 静态护栏（按模式）：`notice`/`ocr` 非 canonical 仅允许精确包名；`a11y` 允许 2+ 段前缀。
pub fn is_allowed_v2_pkg_spec_for_mode(spec: &str, mode: RuleMode) -> bool {
    if !is_allowed_v2_pkg_spec(spec) {
        return false;
    }
    match mode {
        RuleMode::A11y => true,
        RuleMode::Notice | RuleMode::Ocr => !(spec.ends_with('.') && !is_canonical_pkg_spec(spec)),
    }
}

/// `ISO_4217_ACTIVE` 校验。
pub fn is_iso_4217_active(code: &str) -> bool {
    ISO_4217_ACTIVE.contains(&code)
}

/// `select.require` 枚举校验：`one` / `some` / `exact:<N>`（`0 <= N <= 256`，无前导零）。
pub fn is_valid_select_require(s: &str) -> bool {
    if matches!(s, "one" | "some") {
        return true;
    }
    let Some(num_str) = s.strip_prefix("exact:") else {
        return false;
    };
    if num_str.is_empty() || !num_str.bytes().all(|b| b.is_ascii_digit()) {
        return false;
    }
    if num_str.len() > 1 && num_str.starts_with('0') {
        return false;
    }
    matches!(num_str.parse::<i64>(), Ok(n) if (0..=MAX_SELECT_EXACT).contains(&n))
}

/// 解析后的变量路径段（规范 §4.4）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PathSeg {
    Field(String),
    Index(usize),
}

/// 解析后的变量路径。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VarPath {
    pub root: String,
    pub segments: Vec<PathSeg>,
}

/// 按规范 §4.4 解析变量路径：`ident ( "." ident | "[" index "]" )*`，`index` ∈ `0..=255` 无前导零。
pub fn parse_var_path(raw: &str) -> Option<VarPath> {
    let bytes = raw.as_bytes();
    if bytes.is_empty() {
        return None;
    }
    let mut i = 0usize;
    if !bytes[i].is_ascii_lowercase() {
        return None;
    }
    let root_start = i;
    i += 1;
    while i < bytes.len() && (bytes[i].is_ascii_alphanumeric() || bytes[i] == b'_') {
        i += 1;
    }
    let root = &raw[root_start..i];
    if root.len() > 64 {
        return None;
    }
    let mut segments = Vec::new();
    while i < bytes.len() {
        match bytes[i] {
            b'.' => {
                i += 1;
                if i >= bytes.len() || !bytes[i].is_ascii_lowercase() {
                    return None;
                }
                let start = i;
                i += 1;
                while i < bytes.len() && (bytes[i].is_ascii_alphanumeric() || bytes[i] == b'_') {
                    i += 1;
                }
                let field = &raw[start..i];
                if field.len() > 64 {
                    return None;
                }
                segments.push(PathSeg::Field(field.to_string()));
            }
            b'[' => {
                i += 1;
                let start = i;
                while i < bytes.len() && bytes[i].is_ascii_digit() {
                    i += 1;
                }
                if i == start || i >= bytes.len() || bytes[i] != b']' {
                    return None;
                }
                let idx_str = &raw[start..i];
                if idx_str.len() > 1 && idx_str.starts_with('0') {
                    return None;
                }
                let Ok(idx) = idx_str.parse::<usize>() else {
                    return None;
                };
                if idx > 255 {
                    return None;
                }
                i += 1; // skip ']'
                segments.push(PathSeg::Index(idx));
            }
            _ => return None,
        }
    }
    Some(VarPath {
        root: root.to_string(),
        segments,
    })
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used, clippy::expect_used)]

    use super::*;
    use crate::v1json::{self, JsonValue};

    fn bool_field(case: &JsonValue, key: &str) -> bool {
        case.get(key).and_then(JsonValue::as_bool).unwrap()
    }

    #[test]
    fn p1_package_spec_shared_vectors() {
        let raw = include_str!("../../../docs/rules/v2/test-vectors/p1-package-spec-cases.json");
        let doc = v1json::parse_raw(raw.as_bytes(), 64 * 1024).unwrap();
        let cases = doc.get("cases").and_then(JsonValue::as_array).unwrap();
        assert_eq!(cases.len(), 18);
        for case in cases {
            let id = case.get("id").and_then(JsonValue::as_str).unwrap();
            let spec = case.get("spec").and_then(JsonValue::as_str).unwrap();
            assert_eq!(
                is_allowed_v2_pkg_spec(spec),
                bool_field(case, "base"),
                "{id}"
            );
            assert_eq!(
                is_allowed_v2_pkg_spec_for_mode(spec, RuleMode::A11y),
                bool_field(case, "a11y"),
                "{id}"
            );
            assert_eq!(
                is_allowed_v2_pkg_spec_for_mode(spec, RuleMode::Notice),
                bool_field(case, "notice"),
                "{id}"
            );
            assert_eq!(
                is_allowed_v2_pkg_spec_for_mode(spec, RuleMode::Ocr),
                bool_field(case, "ocr"),
                "{id}"
            );
        }
    }
}

/// 模板解析段。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TemplatePlaceholder {
    pub path: VarPath,
    pub optional: bool,
}

/// 严格按规范 §4.4 EBNF 解析模板，返回全部占位符及是否为单一占位符（无任何字面量文本）。
pub fn parse_template(
    raw: &str,
    field: &str,
) -> Result<(Vec<TemplatePlaceholder>, bool), RuleError> {
    if raw.chars().any(is_forbidden_control) {
        return Err(err_at(
            "invalid_json",
            field,
            "string contains control character",
        ));
    }
    let len = raw.chars().count();
    if len == 0 || len > MAX_TEMPLATE_SCALARS {
        return Err(err_at(
            "invalid_json",
            field,
            "template length out of range",
        ));
    }
    let mut placeholders = Vec::new();
    let mut has_literal = false;
    let mut pos = 0usize;
    let bytes = raw.as_bytes();
    while pos < bytes.len() {
        if bytes[pos] == b'{' {
            let start = pos + 1;
            let Some(rel_close) = raw[start..].find('}') else {
                return Err(err_at(
                    "invalid_json",
                    field,
                    "unclosed template placeholder",
                ));
            };
            let content = &raw[start..start + rel_close];
            if content.is_empty()
                || content.contains('{')
                || content.chars().any(char::is_whitespace)
            {
                return Err(err_at(
                    "invalid_json",
                    field,
                    "invalid template placeholder",
                ));
            }
            let (path_str, optional) = match content.strip_suffix('?') {
                Some(rest) => (rest, true),
                None => (content, false),
            };
            let Some(path) = parse_var_path(path_str) else {
                return Err(err_at("invalid_json", field, "invalid template path"));
            };
            if path.root == "now" && (!path.segments.is_empty() || optional) {
                return Err(err_at("invalid_json", field, "invalid now placeholder"));
            }
            placeholders.push(TemplatePlaceholder { path, optional });
            pos = start + rel_close + 1;
        } else if bytes[pos] == b'}' {
            return Err(err_at("invalid_json", field, "unmatched template brace"));
        } else {
            has_literal = true;
            // 安全跳到下一个花括号或结尾。
            let next_open = raw[pos..].find('{').map(|i| pos + i);
            let next_close = raw[pos..].find('}').map(|i| pos + i);
            pos = match (next_open, next_close) {
                (Some(a), Some(b)) => a.min(b),
                (Some(a), None) => a,
                (None, Some(b)) => b,
                (None, None) => bytes.len(),
            };
        }
    }
    let is_single = !has_literal && placeholders.len() == 1;
    Ok((placeholders, is_single))
}

/// 在类型环境中解析变量路径；`now` 视为非空 `int`。
pub fn resolve_path_type(
    path: &VarPath,
    lookup: &dyn Fn(&str) -> Option<V2Type>,
    field: &str,
) -> Result<V2Type, RuleError> {
    let mut ty = if path.root == "now" {
        if !path.segments.is_empty() {
            return Err(err_at(
                "invalid_json",
                field,
                "now has no fields or indices",
            ));
        }
        return Ok(V2Type::non_null(BaseType::Int));
    } else {
        lookup(&path.root).ok_or_else(|| err_at("invalid_json", field, "undeclared variable"))?
    };
    let mut nullable = ty.nullable;
    for seg in &path.segments {
        match seg {
            PathSeg::Field(name) => {
                let BaseType::Record(rk) = ty.base else {
                    return Err(err_at("invalid_json", field, "field access on non-record"));
                };
                let next = record_field_type(rk, name)
                    .ok_or_else(|| err_at("invalid_json", field, "unknown record field"))?;
                nullable = nullable || next.nullable;
                ty = next;
            }
            PathSeg::Index(_) => {
                let BaseType::Array(inner) = ty.base else {
                    return Err(err_at("invalid_json", field, "index access on non-array"));
                };
                nullable = true; // 数组越界运行期为 missing（规范 §4.4）
                ty = V2Type::nullable(*inner);
            }
        }
    }
    ty.nullable = nullable;
    Ok(ty)
}

/// 校验 ASCII 不区分大小写重复键的辅助折叠函数（仅 `A-Z` → `a-z`）。
pub fn fold_ascii_lower(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for c in s.chars() {
        if c.is_ascii_uppercase() {
            out.push(c.to_ascii_lowercase());
        } else {
            out.push(c);
        }
    }
    out
}

/// 检查唯一非负/任意 `i64` 数组。
pub fn parse_unique_i64_array(
    value: &JsonValue,
    field: &str,
    min_len: usize,
    max_len: usize,
    non_negative: bool,
) -> Result<Vec<i64>, RuleError> {
    let Some(arr) = value.as_array() else {
        return Err(err_at("invalid_json", field, "expected array"));
    };
    if arr.len() < min_len || arr.len() > max_len {
        return Err(err_at("invalid_json", field, "array length out of range"));
    }
    let mut out = Vec::with_capacity(arr.len());
    for item in arr {
        let n = if non_negative {
            require_nonneg_i64(item, field)?
        } else {
            require_i64(item, field)?
        };
        if out.contains(&n) {
            return Err(err_at("invalid_json", field, "duplicate integer item"));
        }
        out.push(n);
    }
    Ok(out)
}

/// 检查唯一 `trimAscii` 字符串数组。
pub fn parse_unique_trimmed_strings(
    value: &JsonValue,
    field: &str,
    min_len: usize,
    max_len: usize,
    max_chars: usize,
) -> Result<Vec<String>, RuleError> {
    let Some(arr) = value.as_array() else {
        return Err(err_at("invalid_json", field, "expected array"));
    };
    if arr.len() < min_len || arr.len() > max_len {
        return Err(err_at("invalid_json", field, "array length out of range"));
    }
    let mut out = Vec::with_capacity(arr.len());
    for item in arr {
        let cleaned = check_trimmed_string(item, field, max_chars)?;
        if out.contains(&cleaned) {
            return Err(err_at("invalid_json", field, "duplicate string item"));
        }
        out.push(cleaned);
    }
    Ok(out)
}

/// 检查 `required` 与 `onMissing` 互斥约束（规范 §4.2）。
pub fn check_required_on_missing(
    required: Option<bool>,
    on_missing: Option<&str>,
    field: &str,
) -> Result<(), RuleError> {
    if required == Some(true) && matches!(on_missing, Some("empty" | "keep")) {
        return Err(err_at(
            "invalid_json",
            field,
            "required=true conflicts with onMissing empty/keep",
        ));
    }
    Ok(())
}

/// 检查 `onMissing` 枚举。
pub fn parse_on_missing(
    value: Option<&JsonValue>,
    field: &str,
) -> Result<Option<String>, RuleError> {
    let Some(v) = value else {
        return Ok(None);
    };
    let s = v
        .as_str()
        .ok_or_else(|| err_at("invalid_json", field, "onMissing must be string"))?;
    if !matches!(s, "empty" | "keep" | "reject") {
        return Err(err_at("invalid_json", field, "invalid onMissing"));
    }
    Ok(Some(s.to_string()))
}

/// 检查 `trim` 枚举（`ascii|unicode|none`）。
pub fn parse_trim_mode(value: Option<&JsonValue>, field: &str) -> Result<(), RuleError> {
    let Some(v) = value else {
        return Ok(());
    };
    let s = v
        .as_str()
        .ok_or_else(|| err_at("invalid_json", field, "trim must be string"))?;
    if !matches!(s, "ascii" | "unicode" | "none") {
        return Err(err_at("invalid_json", field, "invalid trim mode"));
    }
    Ok(())
}

/// 检查是否为单键 `{"valueRef": "<key>"}` 对象。
pub fn as_single_key_str<'a>(value: &'a JsonValue, key: &str) -> Option<&'a str> {
    let entries = value.as_object()?;
    if entries.len() == 1 && entries[0].0 == key {
        entries[0].1.as_str()
    } else {
        None
    }
}
