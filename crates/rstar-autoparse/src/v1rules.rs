//! v1 订阅规则包：校验、编译与三模式子集求值（ADR-0082 / ADR-0084）。
//!
//! 零依赖纯数据/纯函数；严格 JSON 由 [`crate::v1json`] 产出 AST。校验按冻结规范 §3
//! 固定字段顺序与错误码执行：未知键按输入文档顺序优先拒绝，随后逐字段短路，最后跨字段
//! 关系；超长不截断、出现即受限。`V1RulePack` 只承载运行时求值所需字段；
//! `updateUrl`/`checkUpdateUrl`/`author`/`supportUri` 等元数据留在 wrapper 原始 `pack`
//! 中由 Dart 读取。

use rstar_core::{BillKind, DraftBill, TimestampMs};

use crate::catalog::{self, RuleMode, SceneId};
use crate::common::parse_amount;
use crate::overrides::Overrides;
use crate::v1json::JsonValue;
use crate::{PageInput, PageKind};

/// `minEngine` 当前支持的引擎版本。
pub const ENGINE_V1: u32 = 1;
/// 单包最大规则数。
pub const MAX_RULES_PER_PACK: usize = 200;
/// 单包最大应用数。
pub const MAX_APPS_PER_PACK: usize = 50;
/// 通用字符串长度上限。
pub const MAX_STRING_CHARS: usize = 512;

const TOP_KEYS: &[&str] = &[
    "schema",
    "id",
    "name",
    "version",
    "minEngine",
    "apps",
    "updateUrl",
    "checkUpdateUrl",
    "author",
    "supportUri",
];
const APP_KEYS: &[&str] = &["packageNames", "scenes", "rules", "name"];
const SCENE_KEYS: &[&str] = &["id", "name", "nameEn", "aliases"];
const RULE_KEYS: &[&str] = &[
    "id", "name", "mode", "scene", "version", "when", "extract", "emit", "examples",
];
const VERSION_KEYS: &[&str] = &["names", "codes", "excludeCodes"];
const NAMES_KEYS: &[&str] = &["prefix", "any"];
const CODES_KEYS: &[&str] = &["min", "max", "any"];
const WHEN_KEYS: &[&str] = &[
    "activityIds",
    "excludeActivityIds",
    "all",
    "any",
    "none",
    "pageKind",
];
const PAIR_KEYS: &[&str] = &["label", "value"];
const EXTRACT_FIELDS: &[&str] = &[
    "amount",
    "merchant",
    "orderId",
    "time",
    "account",
    "accountTo",
    "note",
];
const EXTRACT_FIELD_PROPS: &[&str] = &["from", "type", "label", "take", "optional"];
const EMIT_KEYS: &[&str] = &[
    "type",
    "amount",
    "currency",
    "time",
    "merchant",
    "note",
    "accountFrom",
    "accountTo",
    "orderId",
    "categoryHint",
];
const EMIT_OPTIONAL_KEYS: &[&str] = &[
    "currency",
    "time",
    "merchant",
    "note",
    "accountFrom",
    "accountTo",
    "orderId",
    "categoryHint",
];
const EXAMPLE_KEYS: &[&str] = &["name", "texts"];

/// v1 校验/编译错误（稳定错误码 + 首错字段路径）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct V1RuleError {
    /// 稳定错误码（`invalid_scene` / `unsupported_rule_feature` / ...）。
    pub code: &'static str,
    /// 首错字段路径（顶层字段名或 `apps[0].rules[0].id` 形式；无法定位时为 `None`）。
    pub field: Option<String>,
    /// 只用于诊断的细节（不含订阅正文/URL/路径）。
    pub detail: String,
}

impl V1RuleError {
    fn at(code: &'static str, field: impl Into<String>, detail: impl Into<String>) -> Self {
        Self {
            code,
            field: Some(field.into()),
            detail: detail.into(),
        }
    }
}

impl std::fmt::Display for V1RuleError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{}: {}", self.code, self.detail)
    }
}

/// 编译后的 v1 规则包（运行时求值的最小数据）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct V1RulePack {
    /// 规则格式版本（== 1）。
    pub schema: u32,
    /// 订阅稳定 id。
    pub id: String,
    /// 包内名称（trim 后）。
    pub name: String,
    /// 包版本（整数）。
    pub version: u32,
    /// 最低引擎版本。
    pub min_engine: u32,
    /// 应用规则列表。
    pub apps: Vec<V1AppRule>,
}

/// 单个 AppRule。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct V1AppRule {
    /// 精确包名或规范前缀（以 `.` 结尾）。
    pub package_names: Vec<String>,
    /// 应用显示名（可选）。
    pub name: Option<String>,
    /// 仅保留被至少一条规则引用的声明场景。
    pub scenes: Vec<V1Scene>,
    /// 规则列表。
    pub rules: Vec<V1Rule>,
}

/// 订阅声明的场景元数据。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct V1Scene {
    /// scene_id。
    pub id: String,
    /// 中文/默认显示名。
    pub name: Option<String>,
    /// 英文显示名。
    pub name_en: Option<String>,
    /// 搜索/技术详情别名。
    pub aliases: Vec<String>,
}

/// 单条规则。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct V1Rule {
    /// 包内唯一规则 id。
    pub id: String,
    /// 规则显示名（可选）。
    pub name: Option<String>,
    /// 方式。
    pub mode: RuleMode,
    /// 关联 scene_id。
    pub scene: String,
    /// 版本约束。
    pub version: V1VersionConstraint,
    /// 匹配条件。
    pub when: V1When,
    /// 变量提取。
    pub extract: V1Extract,
    /// 输出模板。
    pub emit: V1Emit,
}

/// 版本约束（未声明 = 全部版本）。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct V1VersionConstraint {
    /// versionName 前缀（`names.prefix`）。
    pub prefix: Option<String>,
    /// 精确 versionName 列表（`names.any`）。
    pub names_any: Vec<String>,
    /// versionCode 最小值。
    pub codes_min: Option<i64>,
    /// versionCode 最大值。
    pub codes_max: Option<i64>,
    /// 精确 versionCode 列表。
    pub codes_any: Vec<i64>,
    /// 排除的 versionCode。
    pub exclude_codes: Vec<i64>,
}

impl V1VersionConstraint {
    /// 是否完全无约束。
    pub fn is_any(&self) -> bool {
        self.prefix.is_none()
            && self.names_any.is_empty()
            && self.codes_min.is_none()
            && self.codes_max.is_none()
            && self.codes_any.is_empty()
            && self.exclude_codes.is_empty()
    }

    /// `RuleVersionDto.kind`。
    pub fn kind(&self) -> &'static str {
        if self.prefix.is_some() {
            "prefix"
        } else if !self.names_any.is_empty() {
            "names"
        } else if self.codes_min.is_some()
            || self.codes_max.is_some()
            || !self.codes_any.is_empty()
            || !self.exclude_codes.is_empty()
        {
            "codes"
        } else {
            "none"
        }
    }

    /// 版本前缀原文。
    pub fn prefix(&self) -> Option<&str> {
        self.prefix.as_deref()
    }

    /// 是否满足给定 versionName（无 versionCode 输入）。
    pub fn matches_name(&self, version_name: Option<&str>) -> bool {
        if self.is_any() {
            return true;
        }
        if self.codes_min.is_some()
            || self.codes_max.is_some()
            || !self.codes_any.is_empty()
            || !self.exclude_codes.is_empty()
        {
            // 当前三路输入没有 versionCode；带 codes 约束的规则不可判定，按不适用。
            return false;
        }
        let Some(version) = version_name.map(str::trim).filter(|v| !v.is_empty()) else {
            return false;
        };
        if let Some(prefix) = self.prefix.as_deref() {
            if !version.starts_with(prefix) {
                return false;
            }
        }
        if !self.names_any.is_empty() && !self.names_any.iter().any(|v| v == version) {
            return false;
        }
        true
    }
}

/// `when` 匹配条件。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct V1When {
    /// 必需 activity 列表（任一精确命中）。
    pub activity_ids: Vec<String>,
    /// 排除 activity 列表。
    pub exclude_activity_ids: Vec<String>,
    /// 全部条件。
    pub all: Vec<V1Condition>,
    /// 任一条件。
    pub any: Vec<V1Condition>,
    /// 排除条件（全都不命中）。
    pub none: Vec<V1Condition>,
    /// 可选输出页面类型（`pageKind`）。
    pub page_kind: Option<PageKind>,
}

/// 单条文本/配对条件。
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum V1Condition {
    /// 任意文本包含该字面量。
    TextContains(String),
    /// 标签-值配对（`nextLine` / `sameLine` / `nextText`）。
    Pair {
        /// 标签文本。
        label: String,
        /// 取值方式。
        value_mode: String,
    },
}

/// 提取配置。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct V1Extract {
    /// 金额变量。
    pub amount: Option<V1ExtractField>,
    /// 商户变量。
    pub merchant: Option<V1ExtractField>,
    /// 订单号变量。
    pub order_id: Option<V1ExtractField>,
    /// 时间变量。
    pub time: Option<V1ExtractField>,
    /// 账户变量。
    pub account: Option<V1ExtractField>,
    /// 转入账户/目标变量。
    pub account_to: Option<V1ExtractField>,
    /// 备注变量。
    pub note: Option<V1ExtractField>,
}

impl V1Extract {
    fn declared_names(&self) -> Vec<&'static str> {
        let mut out = Vec::new();
        if self.amount.is_some() {
            out.push("amount");
        }
        if self.merchant.is_some() {
            out.push("merchant");
        }
        if self.order_id.is_some() {
            out.push("orderId");
        }
        if self.time.is_some() {
            out.push("time");
        }
        if self.account.is_some() {
            out.push("account");
        }
        if self.account_to.is_some() {
            out.push("accountTo");
        }
        if self.note.is_some() {
            out.push("note");
        }
        out
    }
}

/// 单变量提取字段。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct V1ExtractField {
    /// 来源（`label` / `lineAfter.label` / `notice.title` / `notice.text` / `now`）。
    pub from: String,
    /// 类型（`string` / `decimal` / `int` / `epochMs`）。
    pub value_type: String,
    /// 标签名（label 来源）。
    pub label: Option<String>,
    /// 取值方式（默认 nextText）。
    pub take: Option<String>,
    /// 是否可选。
    pub optional: bool,
}

/// 输出模板。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct V1Emit {
    /// 账单方向字面量（expense/income/transfer）。
    pub kind: String,
    /// 金额模板（必填）。
    pub amount: String,
    /// 币种模板/常量。
    pub currency: Option<String>,
    /// 时间模板。
    pub time: Option<String>,
    /// 商户模板。
    pub merchant: Option<String>,
    /// 备注模板。
    pub note: Option<String>,
    /// 账户模板。
    pub account_from: Option<String>,
    /// 目标账户模板。
    pub account_to: Option<String>,
    /// 订单号模板。
    pub order_id: Option<String>,
    /// 分类提示模板。
    pub category_hint: Option<String>,
}

/// 规则求值结果（纯数据）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct V1EvalResult {
    /// 命中订阅 id。
    pub pack_id: String,
    /// 命中规则 id。
    pub rule_id: String,
    /// 命中场景。
    pub scene_id: SceneId,
    /// 识别页面类型。
    pub page: PageKind,
    /// 草稿。
    pub draft: DraftBill,
    /// 账户提示。
    pub account_name: Option<String>,
    /// 目标账户提示。
    pub target_account_name: Option<String>,
    /// 分类提示。
    pub category_name: Option<String>,
    /// 商户。
    pub merchant: Option<String>,
    /// OCR 币种（非 OCR 为 None）。
    pub currency: Option<String>,
    /// 版本未知诊断（OCR 空版本跳过约束时 true）。
    pub version_unknown: bool,
}

fn is_ascii_ws(c: char) -> bool {
    matches!(
        c,
        '\u{0009}' | '\u{000A}' | '\u{000B}' | '\u{000C}' | '\u{000D}' | '\u{0020}'
    )
}

fn ascii_trim(s: &str) -> &str {
    s.trim_matches(is_ascii_ws)
}

fn is_forbidden_control(c: char) -> bool {
    let code = c as u32;
    code <= 0x1F || (0x7F..=0x9F).contains(&code)
}

fn join_path(prefix: &str, key: &str) -> String {
    if prefix.is_empty() {
        key.to_string()
    } else {
        format!("{prefix}.{key}")
    }
}

fn check_no_controls(value: &JsonValue, path: &str) -> Result<(), V1RuleError> {
    match value {
        JsonValue::String(s) => {
            if s.chars().any(is_forbidden_control) {
                return Err(V1RuleError::at(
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
                    return Err(V1RuleError::at(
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

fn check_unknown_keys(
    entries: &[(String, JsonValue)],
    allowed: &[&str],
    prefix: &str,
) -> Result<(), V1RuleError> {
    for (key, _) in entries {
        if !allowed.contains(&key.as_str()) {
            return Err(V1RuleError::at(
                "unsupported_rule_feature",
                join_path(prefix, key),
                "unknown field",
            ));
        }
    }
    Ok(())
}

fn require_object<'a>(
    value: &'a JsonValue,
    field: &str,
    detail: &str,
) -> Result<&'a [(String, JsonValue)], V1RuleError> {
    value
        .as_object()
        .ok_or_else(|| V1RuleError::at("invalid_json", field, detail))
}

fn check_trimmed_string(
    value: &JsonValue,
    field: &str,
    max_chars: usize,
) -> Result<String, V1RuleError> {
    let Some(raw) = value.as_str() else {
        return Err(V1RuleError::at("invalid_json", field, "expected string"));
    };
    if raw.chars().any(is_forbidden_control) {
        return Err(V1RuleError::at(
            "invalid_json",
            field,
            "string contains control character",
        ));
    }
    let trimmed = ascii_trim(raw);
    let len = trimmed.chars().count();
    if len == 0 || len > max_chars {
        return Err(V1RuleError::at(
            "invalid_json",
            field,
            "trimmed string length out of range",
        ));
    }
    Ok(trimmed.to_string())
}

fn optional_trimmed(
    value: Option<&JsonValue>,
    field: &str,
    max_chars: usize,
) -> Result<Option<String>, V1RuleError> {
    match value {
        None => Ok(None),
        Some(value) => check_trimmed_string(value, field, max_chars).map(Some),
    }
}

fn check_url_string(value: &JsonValue, field: &str) -> Result<String, V1RuleError> {
    let Some(raw) = value.as_str() else {
        return Err(V1RuleError::at("invalid_json", field, "expected string"));
    };
    let len = raw.chars().count();
    if len == 0 || len > 2048 {
        return Err(V1RuleError::at(
            "invalid_json",
            field,
            "url length out of range",
        ));
    }
    if raw.chars().any(is_forbidden_control) {
        return Err(V1RuleError::at(
            "invalid_json",
            field,
            "string contains control character",
        ));
    }
    if raw.chars().next().is_some_and(is_ascii_ws)
        || raw.chars().next_back().is_some_and(is_ascii_ws)
    {
        return Err(V1RuleError::at(
            "invalid_json",
            field,
            "url outer whitespace not allowed",
        ));
    }
    Ok(raw.to_string())
}

fn check_original_string(
    value: &JsonValue,
    field: &str,
    max_chars: usize,
) -> Result<String, V1RuleError> {
    let Some(raw) = value.as_str() else {
        return Err(V1RuleError::at("invalid_json", field, "expected string"));
    };
    if raw.chars().any(is_forbidden_control) {
        return Err(V1RuleError::at(
            "invalid_json",
            field,
            "string contains control character",
        ));
    }
    let len = raw.chars().count();
    if len == 0 || len > max_chars {
        return Err(V1RuleError::at(
            "invalid_json",
            field,
            "string length out of range",
        ));
    }
    Ok(raw.to_string())
}

fn require_i64(value: &JsonValue, field: &str) -> Result<i64, V1RuleError> {
    value
        .as_i64()
        .ok_or_else(|| V1RuleError::at("invalid_json", field, "expected integer"))
}

fn require_nonneg_i64(value: &JsonValue, field: &str) -> Result<i64, V1RuleError> {
    let n = require_i64(value, field)?;
    if n < 0 {
        return Err(V1RuleError::at(
            "invalid_json",
            field,
            "expected non-negative integer",
        ));
    }
    Ok(n)
}

fn parse_unique_i64_array(
    value: &JsonValue,
    field: &str,
    min_len: usize,
    max_len: usize,
    non_negative: bool,
) -> Result<Vec<i64>, V1RuleError> {
    let Some(arr) = value.as_array() else {
        return Err(V1RuleError::at("invalid_json", field, "expected array"));
    };
    if arr.len() < min_len || arr.len() > max_len {
        return Err(V1RuleError::at(
            "invalid_json",
            field,
            "array length out of range",
        ));
    }
    let mut out = Vec::with_capacity(arr.len());
    for item in arr {
        let n = if non_negative {
            require_nonneg_i64(item, field)?
        } else {
            require_i64(item, field)?
        };
        if out.contains(&n) {
            return Err(V1RuleError::at(
                "invalid_json",
                field,
                "duplicate integer item",
            ));
        }
        out.push(n);
    }
    Ok(out)
}

fn parse_unique_trimmed_strings(
    value: &JsonValue,
    field: &str,
    min_len: usize,
    max_len: usize,
    max_chars: usize,
) -> Result<Vec<String>, V1RuleError> {
    let Some(arr) = value.as_array() else {
        return Err(V1RuleError::at("invalid_json", field, "expected array"));
    };
    if arr.len() < min_len || arr.len() > max_len {
        return Err(V1RuleError::at(
            "invalid_json",
            field,
            "array length out of range",
        ));
    }
    let mut out = Vec::with_capacity(arr.len());
    for item in arr {
        let cleaned = check_trimmed_string(item, field, max_chars)?;
        if out.contains(&cleaned) {
            return Err(V1RuleError::at(
                "invalid_json",
                field,
                "duplicate string item",
            ));
        }
        out.push(cleaned);
    }
    Ok(out)
}

/// 编译严格 JSON AST 为 `V1RulePack`。
pub fn compile_pack(root: &JsonValue) -> Result<V1RulePack, V1RuleError> {
    check_no_controls(root, "")?;
    let root_entries = require_object(root, "", "root must be object")?;
    check_unknown_keys(root_entries, TOP_KEYS, "")?;

    let schema_value = root
        .get("schema")
        .ok_or_else(|| V1RuleError::at("invalid_json", "schema", "missing schema"))?;
    match schema_value.as_i64() {
        Some(1) => {}
        Some(_) => {
            return Err(V1RuleError::at(
                "unsupported_schema",
                "schema",
                "schema must be 1",
            ))
        }
        None => {
            return Err(V1RuleError::at(
                "invalid_json",
                "schema",
                "schema must be integer",
            ))
        }
    }

    let id = root
        .get("id")
        .ok_or_else(|| V1RuleError::at("invalid_json", "id", "missing id"))?;
    let id_str = id
        .as_str()
        .ok_or_else(|| V1RuleError::at("invalid_json", "id", "id must be string"))?;
    if !valid_pack_id(id_str) {
        return Err(V1RuleError::at("invalid_json", "id", "invalid pack id"));
    }

    let name_value = root
        .get("name")
        .ok_or_else(|| V1RuleError::at("invalid_json", "name", "missing name"))?;
    let name = check_trimmed_string(name_value, "name", 200)?;

    let version_value = root
        .get("version")
        .ok_or_else(|| V1RuleError::at("invalid_json", "version", "missing version"))?;
    let version_i64 = require_i64(version_value, "version")?;
    if !(0..=i64::from(u32::MAX)).contains(&version_i64) {
        return Err(V1RuleError::at(
            "invalid_json",
            "version",
            "version out of range",
        ));
    }
    let version = u32::try_from(version_i64)
        .map_err(|_| V1RuleError::at("invalid_json", "version", "version out of range"))?;

    let min_engine_value = root
        .get("minEngine")
        .ok_or_else(|| V1RuleError::at("invalid_json", "minEngine", "missing minEngine"))?;
    let min_engine_i64 = require_i64(min_engine_value, "minEngine")?;
    if min_engine_i64 < 0 {
        return Err(V1RuleError::at(
            "invalid_json",
            "minEngine",
            "minEngine must be non-negative",
        ));
    }
    if min_engine_i64 > i64::from(ENGINE_V1) {
        return Err(V1RuleError::at(
            "min_engine_too_new",
            "minEngine",
            "minEngine too new",
        ));
    }
    let min_engine = u32::try_from(min_engine_i64).unwrap_or(0);

    let apps_value = root
        .get("apps")
        .ok_or_else(|| V1RuleError::at("invalid_json", "apps", "missing apps"))?;
    let apps_arr = apps_value
        .as_array()
        .ok_or_else(|| V1RuleError::at("invalid_json", "apps", "apps must be array"))?;
    if apps_arr.is_empty() {
        return Err(V1RuleError::at("invalid_json", "apps", "apps empty"));
    }

    let mut declared_scene_ids: Vec<String> = Vec::new();
    let mut rule_ids: Vec<String> = Vec::new();
    let mut apps = Vec::new();
    let mut total_rules = 0usize;
    for (app_index, app_value) in apps_arr.iter().enumerate() {
        if app_index >= MAX_APPS_PER_PACK {
            return Err(V1RuleError::at(
                "too_many_rules",
                format!("apps[{app_index}]"),
                "too many apps",
            ));
        }
        let app = parse_app(
            app_value,
            app_index,
            &mut declared_scene_ids,
            &mut rule_ids,
            &mut total_rules,
        )?;
        apps.push(app);
    }

    if let Some(value) = root.get("updateUrl") {
        check_url_string(value, "updateUrl")?;
    }
    if let Some(value) = root.get("checkUpdateUrl") {
        check_url_string(value, "checkUpdateUrl")?;
    }
    if let Some(value) = root.get("author") {
        check_trimmed_string(value, "author", 100)?;
    }
    if let Some(value) = root.get("supportUri") {
        check_url_string(value, "supportUri")?;
    }

    Ok(V1RulePack {
        schema: 1,
        id: id_str.to_string(),
        name,
        version,
        min_engine,
        apps,
    })
}

fn parse_app(
    value: &JsonValue,
    app_index: usize,
    declared_scene_ids: &mut Vec<String>,
    rule_ids: &mut Vec<String>,
    total_rules: &mut usize,
) -> Result<V1AppRule, V1RuleError> {
    let base = format!("apps[{app_index}]");
    let entries = require_object(value, &base, "app must be object")?;
    check_unknown_keys(entries, APP_KEYS, &base)?;

    let pkg_field = format!("{base}.packageNames");
    let pkg_value = value
        .get("packageNames")
        .ok_or_else(|| V1RuleError::at("invalid_json", &pkg_field, "missing packageNames"))?;
    let pkg_arr = pkg_value
        .as_array()
        .ok_or_else(|| V1RuleError::at("invalid_json", &pkg_field, "packageNames must be array"))?;
    if pkg_arr.is_empty() || pkg_arr.len() > 20 {
        return Err(V1RuleError::at(
            "invalid_json",
            &pkg_field,
            "packageNames length out of range",
        ));
    }
    let mut package_names: Vec<String> = Vec::with_capacity(pkg_arr.len());
    for item in pkg_arr {
        let spec = item.as_str().ok_or_else(|| {
            V1RuleError::at("invalid_json", &pkg_field, "packageNames must be strings")
        })?;
        if !validate_pkg_spec(spec) {
            return Err(V1RuleError::at(
                "invalid_json",
                &pkg_field,
                "invalid package spec",
            ));
        }
        if package_names.iter().any(|p| p == spec) {
            return Err(V1RuleError::at(
                "invalid_json",
                &pkg_field,
                "duplicate package spec",
            ));
        }
        package_names.push(spec.to_string());
    }

    let scenes_field = format!("{base}.scenes");
    let scenes_value = value
        .get("scenes")
        .ok_or_else(|| V1RuleError::at("invalid_scene", &scenes_field, "missing scenes"))?;
    let scenes_arr = scenes_value
        .as_array()
        .ok_or_else(|| V1RuleError::at("invalid_scene", &scenes_field, "scenes must be array"))?;
    if scenes_arr.is_empty() || scenes_arr.len() > 100 {
        return Err(V1RuleError::at(
            "invalid_scene",
            &scenes_field,
            "scenes length out of range",
        ));
    }
    let mut scenes: Vec<V1Scene> = Vec::with_capacity(scenes_arr.len());
    let mut app_scene_ids: Vec<String> = Vec::with_capacity(scenes_arr.len());
    for (scene_index, scene_value) in scenes_arr.iter().enumerate() {
        let scene_base = format!("{scenes_field}[{scene_index}]");
        let scene = parse_scene(scene_value, &scene_base, declared_scene_ids)?;
        app_scene_ids.push(scene.id.clone());
        scenes.push(scene);
    }

    let rules_field = format!("{base}.rules");
    let rules_value = value
        .get("rules")
        .ok_or_else(|| V1RuleError::at("invalid_json", &rules_field, "missing rules"))?;
    let rules_arr = rules_value
        .as_array()
        .ok_or_else(|| V1RuleError::at("invalid_json", &rules_field, "rules must be array"))?;
    if rules_arr.is_empty() {
        return Err(V1RuleError::at(
            "invalid_json",
            &rules_field,
            "rules must not be empty",
        ));
    }
    let mut rules: Vec<V1Rule> = Vec::with_capacity(rules_arr.len());
    for (rule_index, rule_value) in rules_arr.iter().enumerate() {
        *total_rules += 1;
        let rule_base = format!("{rules_field}[{rule_index}]");
        if *total_rules > MAX_RULES_PER_PACK {
            return Err(V1RuleError::at(
                "too_many_rules",
                &rule_base,
                "too many rules",
            ));
        }
        let rule = parse_rule(rule_value, &rule_base, &app_scene_ids, rule_ids)?;
        rules.push(rule);
    }

    let app_name = optional_trimmed(value.get("name"), &format!("{base}.name"), 200)?;

    // 仅保留被至少一条规则引用的声明场景。
    let referenced: Vec<&str> = rules.iter().map(|r| r.scene.as_str()).collect();
    let scenes: Vec<V1Scene> = scenes
        .into_iter()
        .filter(|scene| referenced.iter().any(|id| *id == scene.id))
        .collect();

    Ok(V1AppRule {
        package_names,
        name: app_name,
        scenes,
        rules,
    })
}

fn parse_scene(
    value: &JsonValue,
    base: &str,
    declared_scene_ids: &mut Vec<String>,
) -> Result<V1Scene, V1RuleError> {
    let entries = require_object(value, base, "scene must be object")
        .map_err(|_| V1RuleError::at("invalid_scene", base, "scene must be object"))?;
    check_unknown_keys(entries, SCENE_KEYS, base)?;

    let id_field = format!("{base}.id");
    let id = value
        .get("id")
        .and_then(JsonValue::as_str)
        .ok_or_else(|| V1RuleError::at("invalid_scene", &id_field, "scene id missing"))?;
    if !catalog::is_valid_scene_id(id) {
        return Err(V1RuleError::at(
            "invalid_scene",
            &id_field,
            "invalid scene id",
        ));
    }
    if declared_scene_ids.iter().any(|x| x == id) {
        return Err(V1RuleError::at(
            "invalid_scene",
            &id_field,
            "duplicate scene id",
        ));
    }
    declared_scene_ids.push(id.to_string());

    let name = optional_trimmed(value.get("name"), &format!("{base}.name"), 100)?;
    let name_en = optional_trimmed(value.get("nameEn"), &format!("{base}.nameEn"), 100)?;
    let aliases = parse_aliases(value.get("aliases"), &format!("{base}.aliases"))?;
    Ok(V1Scene {
        id: id.to_string(),
        name,
        name_en,
        aliases,
    })
}

fn parse_aliases(value: Option<&JsonValue>, field: &str) -> Result<Vec<String>, V1RuleError> {
    let Some(value) = value else {
        return Ok(Vec::new());
    };
    let Some(arr) = value.as_array() else {
        return Err(V1RuleError::at(
            "invalid_scene",
            field,
            "aliases must be array",
        ));
    };
    if arr.len() > 10 {
        return Err(V1RuleError::at("invalid_scene", field, "too many aliases"));
    }
    let mut out: Vec<String> = Vec::with_capacity(arr.len());
    for item in arr {
        let Some(raw) = item.as_str() else {
            return Err(V1RuleError::at(
                "invalid_scene",
                field,
                "alias must be string",
            ));
        };
        if raw.chars().any(is_forbidden_control) {
            return Err(V1RuleError::at(
                "invalid_json",
                field,
                "string contains control character",
            ));
        }
        let trimmed = ascii_trim(raw);
        let len = trimmed.chars().count();
        if len == 0 || len > 50 {
            return Err(V1RuleError::at(
                "invalid_scene",
                field,
                "alias length out of range",
            ));
        }
        let cleaned = trimmed.to_string();
        if out.contains(&cleaned) {
            return Err(V1RuleError::at("invalid_scene", field, "duplicate alias"));
        }
        out.push(cleaned);
    }
    Ok(out)
}

fn parse_rule(
    value: &JsonValue,
    base: &str,
    app_scene_ids: &[String],
    rule_ids: &mut Vec<String>,
) -> Result<V1Rule, V1RuleError> {
    let entries = require_object(value, base, "rule must be object")?;
    check_unknown_keys(entries, RULE_KEYS, base)?;

    let id_field = format!("{base}.id");
    let id = value
        .get("id")
        .and_then(JsonValue::as_str)
        .ok_or_else(|| V1RuleError::at("invalid_json", &id_field, "invalid rule id"))?;
    if !valid_rule_id(id) {
        return Err(V1RuleError::at(
            "invalid_json",
            &id_field,
            "invalid rule id",
        ));
    }
    if rule_ids.iter().any(|existing| existing == id) {
        return Err(V1RuleError::at(
            "invalid_json",
            &id_field,
            "duplicate rule id",
        ));
    }
    rule_ids.push(id.to_string());

    let name = optional_trimmed(value.get("name"), &format!("{base}.name"), 200)?;

    let mode_field = format!("{base}.mode");
    let mode_text = value
        .get("mode")
        .and_then(JsonValue::as_str)
        .ok_or_else(|| V1RuleError::at("invalid_json", &mode_field, "invalid mode"))?;
    let mode = match mode_text {
        "a11y" => RuleMode::A11y,
        "notice" => RuleMode::Notice,
        "ocr" => RuleMode::Ocr,
        _ => return Err(V1RuleError::at("invalid_json", &mode_field, "invalid mode")),
    };

    let scene_field = format!("{base}.scene");
    let scene = value
        .get("scene")
        .and_then(JsonValue::as_str)
        .ok_or_else(|| V1RuleError::at("invalid_scene", &scene_field, "rule.scene missing"))?;
    if !catalog::is_valid_scene_id(scene) {
        return Err(V1RuleError::at(
            "invalid_scene",
            &scene_field,
            "rule.scene invalid",
        ));
    }
    if !app_scene_ids.iter().any(|s| s == scene) {
        return Err(V1RuleError::at(
            "invalid_scene",
            &scene_field,
            "rule.scene unresolved",
        ));
    }

    let version = match value.get("version") {
        None => V1VersionConstraint::default(),
        Some(v) => parse_version_constraint(v, &format!("{base}.version"))?,
    };

    let when_field = format!("{base}.when");
    let when_value = value
        .get("when")
        .ok_or_else(|| V1RuleError::at("invalid_json", &when_field, "missing when"))?;
    let when = parse_when(when_value, &when_field)?;

    let extract = match value.get("extract") {
        None => V1Extract::default(),
        Some(v) => parse_extract(v, &format!("{base}.extract"))?,
    };

    let emit_field = format!("{base}.emit");
    let emit_value = value
        .get("emit")
        .ok_or_else(|| V1RuleError::at("invalid_json", &emit_field, "missing emit"))?;
    let emit = parse_emit(emit_value, &emit_field, &extract)?;

    if let Some(examples) = value.get("examples") {
        parse_examples(examples, &format!("{base}.examples"))?;
    }

    Ok(V1Rule {
        id: id.to_string(),
        name,
        mode,
        scene: scene.to_string(),
        version,
        when,
        extract,
        emit,
    })
}

fn parse_version_constraint(
    value: &JsonValue,
    base: &str,
) -> Result<V1VersionConstraint, V1RuleError> {
    let entries = require_object(value, base, "version must be object")?;
    check_unknown_keys(entries, VERSION_KEYS, base)?;
    if entries.is_empty() {
        return Err(V1RuleError::at(
            "invalid_json",
            base,
            "version must not be empty",
        ));
    }
    let mut out = V1VersionConstraint::default();
    if let Some(names_value) = value.get("names") {
        parse_names(names_value, &format!("{base}.names"), &mut out)?;
    }
    if let Some(codes_value) = value.get("codes") {
        parse_codes(codes_value, &format!("{base}.codes"), &mut out)?;
    }
    if let Some(exclude_value) = value.get("excludeCodes") {
        out.exclude_codes =
            parse_unique_i64_array(exclude_value, &format!("{base}.excludeCodes"), 1, 50, true)?;
    }
    if out.is_any() {
        return Err(V1RuleError::at(
            "invalid_json",
            base,
            "version constraint must be non-empty",
        ));
    }
    Ok(out)
}

fn parse_names(
    value: &JsonValue,
    base: &str,
    out: &mut V1VersionConstraint,
) -> Result<(), V1RuleError> {
    let entries = require_object(value, base, "names must be object")?;
    check_unknown_keys(entries, NAMES_KEYS, base)?;
    if entries.is_empty() {
        return Err(V1RuleError::at(
            "invalid_json",
            base,
            "names must not be empty",
        ));
    }
    if let Some(prefix_value) = value.get("prefix") {
        out.prefix = Some(check_trimmed_string(
            prefix_value,
            &format!("{base}.prefix"),
            64,
        )?);
    }
    if let Some(any_value) = value.get("any") {
        out.names_any = parse_unique_trimmed_strings(any_value, &format!("{base}.any"), 1, 50, 64)?;
    }
    if out.prefix.is_none() && out.names_any.is_empty() {
        return Err(V1RuleError::at(
            "invalid_json",
            base,
            "names must declare prefix or any",
        ));
    }
    Ok(())
}

fn parse_codes(
    value: &JsonValue,
    base: &str,
    out: &mut V1VersionConstraint,
) -> Result<(), V1RuleError> {
    let entries = require_object(value, base, "codes must be object")?;
    check_unknown_keys(entries, CODES_KEYS, base)?;
    if entries.is_empty() {
        return Err(V1RuleError::at(
            "invalid_json",
            base,
            "codes must not be empty",
        ));
    }
    if let Some(min_value) = value.get("min") {
        out.codes_min = Some(require_nonneg_i64(min_value, &format!("{base}.min"))?);
    }
    if let Some(max_value) = value.get("max") {
        out.codes_max = Some(require_nonneg_i64(max_value, &format!("{base}.max"))?);
    }
    if let Some(any_value) = value.get("any") {
        out.codes_any = parse_unique_i64_array(any_value, &format!("{base}.any"), 1, 50, true)?;
    }
    if out.codes_min.is_none() && out.codes_max.is_none() && out.codes_any.is_empty() {
        return Err(V1RuleError::at(
            "invalid_json",
            base,
            "codes must declare min, max or any",
        ));
    }
    if let (Some(min), Some(max)) = (out.codes_min, out.codes_max) {
        if min > max {
            return Err(V1RuleError::at(
                "invalid_json",
                format!("{base}.max"),
                "codes min must be <= max",
            ));
        }
    }
    Ok(())
}

fn parse_when(value: &JsonValue, base: &str) -> Result<V1When, V1RuleError> {
    let entries = require_object(value, base, "when must be object")?;
    check_unknown_keys(entries, WHEN_KEYS, base)?;
    let mut out = V1When::default();
    if let Some(ids_value) = value.get("activityIds") {
        out.activity_ids = parse_activity_ids(ids_value, &format!("{base}.activityIds"))?;
    }
    if let Some(ids_value) = value.get("excludeActivityIds") {
        out.exclude_activity_ids =
            parse_activity_ids(ids_value, &format!("{base}.excludeActivityIds"))?;
    }
    if let Some(cond_value) = value.get("all") {
        out.all = parse_conditions(cond_value, &format!("{base}.all"))?;
    }
    if let Some(cond_value) = value.get("any") {
        out.any = parse_conditions(cond_value, &format!("{base}.any"))?;
    }
    if let Some(cond_value) = value.get("none") {
        out.none = parse_conditions(cond_value, &format!("{base}.none"))?;
    }
    if let Some(page_value) = value.get("pageKind") {
        let field = format!("{base}.pageKind");
        let text = page_value
            .as_str()
            .ok_or_else(|| V1RuleError::at("invalid_json", &field, "invalid pageKind"))?;
        out.page_kind = Some(match text {
            "PaySuccess" => PageKind::PaySuccess,
            "ReceiveSuccess" => PageKind::ReceiveSuccess,
            "TransferSuccess" => PageKind::TransferSuccess,
            "BillDetail" => PageKind::BillDetail,
            "Unknown" => PageKind::Unknown,
            _ => return Err(V1RuleError::at("invalid_json", &field, "invalid pageKind")),
        });
    }
    Ok(out)
}

fn parse_activity_ids(value: &JsonValue, field: &str) -> Result<Vec<String>, V1RuleError> {
    let Some(arr) = value.as_array() else {
        return Err(V1RuleError::at(
            "invalid_json",
            field,
            "activityIds must be array",
        ));
    };
    if arr.is_empty() || arr.len() > 50 {
        return Err(V1RuleError::at(
            "invalid_json",
            field,
            "activityIds length out of range",
        ));
    }
    let mut out: Vec<String> = Vec::with_capacity(arr.len());
    for item in arr {
        let id = check_original_string(item, field, 256)?;
        if out.contains(&id) {
            return Err(V1RuleError::at(
                "invalid_json",
                field,
                "duplicate activity id",
            ));
        }
        out.push(id);
    }
    Ok(out)
}

fn parse_conditions(value: &JsonValue, base: &str) -> Result<Vec<V1Condition>, V1RuleError> {
    let Some(arr) = value.as_array() else {
        return Err(V1RuleError::at(
            "invalid_json",
            base,
            "conditions must be array",
        ));
    };
    if arr.is_empty() || arr.len() > 50 {
        return Err(V1RuleError::at(
            "invalid_json",
            base,
            "conditions length out of range",
        ));
    }
    let mut out = Vec::with_capacity(arr.len());
    for (index, item) in arr.iter().enumerate() {
        out.push(parse_condition(item, &format!("{base}[{index}]"))?);
    }
    Ok(out)
}

fn parse_condition(value: &JsonValue, base: &str) -> Result<V1Condition, V1RuleError> {
    let entries = require_object(value, base, "condition must be object")?;
    for (key, _) in entries {
        if key != "text" && key != "pair" {
            return Err(V1RuleError::at(
                "unsupported_rule_feature",
                join_path(base, key),
                "unknown condition field",
            ));
        }
    }
    if entries.is_empty() {
        return Err(V1RuleError::at(
            "invalid_json",
            base,
            "condition must not be empty",
        ));
    }
    if entries.len() > 1 {
        return Err(V1RuleError::at(
            "invalid_json",
            base,
            "condition must have a single key",
        ));
    }
    if let Some(text_value) = value.get("text") {
        let field = format!("{base}.text");
        let text = check_original_string(text_value, &field, 512)?;
        return Ok(V1Condition::TextContains(text));
    }
    if let Some(pair_value) = value.get("pair") {
        let field = format!("{base}.pair");
        let entries = require_object(pair_value, &field, "pair must be object")?;
        check_unknown_keys(entries, PAIR_KEYS, &field)?;
        let label_field = format!("{field}.label");
        let label_value = pair_value
            .get("label")
            .ok_or_else(|| V1RuleError::at("invalid_json", &label_field, "pair.label missing"))?;
        let label = check_trimmed_string(label_value, &label_field, 200)?;
        let mut value_mode = "nextLine".to_string();
        if let Some(mode_value) = pair_value.get("value") {
            let mode_field = format!("{field}.value");
            let text = mode_value.as_str().ok_or_else(|| {
                V1RuleError::at("invalid_json", &mode_field, "invalid pair value")
            })?;
            if !matches!(text, "nextLine" | "sameLine" | "nextText") {
                return Err(V1RuleError::at(
                    "invalid_json",
                    &mode_field,
                    "invalid pair value",
                ));
            }
            value_mode = text.to_string();
        }
        return Ok(V1Condition::Pair { label, value_mode });
    }
    Err(V1RuleError::at(
        "invalid_json",
        base,
        "condition must have text or pair",
    ))
}

fn parse_extract(value: &JsonValue, base: &str) -> Result<V1Extract, V1RuleError> {
    let entries = require_object(value, base, "extract must be object")?;
    check_unknown_keys(entries, EXTRACT_FIELDS, base)?;
    let mut out = V1Extract::default();
    if let Some(field_value) = value.get("amount") {
        out.amount = Some(parse_extract_field(field_value, &format!("{base}.amount"))?);
    }
    if let Some(field_value) = value.get("merchant") {
        out.merchant = Some(parse_extract_field(
            field_value,
            &format!("{base}.merchant"),
        )?);
    }
    if let Some(field_value) = value.get("orderId") {
        out.order_id = Some(parse_extract_field(
            field_value,
            &format!("{base}.orderId"),
        )?);
    }
    if let Some(field_value) = value.get("time") {
        out.time = Some(parse_extract_field(field_value, &format!("{base}.time"))?);
    }
    if let Some(field_value) = value.get("account") {
        out.account = Some(parse_extract_field(
            field_value,
            &format!("{base}.account"),
        )?);
    }
    if let Some(field_value) = value.get("accountTo") {
        out.account_to = Some(parse_extract_field(
            field_value,
            &format!("{base}.accountTo"),
        )?);
    }
    if let Some(field_value) = value.get("note") {
        out.note = Some(parse_extract_field(field_value, &format!("{base}.note"))?);
    }
    Ok(out)
}

fn parse_extract_field(value: &JsonValue, base: &str) -> Result<V1ExtractField, V1RuleError> {
    let entries = require_object(value, base, "extract field must be object")?;
    check_unknown_keys(entries, EXTRACT_FIELD_PROPS, base)?;

    let from_field = format!("{base}.from");
    let from_value = value
        .get("from")
        .ok_or_else(|| V1RuleError::at("invalid_json", &from_field, "extract from missing"))?;
    let from = from_value
        .as_str()
        .ok_or_else(|| V1RuleError::at("invalid_json", &from_field, "from must be string"))?;
    if !matches!(
        from,
        "label" | "lineAfter.label" | "notice.title" | "notice.text" | "now"
    ) {
        return Err(V1RuleError::at(
            "invalid_json",
            &from_field,
            "invalid extract from",
        ));
    }
    let from = from.to_string();

    let type_field = format!("{base}.type");
    let value_type = if let Some(type_value) = value.get("type") {
        let text = type_value
            .as_str()
            .ok_or_else(|| V1RuleError::at("invalid_json", &type_field, "type must be string"))?;
        if !matches!(text, "string" | "decimal" | "int" | "epochMs") {
            return Err(V1RuleError::at(
                "invalid_json",
                &type_field,
                "invalid extract type",
            ));
        }
        text.to_string()
    } else {
        "string".to_string()
    };

    let is_label_source = matches!(from.as_str(), "label" | "lineAfter.label");
    let label_field = format!("{base}.label");
    let label = if is_label_source {
        let label_value = value.get("label").ok_or_else(|| {
            V1RuleError::at("invalid_json", &label_field, "extract label missing")
        })?;
        Some(check_trimmed_string(label_value, &label_field, 200)?)
    } else {
        if value.get("label").is_some() {
            return Err(V1RuleError::at(
                "invalid_json",
                &label_field,
                "label is only allowed for label sources",
            ));
        }
        None
    };

    let take_field = format!("{base}.take");
    let take = if is_label_source {
        if let Some(take_value) = value.get("take") {
            let text = take_value.as_str().ok_or_else(|| {
                V1RuleError::at("invalid_json", &take_field, "take must be string")
            })?;
            if !matches!(text, "nextLine" | "sameLine" | "nextText") {
                return Err(V1RuleError::at("invalid_json", &take_field, "invalid take"));
            }
            Some(text.to_string())
        } else {
            None
        }
    } else {
        if value.get("take").is_some() {
            return Err(V1RuleError::at(
                "invalid_json",
                &take_field,
                "take is only allowed for label sources",
            ));
        }
        None
    };

    if from == "now" && value_type != "string" {
        return Err(V1RuleError::at(
            "invalid_json",
            &type_field,
            "now source only supports string type",
        ));
    }

    let optional_field = format!("{base}.optional");
    let optional = if let Some(optional_value) = value.get("optional") {
        optional_value.as_bool().ok_or_else(|| {
            V1RuleError::at("invalid_json", &optional_field, "optional must be bool")
        })?
    } else {
        false
    };

    Ok(V1ExtractField {
        from,
        value_type,
        label,
        take,
        optional,
    })
}

fn parse_emit(value: &JsonValue, base: &str, extract: &V1Extract) -> Result<V1Emit, V1RuleError> {
    let entries = require_object(value, base, "emit must be object")?;
    check_unknown_keys(entries, EMIT_KEYS, base)?;
    let declared = extract.declared_names();

    let type_field = format!("{base}.type");
    let type_value = value
        .get("type")
        .ok_or_else(|| V1RuleError::at("invalid_json", &type_field, "missing emit type"))?;
    let kind = type_value
        .as_str()
        .ok_or_else(|| V1RuleError::at("invalid_json", &type_field, "emit type must be string"))?;
    if !matches!(kind, "expense" | "income" | "transfer") {
        return Err(V1RuleError::at(
            "invalid_json",
            &type_field,
            "emit type must be literal kind",
        ));
    }

    let amount_field = format!("{base}.amount");
    let amount_value = value
        .get("amount")
        .ok_or_else(|| V1RuleError::at("invalid_json", &amount_field, "missing emit amount"))?;
    let amount = parse_template_string(amount_value, &amount_field, &declared)?;

    let mut emit = V1Emit {
        kind: kind.to_string(),
        amount,
        ..V1Emit::default()
    };
    for key in EMIT_OPTIONAL_KEYS {
        if let Some(field_value) = value.get(key) {
            let field = format!("{base}.{key}");
            let template = parse_template_string(field_value, &field, &declared)?;
            match *key {
                "currency" => emit.currency = Some(template),
                "time" => emit.time = Some(template),
                "merchant" => emit.merchant = Some(template),
                "note" => emit.note = Some(template),
                "accountFrom" => emit.account_from = Some(template),
                "accountTo" => emit.account_to = Some(template),
                "orderId" => emit.order_id = Some(template),
                "categoryHint" => emit.category_hint = Some(template),
                _ => {}
            }
        }
    }
    Ok(emit)
}

fn parse_template_string(
    value: &JsonValue,
    field: &str,
    declared: &[&str],
) -> Result<String, V1RuleError> {
    let template = check_original_string(value, field, MAX_STRING_CHARS)?;
    validate_template(&template, declared, field)?;
    Ok(template)
}

fn validate_template(template: &str, declared: &[&str], field: &str) -> Result<(), V1RuleError> {
    for (open, _) in template.match_indices('{') {
        let after = &template[open + 1..];
        let Some(close_rel) = after.find('}') else {
            return Err(V1RuleError::at(
                "invalid_json",
                field,
                "unclosed template placeholder",
            ));
        };
        let content = &after[..close_rel];
        if content.is_empty() || content.contains('{') {
            return Err(V1RuleError::at(
                "invalid_json",
                field,
                "invalid template placeholder",
            ));
        }
        let (name, optional) = match content.strip_suffix('?') {
            Some(name) => (name, true),
            None => (content, false),
        };
        if name == "now" {
            if optional {
                return Err(V1RuleError::at(
                    "invalid_json",
                    field,
                    "now placeholder cannot be optional",
                ));
            }
        } else if !declared.contains(&name) {
            return Err(V1RuleError::at(
                "invalid_json",
                field,
                "template variable not declared in extract",
            ));
        }
    }
    if template
        .match_indices('}')
        .any(|(close, _)| !is_placeholder_close(template, close))
    {
        return Err(V1RuleError::at(
            "invalid_json",
            field,
            "unmatched template brace",
        ));
    }
    Ok(())
}

fn is_placeholder_close(template: &str, close: usize) -> bool {
    let before = &template[..close];
    match before.rfind('{') {
        Some(open) => !before[open + 1..].contains('}'),
        None => false,
    }
}

fn parse_examples(value: &JsonValue, base: &str) -> Result<(), V1RuleError> {
    let Some(arr) = value.as_array() else {
        return Err(V1RuleError::at(
            "invalid_json",
            base,
            "examples must be array",
        ));
    };
    if arr.len() > 5 {
        return Err(V1RuleError::at("invalid_json", base, "too many examples"));
    }
    for (index, item) in arr.iter().enumerate() {
        let item_base = format!("{base}[{index}]");
        let entries = require_object(item, &item_base, "example must be object")?;
        check_unknown_keys(entries, EXAMPLE_KEYS, &item_base)?;
        if let Some(name_value) = item.get("name") {
            check_trimmed_string(name_value, &format!("{item_base}.name"), 100)?;
        }
        let texts_field = format!("{item_base}.texts");
        let texts_value = item.get("texts").ok_or_else(|| {
            V1RuleError::at("invalid_json", &texts_field, "missing example texts")
        })?;
        let texts_arr = texts_value
            .as_array()
            .ok_or_else(|| V1RuleError::at("invalid_json", &texts_field, "texts must be array"))?;
        if texts_arr.is_empty() || texts_arr.len() > 50 {
            return Err(V1RuleError::at(
                "invalid_json",
                &texts_field,
                "texts length out of range",
            ));
        }
        for (text_index, text_value) in texts_arr.iter().enumerate() {
            let field = format!("{texts_field}[{text_index}]");
            check_original_string(text_value, &field, MAX_STRING_CHARS)?;
        }
    }
    Ok(())
}

fn valid_pack_id(id: &str) -> bool {
    if id.is_empty() || id.len() > 64 {
        return false;
    }
    let bytes = id.as_bytes();
    let first = bytes[0];
    if !first.is_ascii_alphanumeric() {
        return false;
    }
    bytes
        .iter()
        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
}

fn valid_rule_id(id: &str) -> bool {
    if id.is_empty() || id.len() > 128 {
        return false;
    }
    let bytes = id.as_bytes();
    let first = bytes[0];
    if !first.is_ascii_alphanumeric() {
        return false;
    }
    bytes
        .iter()
        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
}

fn validate_pkg_spec(spec: &str) -> bool {
    catalog::is_valid_pkg_spec(spec)
}

fn package_matches(spec: &str, pkg: &str) -> bool {
    if spec.ends_with('.') {
        pkg.starts_with(spec)
    } else {
        pkg == spec
    }
}

/// a11y 候选求值（按订阅顺序由调用方循环）。
pub fn eval_a11y(
    pack: &V1RulePack,
    input: &PageInput<'_>,
    overrides: &Overrides,
) -> Option<V1EvalResult> {
    let texts: Vec<String> = input.texts.to_vec();
    eval_text_pack(
        pack,
        input.package,
        Some(input.activity),
        &texts,
        RuleMode::A11y,
        input.now_ms,
        None,
        overrides,
    )
}

/// 通知候选求值。
pub fn eval_notification(
    pack: &V1RulePack,
    package: &str,
    texts: &[String],
    now_ms: TimestampMs,
    overrides: &Overrides,
) -> Option<V1EvalResult> {
    eval_text_pack(
        pack,
        package,
        None,
        texts,
        RuleMode::Notice,
        now_ms,
        None,
        overrides,
    )
}

#[allow(clippy::too_many_arguments)]
fn eval_text_pack(
    pack: &V1RulePack,
    package: &str,
    activity: Option<&str>,
    texts: &[String],
    mode: RuleMode,
    now_ms: TimestampMs,
    version_name: Option<&str>,
    overrides: &Overrides,
) -> Option<V1EvalResult> {
    let ignore_version = overrides.ignore_version(package);
    for app in &pack.apps {
        if !app
            .package_names
            .iter()
            .any(|p| package_matches(p, package))
        {
            continue;
        }
        for rule in &app.rules {
            if rule.mode != mode {
                continue;
            }
            let version_unknown = !ignore_version
                && !rule.version.is_any()
                && version_name.is_some_and(|v| v.trim().is_empty());
            if !ignore_version && !rule.version.matches_name(version_name) {
                continue;
            }
            if !run_when(&rule.when, activity, texts) {
                continue;
            }
            let scene_id = SceneId::from_scene_str(&rule.scene);
            if let Some(result) = build_result(
                pack,
                rule,
                scene_id,
                &rule.when,
                &rule.extract,
                &rule.emit,
                texts,
                now_ms,
                None,
                version_unknown,
            ) {
                return Some(result);
            }
        }
    }
    None
}

/// OCR 候选求值（订阅规则）。
pub fn eval_ocr(
    pack: &V1RulePack,
    input: &crate::ocr::OcrInput<'_>,
    overrides: &Overrides,
) -> Option<V1EvalResult> {
    let mut ordered: Vec<&crate::ocr::OcrLine> = input.lines.iter().collect();
    ordered.sort_by_key(|line| (line.top, line.left));
    let texts: Vec<String> = ordered.iter().map(|line| line.text.clone()).collect();
    let ignore_version = overrides.ignore_version(input.package);
    for app in &pack.apps {
        if !app
            .package_names
            .iter()
            .any(|p| package_matches(p, input.package))
        {
            continue;
        }
        for rule in &app.rules {
            if rule.mode != RuleMode::Ocr {
                continue;
            }
            let version_trim = input.version_name.trim();
            let version_unknown =
                !ignore_version && !rule.version.is_any() && version_trim.is_empty();
            if !ignore_version {
                if version_trim.is_empty() {
                    // 空版本跳过版本前缀检查，但只有无约束规则或前缀约束可放行；
                    // codes/names.any 无 versionName 证据时不猜测。
                    if rule.version.prefix.is_none() && !rule.version.is_any() {
                        continue;
                    }
                } else if !rule.version.matches_name(Some(version_trim)) {
                    continue;
                }
            }
            if !run_when(&rule.when, None, &texts) {
                continue;
            }
            let scene_id = SceneId::from_scene_str(&rule.scene);
            if let Some(result) = build_result(
                pack,
                rule,
                scene_id,
                &rule.when,
                &rule.extract,
                &rule.emit,
                &texts,
                input.now_ms,
                Some(input.package),
                version_unknown,
            ) {
                return Some(result);
            }
        }
    }
    None
}

fn run_when(when: &V1When, activity: Option<&str>, texts: &[String]) -> bool {
    if !when.activity_ids.is_empty() {
        let Some(activity) = activity else {
            return false;
        };
        if !when.activity_ids.iter().any(|id| id == activity) {
            return false;
        }
    }
    if let Some(activity) = activity {
        if when.exclude_activity_ids.iter().any(|id| id == activity) {
            return false;
        }
    }
    if !when.all.iter().all(|c| condition_matches(c, texts)) {
        return false;
    }
    if !when.any.is_empty() && !when.any.iter().any(|c| condition_matches(c, texts)) {
        return false;
    }
    if when.none.iter().any(|c| condition_matches(c, texts)) {
        return false;
    }
    true
}

fn condition_matches(condition: &V1Condition, texts: &[String]) -> bool {
    match condition {
        V1Condition::TextContains(needle) => texts.iter().any(|t| t.contains(needle)),
        V1Condition::Pair { label, value_mode } => label_value(texts, label, value_mode).is_some(),
    }
}

fn label_value(texts: &[String], label: &str, take: &str) -> Option<String> {
    for (idx, text) in texts.iter().enumerate() {
        let trimmed = text.trim();
        if trimmed.is_empty() {
            continue;
        }
        if trimmed == label {
            if take == "sameLine" {
                return None;
            }
            // nextText / nextLine：取下一个非空文本。
            return texts
                .iter()
                .skip(idx + 1)
                .map(|s| s.trim())
                .find(|s| !s.is_empty())
                .map(|s| s.to_string());
        }
        if let Some(pos) = text.find(label) {
            let rest = text[pos + label.len()..]
                .trim_start_matches([':', '：', ' ', '\u{3000}', '\t'])
                .trim();
            if !rest.is_empty() {
                return Some(rest.to_string());
            }
            if take == "sameLine" {
                return None;
            }
            return texts
                .iter()
                .skip(idx + 1)
                .map(|s| s.trim())
                .find(|s| !s.is_empty())
                .map(|s| s.to_string());
        }
    }
    None
}

fn extract_value(
    field: &V1ExtractField,
    texts: &[String],
    now_ms: TimestampMs,
) -> Result<Option<String>, ()> {
    let raw = match field.from.as_str() {
        "label" | "lineAfter.label" => {
            let label = field.label.as_deref().unwrap_or("");
            let take = field
                .take
                .as_deref()
                .unwrap_or(if field.from == "lineAfter.label" {
                    "nextLine"
                } else {
                    "nextText"
                });
            label_value(texts, label, take)
        }
        "notice.title" => texts.first().cloned(),
        "notice.text" => {
            if texts.len() > 1 {
                Some(texts[1..].join(" "))
            } else {
                None
            }
        }
        "now" => Some(now_ms.to_string()),
        _ => None,
    };
    let normalized = match (raw, field.value_type.as_str()) {
        (Some(v), "decimal") => parse_amount(&v).map(format_cents_decimal),
        (Some(v), "int") => v.trim().parse::<i64>().ok().map(|n| n.to_string()),
        (Some(v), "epochMs") => parse_epoch_ms(&v).map(|n| n.to_string()),
        (Some(v), _) => Some(v),
        (None, _) => None,
    };
    match normalized {
        Some(v) if !v.is_empty() => Ok(Some(v)),
        _ if field.optional => Ok(None),
        _ => Err(()),
    }
}

fn format_cents_decimal(cents: i64) -> String {
    let sign = if cents < 0 { "-" } else { "" };
    let abs = cents.unsigned_abs();
    format!("{sign}{}.{:02}", abs / 100, abs % 100)
}

fn parse_epoch_ms(raw: &str) -> Option<i64> {
    let t = raw.trim();
    if let Ok(v) = t.parse::<i64>() {
        return Some(v);
    }
    // yyyy-MM-dd HH:mm:ss（本地时间按 +8 偏移近似解析成 UTC 毫秒）。
    let bytes = t.as_bytes();
    if bytes.len() < 19 {
        return None;
    }
    let num = |range: std::ops::Range<usize>| t.get(range)?.parse::<i64>().ok();
    let year = num(0..4)?;
    let month = num(5..7)?;
    let day = num(8..10)?;
    let hour = num(11..13)?;
    let minute = num(14..16)?;
    let second = num(17..19)?;
    if !(1..=12).contains(&month)
        || !(1..=31).contains(&day)
        || !(0..=23).contains(&hour)
        || !(0..=59).contains(&minute)
        || !(0..=59).contains(&second)
    {
        return None;
    }
    // days from civil (Howard Hinnant)。
    let y = if month <= 2 { year - 1 } else { year };
    let era = if y >= 0 { y } else { y - 399 } / 400;
    let yoe = y - era * 400;
    let mp = month + if month > 2 { -3 } else { 9 };
    let doy = (153 * mp + 2) / 5 + day - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    let days = era * 146097 + doe - 719468;
    let secs = days * 86_400 + hour * 3_600 + minute * 60 + second - 8 * 3_600;
    Some(secs * 1000)
}

fn resolve_template(
    template: &str,
    vars: &[(String, Option<String>)],
    now_ms: i64,
) -> Option<String> {
    let mut out = String::new();
    let mut rest = template;
    while let Some(start) = rest.find('{') {
        out.push_str(&rest[..start]);
        let after = &rest[start + 1..];
        let Some(end) = after.find('}') else {
            out.push_str(&rest[start..]);
            rest = "";
            break;
        };
        let token = after[..end].trim();
        rest = &after[end + 1..];
        if token == "now" {
            out.push_str(&now_ms.to_string());
            continue;
        }
        let (name, optional) = match token.strip_suffix('?') {
            Some(name) => (name, true),
            None => (token, false),
        };
        let found = vars.iter().find(|(k, _)| k == name);
        match found {
            Some((_, Some(value))) => out.push_str(value),
            Some((_, None)) | None if optional => {}
            _ => return None,
        }
    }
    out.push_str(rest);
    Some(out)
}

#[allow(clippy::too_many_arguments)]
fn build_result(
    pack: &V1RulePack,
    rule: &V1Rule,
    scene_id: SceneId,
    when: &V1When,
    extract: &V1Extract,
    emit: &V1Emit,
    texts: &[String],
    now_ms: TimestampMs,
    _package: Option<&str>,
    version_unknown: bool,
) -> Option<V1EvalResult> {
    let mut vars: Vec<(String, Option<String>)> = Vec::new();
    let mut push_var = |name: &str, field: &Option<V1ExtractField>| -> Result<(), ()> {
        let value = match field {
            Some(field) => extract_value(field, texts, now_ms)?,
            None => None,
        };
        vars.push((name.to_string(), value));
        Ok(())
    };
    push_var("amount", &extract.amount).ok()?;
    push_var("merchant", &extract.merchant).ok()?;
    push_var("orderId", &extract.order_id).ok()?;
    push_var("time", &extract.time).ok()?;
    push_var("account", &extract.account).ok()?;
    push_var("accountTo", &extract.account_to).ok()?;
    push_var("note", &extract.note).ok()?;

    let kind_text = resolve_template(&emit.kind, &vars, now_ms)?;
    let kind = match kind_text.trim() {
        "expense" => BillKind::Expense,
        "income" => BillKind::Income,
        "transfer" => BillKind::Transfer,
        _ => return None,
    };
    let amount_text = resolve_template(&emit.amount, &vars, now_ms)?;
    let amount = parse_amount(&amount_text)?;
    if amount <= 0 {
        return None;
    }
    let time_ms = emit
        .time
        .as_deref()
        .and_then(|t| resolve_template(t, &vars, now_ms))
        .and_then(|v| {
            let v = v.trim().to_string();
            if v.is_empty() || v == "now" {
                Some(now_ms)
            } else {
                parse_epoch_ms(&v)
            }
        })
        .unwrap_or(now_ms);
    let merchant = emit
        .merchant
        .as_deref()
        .and_then(|t| resolve_template(t, &vars, now_ms))
        .filter(|s| !s.is_empty())
        .or_else(|| {
            vars.iter()
                .find(|(k, _)| k == "merchant")
                .and_then(|(_, v)| v.clone())
        });
    let note = emit
        .note
        .as_deref()
        .and_then(|t| resolve_template(t, &vars, now_ms))
        .filter(|s| !s.is_empty())
        .or_else(|| {
            vars.iter()
                .find(|(k, _)| k == "note")
                .and_then(|(_, v)| v.clone())
        })
        .or_else(|| merchant.clone())
        .unwrap_or_default();
    let account_name = emit
        .account_from
        .as_deref()
        .and_then(|t| resolve_template(t, &vars, now_ms))
        .filter(|s| !s.is_empty())
        .or_else(|| {
            vars.iter()
                .find(|(k, _)| k == "account")
                .and_then(|(_, v)| v.clone())
        });
    let target_account_name = emit
        .account_to
        .as_deref()
        .and_then(|t| resolve_template(t, &vars, now_ms))
        .filter(|s| !s.is_empty())
        .or_else(|| {
            vars.iter()
                .find(|(k, _)| k == "accountTo")
                .and_then(|(_, v)| v.clone())
        });
    let category_name = emit
        .category_hint
        .as_deref()
        .and_then(|t| resolve_template(t, &vars, now_ms))
        .filter(|s| !s.is_empty());
    let page = when.page_kind.unwrap_or(match kind {
        BillKind::Expense => PageKind::PaySuccess,
        BillKind::Income => PageKind::ReceiveSuccess,
        BillKind::Transfer => PageKind::TransferSuccess,
    });
    let draft = DraftBill {
        kind,
        amount,
        category_id: None,
        account_id: None,
        target_account_id: None,
        occurred_at: time_ms,
        note,
        source: format!("auto:sub:{}:{}", pack.id, rule.id),
    }
    .validated()
    .ok()?;
    let currency = emit
        .currency
        .as_deref()
        .and_then(|t| resolve_template(t, &vars, now_ms))
        .map(|c| c.trim().to_ascii_uppercase())
        .filter(|c| !c.is_empty())
        .or_else(|| Some("CNY".to_string()));
    Some(V1EvalResult {
        pack_id: pack.id.clone(),
        rule_id: rule.id.clone(),
        scene_id,
        page,
        draft,
        account_name,
        target_account_name,
        category_name,
        merchant,
        currency,
        version_unknown,
    })
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used, clippy::expect_used)]
    use super::*;
    use crate::v1json::parse;

    fn sample_pack_json() -> &'static str {
        r#"{
          "schema": 1,
          "id": "example.pack",
          "name": "Example",
          "version": 1,
          "minEngine": 1,
          "apps": [
            {
              "packageNames": ["com.example.pay"],
              "name": "ExamplePay",
              "scenes": [
                {"id": "example.pay_success", "name": "Pay success", "nameEn": "Pay success", "aliases": ["pay"]}
              ],
              "rules": [
                {
                  "id": "example.a11y.pay",
                  "name": "Example pay",
                  "mode": "a11y",
                  "scene": "example.pay_success",
                  "when": {"all": [{"text": "PAY_OK"}]},
                  "extract": {
                    "amount": {"from": "label", "label": "AMOUNT", "type": "decimal"},
                    "merchant": {"from": "label", "label": "MERCHANT", "optional": true}
                  },
                  "emit": {
                    "type": "expense",
                    "amount": "{amount}",
                    "merchant": "{merchant?}",
                    "currency": "CNY"
                  }
                }
              ]
            }
          ]
        }"#
    }

    #[test]
    fn compiles_valid_pack_and_filters_unreferenced_scenes() {
        let value = parse(sample_pack_json()).expect("json");
        let pack = compile_pack(&value).expect("compile");
        assert_eq!(pack.id, "example.pack");
        assert_eq!(pack.apps.len(), 1);
        assert_eq!(pack.apps[0].scenes.len(), 1);
        assert_eq!(pack.apps[0].scenes[0].id, "example.pay_success");
        assert_eq!(pack.apps[0].rules.len(), 1);
        // 未引用的 scene 被丢弃。
        let with_extra = sample_pack_json().replace(
            r#"{"id": "example.pay_success", "name": "Pay success", "nameEn": "Pay success", "aliases": ["pay"]}"#,
            r#"{"id": "example.pay_success", "name": "Pay success", "nameEn": "Pay success", "aliases": ["pay"]}, {"id": "example.unused"}"#,
        );
        let pack = compile_pack(&parse(&with_extra).expect("json")).expect("compile2");
        assert_eq!(pack.apps[0].scenes.len(), 1);
        assert_eq!(pack.apps[0].scenes[0].id, "example.pay_success");
    }

    #[test]
    fn rejects_unsupported_and_invalid_features() {
        let base = sample_pack_json();
        let cases = [
            (
                base.replace(r#""when": {"all": [{"text": "PAY_OK"}]}"#, r#""when": {"all": [{"text": {"regex": "PAY"}}]}"#),
                "invalid_json",
            ),
            (
                base.replace(r#""when": {"all": [{"text": "PAY_OK"}]}"#, r#""when": {"engine": "builtin"}"#),
                "unsupported_rule_feature",
            ),
            (
                base.replace(r#""scene": "example.pay_success""#, r#""scene": "missing.scene""#),
                "invalid_scene",
            ),
            (
                base.replace(r#""scene": "example.pay_success","#, ""),
                "invalid_scene",
            ),
            (
                base.replace(r#""minEngine": 1"#, r#""minEngine": 9"#),
                "min_engine_too_new",
            ),
            (
                base.replace(r#""schema": 1"#, r#""schema": 2"#),
                "unsupported_schema",
            ),
            (
                base.replace(r#""when": {"all": [{"text": "PAY_OK"}]}"#, r#""version": {"names": {"regex": "^1\\."}}, "when": {"all": [{"text": "PAY_OK"}]}"#),
                "unsupported_rule_feature",
            ),
        ];
        for (json, code) in cases {
            let err = compile_pack(&parse(&json).expect("json")).expect_err(code);
            assert_eq!(err.code, code);
        }
    }

    #[test]
    fn schema_requires_i64_integer_value() {
        let base = sample_pack_json();
        // 1.0 的数学值为 i64 1，应接受；2 仍是合法 i64 整数但不支持。
        let one_dot_zero = base.replace(r#""schema": 1"#, r#""schema": 1.0"#);
        assert!(compile_pack(&parse(&one_dot_zero).expect("json")).is_ok());
        let two = base.replace(r#""schema": 1"#, r#""schema": 2"#);
        assert_eq!(
            compile_pack(&parse(&two).expect("json"))
                .expect_err("unsupported")
                .code,
            "unsupported_schema"
        );
        // 超出 i64 范围的数学整数/非整数小数都是 invalid_json，而非 unsupported_schema。
        for raw in [
            r#""schema": 9223372036854775808"#,
            r#""schema": -9223372036854775809"#,
            r#""schema": 1.5"#,
        ] {
            let json = base.replace(r#""schema": 1"#, raw);
            assert_eq!(
                compile_pack(&parse(&json).expect("json"))
                    .expect_err("invalid")
                    .code,
                "invalid_json",
                "{raw}"
            );
        }
    }

    #[test]
    fn eval_a11y_extracts_and_emits() {
        let pack = compile_pack(&parse(sample_pack_json()).expect("json")).expect("compile");
        let texts = vec![
            "PAY_OK".to_string(),
            "AMOUNT".to_string(),
            "12.34".to_string(),
            "MERCHANT".to_string(),
            "Shop".to_string(),
        ];
        let input = PageInput {
            package: "com.example.pay",
            activity: "ExampleActivity",
            texts: &texts,
            now_ms: 1_700_000_000_000,
            utc_offset_ms: 0,
            hour: 12,
            extra_ali_activities: &[],
        };
        let overrides = Overrides::empty();
        let result = eval_a11y(&pack, &input, &overrides).expect("match");
        assert_eq!(result.scene_id.as_str(), "example.pay_success");
        assert_eq!(result.draft.amount, 1234);
        assert_eq!(result.draft.note, "Shop");
        assert_eq!(result.merchant.as_deref(), Some("Shop"));
        assert_eq!(result.currency.as_deref(), Some("CNY"));

        // 场景/方式覆盖由候选层判定；求值本身只看规则。
        let negative_texts = vec!["OTHER".to_string()];
        let negative_input = PageInput {
            texts: &negative_texts,
            ..input
        };
        assert!(eval_a11y(&pack, &negative_input, &overrides).is_none());
    }

    fn decode_base64(input: &str) -> Vec<u8> {
        fn value(c: u8) -> Option<u8> {
            match c {
                b'A'..=b'Z' => Some(c - b'A'),
                b'a'..=b'z' => Some(c - b'a' + 26),
                b'0'..=b'9' => Some(c - b'0' + 52),
                b'+' => Some(62),
                b'/' => Some(63),
                b'=' => Some(0),
                _ => None,
            }
        }
        let bytes = input.as_bytes();
        let mut out = Vec::new();
        let mut i = 0usize;
        while i + 4 <= bytes.len() {
            let a = value(bytes[i]).expect("b64 a");
            let b = value(bytes[i + 1]).expect("b64 b");
            let c = value(bytes[i + 2]).expect("b64 c");
            let d = value(bytes[i + 3]).expect("b64 d");
            out.push((a << 2) | (b >> 4));
            if bytes[i + 2] != b'=' {
                out.push((b << 4) | (c >> 2));
            }
            if bytes[i + 3] != b'=' {
                out.push((c << 6) | d);
            }
            i += 4;
        }
        out
    }

    #[test]
    fn validation_vectors_shared_envelope_and_all_cases() {
        use crate::v1json;
        // depth-32-ok/string-4096-ok/collection-2000-ok 用未知顶层键 probe 承载边界值，
        // expect 为 unsupported_rule_feature；"-ok" 指共享严格层接受该边界值，随后未知键
        // 校验拒绝，不代表整包合法（合法 v1 字段深度/字符串/数组上限远低于共享层边界）。
        let raw = include_str!("../../../docs/rules/test-vectors/validation-cases.json");
        let root = v1json::parse_fixture(raw).expect("vector json");
        assert_eq!(
            root.get("vectorSchema").and_then(JsonValue::as_i64),
            Some(1)
        );
        assert_eq!(
            root.get("suite").and_then(JsonValue::as_str),
            Some("validation")
        );
        assert_eq!(
            root.get("spec").and_then(JsonValue::as_str),
            Some("rule-pack-v1")
        );
        let cases = root
            .get("cases")
            .and_then(JsonValue::as_array)
            .expect("cases");
        assert!(cases.len() >= 80, "cases {}", cases.len());
        let required = [
            "valid-minimal",
            "valid-full",
            "valid-multi-version",
            "valid-builtin-scene-declared",
            "json5-comment",
            "json5-single-quote",
            "json5-unquoted-key",
            "json5-trailing-comma",
            "zip-gzip-magic",
            "zip-magic",
            "invalid-utf8",
            "depth-32-ok",
            "depth-33-reject",
            "string-4096-ok",
            "string-4097-reject",
            "collection-2000-ok",
            "collection-2001-reject",
            "exponent-reject",
            "duplicate-key",
            "duplicate-key-unicode-escape",
            "lone-surrogate-reject",
            "unknown-top",
            "unknown-app",
            "unknown-scene",
            "unknown-rule",
            "unknown-version",
            "unknown-when",
            "unknown-condition",
            "unknown-pair",
            "unknown-extract-field",
            "unknown-extract-prop",
            "unknown-emit",
            "unknown-examples-item",
            "removed-app-modes",
            "removed-app-icon",
            "removed-rule-modes",
            "removed-emit-item",
            "removed-emit-channel",
            "unsupported-schema",
            "min-engine-too-new",
            "too-many-apps",
            "too-many-rules",
            "empty-rules",
            "duplicate-rule-id-pack",
            "duplicate-scene-id",
            "rule-scene-unresolved-builtin-without-declaration",
            "rule-scene-wrong-app",
            "version-null-reject",
            "version-empty-object-reject",
            "version-negative-code-reject",
            "version-min-gt-max-reject",
            "when-empty-object-ok",
            "pagekind-invalid-reject",
            "condition-text-and-pair-reject",
            "extract-take-invalid-enum",
            "extract-take-non-string",
            "extract-label-non-string",
            "extract-now-take-forbidden",
            "extract-null-reject",
            "emit-type-dynamic-reject",
            "emit-type-literal-ok",
            "emit-template-unclosed",
            "emit-template-unknown-var",
            "emit-template-var-without-extract",
            "emit-template-whitespace-reject",
            "emit-template-optional-var",
            "emit-template-now-optional-reject",
            "emit-template-extra-close",
            "emit-template-literal-spaces-ok",
            "examples-object-ok",
            "examples-unknown-field-reject",
            "control-char-any-string-reject",
            "overlong-name-reject-no-truncate",
            "url-outer-space-reject",
            "label-trim-store",
            "order-unknown-before-schema",
            "order-schema-before-missing-id",
            "order-app0-before-app1",
            "order-unknown-before-missing-required",
            "number-leading-zero-reject",
            "number-negative-leading-zero-reject",
            "number-negative-zero-ok",
            "number-plus-reject",
            "number-1-0-ok",
            "order-top-author-before-supporturi",
            "emit-template-empty-string-reject",
        ];
        let mut seen: Vec<String> = Vec::new();
        for (idx, case) in cases.iter().enumerate() {
            let id = case
                .get("id")
                .and_then(JsonValue::as_str)
                .unwrap_or_else(|| panic!("case {idx} id"));
            assert!(!seen.iter().any(|x| x == id), "duplicate id {id}");
            seen.push(id.to_string());
            let input_b64 = case
                .get("inputBase64")
                .and_then(JsonValue::as_str)
                .unwrap_or_else(|| panic!("{id}: inputBase64"));
            let input = decode_base64(input_b64);
            let expect = case.get("expect").expect("expect");
            let expect_ok = expect
                .get("ok")
                .and_then(JsonValue::as_bool)
                .unwrap_or_else(|| panic!("{id}: expect.ok"));
            let expect_code = match expect.get("code") {
                Some(JsonValue::Null) | None => None,
                Some(JsonValue::String(s)) => Some(s.clone()),
                _ => panic!("{id}: expect.code type"),
            };
            let expect_field = match expect.get("field") {
                Some(JsonValue::String(s)) => Some(s.clone()),
                _ => None,
            };
            let actual: Result<(), (String, Option<String>)> =
                match v1json::parse_raw(&input, v1json::MAX_JSON_BYTES) {
                    Err(e) => Err((v1json::public_code(e.code).to_string(), None)),
                    Ok(value) => match compile_pack(&value) {
                        Ok(_) => Ok(()),
                        Err(e) => Err((e.code.to_string(), e.field)),
                    },
                };
            match actual {
                Ok(()) => {
                    assert!(expect_ok, "{id}: expected error {:?}", expect_code);
                    assert!(expect_code.is_none(), "{id}: ok expects code null");
                }
                Err((code, field)) => {
                    assert!(!expect_ok, "{id}: expected ok but got {code} ({field:?})");
                    assert_eq!(
                        Some(code.as_str()),
                        expect_code.as_deref(),
                        "{id}: code mismatch"
                    );
                    if let Some(expected_field) = expect_field {
                        assert_eq!(
                            field.as_deref(),
                            Some(expected_field.as_str()),
                            "{id}: field"
                        );
                    }
                }
            }
        }
        for id in required {
            assert!(seen.iter().any(|x| x == id), "missing required id {id}");
        }
    }
}
