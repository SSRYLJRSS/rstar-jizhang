//! v1 订阅规则包：校验、编译与三模式子集求值（ADR-0082 / ADR-0084）。
//!
//! 零依赖纯数据/纯函数；严格 JSON 由 [`crate::v1json`] 产出 AST。校验按冻结规范 §3
//! 固定字段顺序与错误码执行：未知键按输入文档顺序优先拒绝，随后逐字段短路，最后跨字段
//! 关系；超长不截断、出现即受限。`V1RulePack` 只承载运行时求值所需字段；
//! `updateUrl`/`checkUpdateUrl`/`author`/`supportUri` 等元数据留在 wrapper 原始 `pack`
//! 中由 Dart 读取。

use rstar_core::{BillKind, DraftBill, TimestampMs};
use sha2::{Digest, Sha256};

use crate::catalog::{self, RuleMode, SceneId};
use crate::overrides::Overrides;
use crate::v1json::JsonValue;
use crate::{PageInput, PageKind, VersionInfo};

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
    /// 已编译的 v2 规则包（仅 `schema == 2` 时为 `Some`；v1 恒为 `None`）。
    pub v2: Option<Box<crate::v2compile::V2CompiledPack>>,
}

impl V1RulePack {
    /// 从已编译的 v2 规则包构造封套元数据包装。
    pub fn from_v2(v2: crate::v2compile::V2CompiledPack) -> Self {
        let apps = v2
            .apps
            .iter()
            .map(|a| V1AppRule {
                package_names: a.package_names.clone(),
                name: a.name.clone(),
                scenes: a
                    .scenes
                    .iter()
                    .map(|s| V1Scene {
                        id: s.id.clone(),
                        name: s.name.clone(),
                        name_en: s.name_en.clone(),
                        aliases: s.aliases.clone(),
                    })
                    .collect(),
                rules: a
                    .rules
                    .iter()
                    .map(|r| {
                        let version_group_id = version_constraint_id(&r.version);
                        V1Rule {
                            id: r.id.clone(),
                            name: r.name.clone(),
                            mode: r.mode,
                            scene: r.scene.clone(),
                            version: r.version.clone(),
                            version_group_id,
                            when: V1When::default(),
                            extract: V1Extract::default(),
                            emit: V1Emit::default(),
                        }
                    })
                    .collect(),
            })
            .collect();
        Self {
            schema: v2.schema,
            id: v2.id.clone(),
            name: v2.name.clone(),
            version: v2.version,
            min_engine: v2.min_engine,
            apps,
            v2: Some(Box::new(v2)),
        }
    }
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
    /// 编译期缓存的版本组 id（sha256(canonical)）。
    pub version_group_id: String,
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

    /// 统一 kind 优先级（§5.1）：names_any→`names`；prefix→`prefix`；codes/exclude→`codes`；否则`none`。
    pub fn kind(&self) -> &'static str {
        if !self.names_any.is_empty() {
            "names"
        } else if self.prefix.is_some() {
            "prefix"
        } else if self.needs_code() {
            "codes"
        } else {
            "none"
        }
    }

    /// 版本前缀原文。
    pub fn prefix(&self) -> Option<&str> {
        self.prefix.as_deref()
    }

    /// 是否声明了需要的 name 证据条件。
    pub fn needs_name(&self) -> bool {
        !self.names_any.is_empty() || self.prefix.is_some()
    }

    /// 是否声明了需要的 code 证据条件。
    pub fn needs_code(&self) -> bool {
        self.codes_min.is_some()
            || self.codes_max.is_some()
            || !self.codes_any.is_empty()
            || !self.exclude_codes.is_empty()
    }

    /// 自动组匹配（§5.2）：所有已声明条件 AND；缺对应证据即不匹配；none 总匹配。
    pub fn matches_version(&self, version: &VersionInfo<'_>) -> bool {
        if self.is_any() {
            return true;
        }
        let name = name_evidence(version);
        let code = code_evidence(version);
        if !self.names_any.is_empty() {
            let Some(value) = name else {
                return false;
            };
            if !self.names_any.iter().any(|item| item == value) {
                return false;
            }
        }
        if let Some(prefix) = self.prefix.as_deref() {
            let Some(value) = name else {
                return false;
            };
            if !value.starts_with(prefix) {
                return false;
            }
        }
        if let Some(min) = self.codes_min {
            let Some(value) = code else {
                return false;
            };
            if value < min {
                return false;
            }
        }
        if let Some(max) = self.codes_max {
            let Some(value) = code else {
                return false;
            };
            if value > max {
                return false;
            }
        }
        if !self.codes_any.is_empty() {
            let Some(value) = code else {
                return false;
            };
            if !self.codes_any.contains(&value) {
                return false;
            }
        }
        if !self.exclude_codes.is_empty() {
            let Some(value) = code else {
                return false;
            };
            if self.exclude_codes.contains(&value) {
                return false;
            }
        }
        true
    }

    /// 是否存在已声明约束因缺对应证据而未能参与自动匹配（§4.9 `version_unknown`）。
    pub fn missing_evidence(&self, version: &VersionInfo<'_>) -> bool {
        (self.needs_name() && name_evidence(version).is_none())
            || (self.needs_code() && code_evidence(version).is_none())
    }

    /// 是否满足给定 versionName（无 versionCode 输入；兼容旧调用）。
    pub fn matches_name(&self, version_name: Option<&str>) -> bool {
        self.matches_version(&VersionInfo {
            name: version_name,
            code: None,
        })
    }
}

fn name_evidence<'a>(version: &VersionInfo<'a>) -> Option<&'a str> {
    version
        .name
        .map(ascii_trim)
        .filter(|value| !value.is_empty())
}

fn code_evidence(version: &VersionInfo<'_>) -> Option<i64> {
    version.code.filter(|value| *value >= 0)
}

fn json_escape_minimal(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for c in s.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            _ => out.push(c),
        }
    }
    out
}

fn canonical_opt_i64(value: Option<i64>) -> String {
    match value {
        Some(n) => n.to_string(),
        None => "null".to_string(),
    }
}

fn canonical_opt_str(value: Option<&str>) -> String {
    match value {
        Some(s) => format!("\"{}\"", json_escape_minimal(s)),
        None => "null".to_string(),
    }
}

/// 版本组 canonical JSON（§5.1）：固定键序、无空白、数值升序、names UTF-8 字节序、最小转义。
pub fn canonical_version_constraint(c: &V1VersionConstraint) -> String {
    let mut codes_any = c.codes_any.clone();
    codes_any.sort_unstable();
    let mut exclude = c.exclude_codes.clone();
    exclude.sort_unstable();
    let mut names = c.names_any.clone();
    names.sort_by(|a, b| a.as_bytes().cmp(b.as_bytes()));
    let codes_any_text = codes_any
        .iter()
        .map(|n| n.to_string())
        .collect::<Vec<_>>()
        .join(",");
    let exclude_text = exclude
        .iter()
        .map(|n| n.to_string())
        .collect::<Vec<_>>()
        .join(",");
    let names_text = names
        .iter()
        .map(|s| format!("\"{}\"", json_escape_minimal(s)))
        .collect::<Vec<_>>()
        .join(",");
    format!(
        "{{\"codesAny\":[{}],\"codesMax\":{},\"codesMin\":{},\"excludeCodes\":[{}],\"namesAny\":[{}],\"prefix\":{}}}",
        codes_any_text,
        canonical_opt_i64(c.codes_max),
        canonical_opt_i64(c.codes_min),
        exclude_text,
        names_text,
        canonical_opt_str(c.prefix.as_deref())
    )
}

/// 组 id = sha256(canonical).hex（64 位小写）。
pub fn version_constraint_id(c: &V1VersionConstraint) -> String {
    let canonical = canonical_version_constraint(c);
    let digest = Sha256::digest(canonical.as_bytes());
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(64);
    for byte in digest {
        out.push(HEX[(byte >> 4) as usize] as char);
        out.push(HEX[(byte & 0x0f) as usize] as char);
    }
    out
}

/// 编译后版本组（同一 App 内规范化约束相同的规则集合）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct V1VersionGroup {
    /// 组 id（canonical sha256）。
    pub id: String,
    /// 规范化版本约束。
    pub constraint: V1VersionConstraint,
    /// 组内最早声明索引。
    pub first_index: usize,
    /// 组内全部规则数（跨模式）。
    pub rule_count: u32,
    /// 组内规则索引（升序声明顺序）。
    pub rule_indices: Vec<usize>,
}

fn group_tier(c: &V1VersionConstraint) -> u8 {
    if !c.names_any.is_empty() {
        1
    } else if c.prefix.is_some() {
        2
    } else if c.needs_code() {
        3
    } else {
        4
    }
}

/// 按自动优先级排序版本组：tier1 names_any→tier2 prefix(标量长度降序)→tier3 codes/exclude→tier4 none；
/// 同 tier 按 first_index 升序。
pub fn version_groups(app: &V1AppRule) -> Vec<V1VersionGroup> {
    let mut groups: Vec<V1VersionGroup> = Vec::new();
    for (index, rule) in app.rules.iter().enumerate() {
        if let Some(group) = groups
            .iter_mut()
            .find(|group| group.id == rule.version_group_id)
        {
            group.rule_count += 1;
            group.rule_indices.push(index);
        } else {
            groups.push(V1VersionGroup {
                id: rule.version_group_id.clone(),
                constraint: rule.version.clone(),
                first_index: index,
                rule_count: 1,
                rule_indices: vec![index],
            });
        }
    }
    groups.sort_by(|a, b| {
        let tier_a = group_tier(&a.constraint);
        let tier_b = group_tier(&b.constraint);
        if tier_a != tier_b {
            return tier_a.cmp(&tier_b);
        }
        if tier_a == 2 {
            let len_a = a
                .constraint
                .prefix
                .as_deref()
                .map(|p| p.chars().count())
                .unwrap_or(0);
            let len_b = b
                .constraint
                .prefix
                .as_deref()
                .map(|p| p.chars().count())
                .unwrap_or(0);
            if len_a != len_b {
                return len_b.cmp(&len_a);
            }
        }
        a.first_index.cmp(&b.first_index)
    });
    groups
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
    /// OCR 币种（规范化大写；缺失/模板空为 None，由 OCR 层按 CNY 处理）。
    pub currency: Option<String>,
    /// 净化后的订单号（`sanitize_v1_order_id` 结果）。
    pub order_id: Option<String>,
    /// 版本未知诊断（§4.9 收窄语义）。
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

/// 编译严格 JSON AST 为 `V1RulePack`（按 `schema` 分派：`2` 走 v2 校验编译，其余走 v1 原路径）。
pub fn compile_pack(root: &JsonValue) -> Result<V1RulePack, V1RuleError> {
    if root.as_object().is_some_and(|entries| {
        entries
            .iter()
            .any(|(k, v)| k == "schema" && v.as_i64() == Some(2))
    }) {
        let v2 = crate::v2compile::compile_v2_pack(root)?;
        return Ok(V1RulePack::from_v2(v2));
    }
    compile_pack_v1_legacy(root)
}

/// 旧版 v1 解析器入口（不做 schema2 分派；保留原首错顺序供旧客户端拒码向量校验）。
pub fn compile_pack_v1_legacy(root: &JsonValue) -> Result<V1RulePack, V1RuleError> {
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
        v2: None,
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

    let version_group_id = version_constraint_id(&version);
    Ok(V1Rule {
        id: id.to_string(),
        name,
        mode,
        scene: scene.to_string(),
        version,
        version_group_id,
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

/// 判断 v2 规则包是否存在匹配运行时包名且含指定模式规则的 App（ADR-0103）。
///
/// 无关 pack 或当前模式无规则时返回 `false`，跳过 v2 专属阶段 1/2 闸门以免阻断后续 v1/builtin。
pub(crate) fn has_applicable_v2_rule(
    pack: &crate::v2compile::V2CompiledPack,
    pkg: &str,
    mode: RuleMode,
) -> bool {
    pack.apps.iter().any(|app| {
        app.package_names
            .iter()
            .any(|spec| package_matches(spec, pkg))
            && app.rules.iter().any(|r| r.mode == mode)
    })
}

/// a11y 候选求值（按订阅顺序由调用方循环）。
pub fn eval_a11y(
    pack: &V1RulePack,
    input: &PageInput<'_>,
    overrides: &Overrides,
) -> Option<V1EvalResult> {
    if pack.v2.is_some() {
        return None;
    }
    let texts: Vec<String> = input.texts.to_vec();
    match eval_pack_mode(
        pack,
        input.package,
        Some(input.activity),
        &texts,
        RuleMode::A11y,
        input.now_ms,
        input.version,
        overrides,
    ) {
        V1PackEval::Matched(result) => Some(*result),
        _ => None,
    }
}

/// 通知候选求值。
pub fn eval_notification(
    pack: &V1RulePack,
    package: &str,
    texts: &[String],
    now_ms: TimestampMs,
    version: VersionInfo<'_>,
    overrides: &Overrides,
) -> Option<V1EvalResult> {
    if pack.v2.is_some() {
        return None;
    }
    match eval_pack_mode(
        pack,
        package,
        None,
        texts,
        RuleMode::Notice,
        now_ms,
        version,
        overrides,
    ) {
        V1PackEval::Matched(result) => Some(*result),
        _ => None,
    }
}

/// OCR 候选求值（订阅规则）：按 `(top, left)` 稳定排序后与 a11y/notice 共用求值。
pub fn eval_ocr(
    pack: &V1RulePack,
    input: &crate::ocr::OcrInput<'_>,
    overrides: &Overrides,
) -> Option<V1EvalResult> {
    if pack.v2.is_some() {
        return None;
    }
    let mut ordered: Vec<&crate::ocr::OcrLine> = input.lines.iter().collect();
    ordered.sort_by_key(|line| (line.top, line.left));
    let texts: Vec<String> = ordered.iter().map(|line| line.text.clone()).collect();
    match eval_pack_mode(
        pack,
        input.package,
        None,
        &texts,
        RuleMode::Ocr,
        input.now_ms,
        input.version,
        overrides,
    ) {
        V1PackEval::Matched(result) => Some(*result),
        _ => None,
    }
}

/// 单条规则被评估但未产出时的失败阶段（供模拟器 reason 分类）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum V1EvalReason {
    /// `when` 条件不满足。
    ConditionFailed,
    /// `extract` 非 optional 字段失败。
    ExtractFailed,
    /// `emit.amount` 模板解析失败/结果空串。
    TemplateFailed,
    /// `emit.amount` 金额解析失败或 ≤0。
    AmountInvalid,
}

impl V1EvalReason {
    /// 模拟向量 reason token。
    pub fn as_str(self) -> &'static str {
        match self {
            V1EvalReason::ConditionFailed => "condition_failed",
            V1EvalReason::ExtractFailed => "extract_failed",
            V1EvalReason::TemplateFailed => "template_failed",
            V1EvalReason::AmountInvalid => "amount_invalid",
        }
    }
}

/// 失败评估的命中上下文。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct V1EvalFailure {
    /// 包 id。
    pub pack_id: String,
    /// 最后评估规则 id。
    pub rule_id: String,
    /// 最后评估规则场景。
    pub scene_id: SceneId,
    /// 最后评估规则页面类型。
    pub page: PageKind,
    /// 失败阶段。
    pub reason: V1EvalReason,
}

/// 单个订阅包在指定模式下的求值结果。
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum V1PackEval {
    /// 产出合法草稿（覆盖阻断由调用方判定）。
    Matched(Box<V1EvalResult>),
    /// 手动组当前模式无规则（本包无结果，不回退自动组）。
    ManualGroupMissingForMode,
    /// 手动组当前模式规则全部失败。
    ManualGroupNoDraft(V1EvalFailure),
    /// 自动/忽略版本路径尝过规则但全部失败。
    RuleFailed(V1EvalFailure),
    /// 自动路径无匹配组/无候选规则。
    VersionNotMatched,
    /// 包内无 App 匹配该包名。
    PackNoMatch,
}

fn rule_page(rule: &V1Rule) -> PageKind {
    if let Some(page) = rule.when.page_kind {
        return page;
    }
    match rule.emit.kind.as_str() {
        "expense" => PageKind::PaySuccess,
        "income" => PageKind::ReceiveSuccess,
        "transfer" => PageKind::TransferSuccess,
        _ => PageKind::Unknown,
    }
}

fn make_failure(pack: &V1RulePack, rule: &V1Rule, reason: V1EvalReason) -> V1EvalFailure {
    V1EvalFailure {
        pack_id: pack.id.clone(),
        rule_id: rule.id.clone(),
        scene_id: SceneId::from_scene_str(&rule.scene),
        page: rule_page(rule),
        reason,
    }
}

fn eval_rule(
    pack: &V1RulePack,
    rule: &V1Rule,
    activity: Option<&str>,
    texts: &[String],
    now_ms: TimestampMs,
) -> Result<V1EvalResult, V1EvalReason> {
    if !run_when(&rule.when, activity, texts) {
        return Err(V1EvalReason::ConditionFailed);
    }
    build_result(pack, rule, &rule.extract, &rule.emit, texts, now_ms)
}

/// 对一个订阅包按 §5.2 真值表（ignore/手动/stale/自动）求值；供运行时与模拟向量共用。
#[allow(clippy::too_many_arguments)]
pub fn eval_pack_mode(
    pack: &V1RulePack,
    package: &str,
    activity: Option<&str>,
    texts: &[String],
    mode: RuleMode,
    now_ms: TimestampMs,
    version: VersionInfo<'_>,
    overrides: &Overrides,
) -> V1PackEval {
    let ignore_version = overrides.ignore_version(package);
    let mut matched_any_app = false;
    let mut last: Option<V1PackEval> = None;
    for (app_index, app) in pack.apps.iter().enumerate() {
        if !app
            .package_names
            .iter()
            .any(|spec| package_matches(spec, package))
        {
            continue;
        }
        matched_any_app = true;
        let app_key = format!("sub:{}:{}", pack.id, app_index);
        let groups = version_groups(app);
        let stored = overrides.version_group_scoped(&app_key);
        let manual_group = stored.and_then(|id| groups.iter().find(|group| group.id == id));

        if ignore_version {
            let mut any_rule = false;
            let mut last_fail: Option<V1EvalFailure> = None;
            for rule in &app.rules {
                if rule.mode != mode {
                    continue;
                }
                any_rule = true;
                match eval_rule(pack, rule, activity, texts, now_ms) {
                    Ok(mut result) => {
                        result.version_unknown = false;
                        return V1PackEval::Matched(Box::new(result));
                    }
                    Err(reason) => last_fail = Some(make_failure(pack, rule, reason)),
                }
            }
            if let Some(failure) = last_fail {
                last = Some(V1PackEval::RuleFailed(failure));
            } else if !any_rule {
                last = Some(V1PackEval::VersionNotMatched);
            }
            continue;
        }

        if let Some(group) = manual_group {
            let mut any_rule = false;
            let mut last_fail: Option<V1EvalFailure> = None;
            for index in &group.rule_indices {
                let rule = &app.rules[*index];
                if rule.mode != mode {
                    continue;
                }
                any_rule = true;
                match eval_rule(pack, rule, activity, texts, now_ms) {
                    Ok(mut result) => {
                        result.version_unknown = false;
                        return V1PackEval::Matched(Box::new(result));
                    }
                    Err(reason) => last_fail = Some(make_failure(pack, rule, reason)),
                }
            }
            if !any_rule {
                return V1PackEval::ManualGroupMissingForMode;
            }
            if let Some(failure) = last_fail {
                return V1PackEval::ManualGroupNoDraft(failure);
            }
            return V1PackEval::ManualGroupMissingForMode;
        }

        // 无有效手动（无存储或 stale）：自动评估；未知版本只可能匹配 none 组。
        let candidate_groups: Vec<&V1VersionGroup> = groups
            .iter()
            .filter(|group| {
                group
                    .rule_indices
                    .iter()
                    .any(|index| app.rules[*index].mode == mode)
            })
            .collect();
        if candidate_groups.is_empty() {
            last = Some(V1PackEval::VersionNotMatched);
            continue;
        }
        let matching_groups: Vec<&V1VersionGroup> = candidate_groups
            .iter()
            .copied()
            .filter(|group| group.constraint.matches_version(&version))
            .collect();
        if matching_groups.is_empty() {
            last = Some(V1PackEval::VersionNotMatched);
            continue;
        }
        let missing_evidence = candidate_groups
            .iter()
            .any(|group| !group.constraint.is_any() && group.constraint.missing_evidence(&version));
        let mut last_fail: Option<V1EvalFailure> = None;
        for group in matching_groups {
            let none_group = group.constraint.is_any();
            for index in &group.rule_indices {
                let rule = &app.rules[*index];
                if rule.mode != mode {
                    continue;
                }
                match eval_rule(pack, rule, activity, texts, now_ms) {
                    Ok(mut result) => {
                        result.version_unknown = none_group && missing_evidence;
                        return V1PackEval::Matched(Box::new(result));
                    }
                    Err(reason) => last_fail = Some(make_failure(pack, rule, reason)),
                }
            }
        }
        if let Some(failure) = last_fail {
            last = Some(V1PackEval::RuleFailed(failure));
        } else {
            last = Some(V1PackEval::VersionNotMatched);
        }
    }
    if !matched_any_app {
        return V1PackEval::PackNoMatch;
    }
    last.unwrap_or(V1PackEval::VersionNotMatched)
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

fn next_nonempty_trimmed(texts: &[String], start: usize) -> Option<String> {
    texts
        .iter()
        .skip(start)
        .map(|s| ascii_trim(s))
        .find(|s| !s.is_empty())
        .map(|s| s.to_string())
}

fn strip_label_prefix(mut s: &str) -> &str {
    loop {
        let next = s.trim_start_matches(|c: char| c == ':' || c == '：' || is_ascii_ws(c));
        if next.len() == s.len() {
            return next;
        }
        s = next;
    }
}

/// label/pair 取值算法（§4.3）：ASCII trim、整行==label 终止、余串去分隔符后立即返回。
pub fn label_value(texts: &[String], label: &str, take: &str) -> Option<String> {
    let label = ascii_trim(label);
    if label.is_empty() {
        return None;
    }
    for (idx, text) in texts.iter().enumerate() {
        let trimmed = ascii_trim(text);
        if trimmed.is_empty() {
            continue;
        }
        if trimmed == label {
            if take == "sameLine" {
                return None;
            }
            return next_nonempty_trimmed(texts, idx + 1);
        }
        if let Some(pos) = text.find(label) {
            let after = &text[pos + label.len()..];
            let rest = strip_label_prefix(ascii_trim(after));
            if !rest.is_empty() {
                return Some(rest.to_string());
            }
            if take == "sameLine" {
                return None;
            }
            return next_nonempty_trimmed(texts, idx + 1);
        }
    }
    None
}

fn parse_i64_ascii(s: &str) -> Option<i64> {
    if s.is_empty() {
        return None;
    }
    s.parse::<i64>().ok()
}

/// v1 金额解析（§4.5）：ASCII trim；可选 +/-；整数部≥1 位；可选小数；checked i64；第三位≥5进分。
pub fn parse_v1_amount(raw: &str) -> Option<i64> {
    let text = ascii_trim(raw);
    let bytes = text.as_bytes();
    let mut index = 0usize;
    let mut negative = false;
    if let Some(&b) = bytes.first() {
        if b == b'+' || b == b'-' {
            negative = b == b'-';
            index = 1;
        }
    }
    let int_start = index;
    let mut int_part: i64 = 0;
    while index < bytes.len() && bytes[index].is_ascii_digit() {
        int_part = int_part
            .checked_mul(10)?
            .checked_add(i64::from(bytes[index] - b'0'))?;
        index += 1;
    }
    if index == int_start {
        return None;
    }
    let mut frac: Vec<u8> = Vec::new();
    if index < bytes.len() {
        if bytes[index] != b'.' {
            return None;
        }
        index += 1;
        while index < bytes.len() && bytes[index].is_ascii_digit() {
            frac.push(bytes[index] - b'0');
            index += 1;
        }
        if index != bytes.len() {
            return None;
        }
    }
    let tens = frac.first().copied().unwrap_or(0);
    let units = frac.get(1).copied().unwrap_or(0);
    let mut cents = int_part
        .checked_mul(100)?
        .checked_add(i64::from(tens) * 10 + i64::from(units))?;
    if frac.get(2).copied().unwrap_or(0) >= 5 {
        cents = cents.checked_add(1)?;
    }
    if negative {
        cents.checked_neg()
    } else {
        Some(cents)
    }
}

fn format_cents_decimal(cents: i64) -> String {
    let sign = if cents < 0 { "-" } else { "" };
    let abs = cents.unsigned_abs();
    format!("{sign}{}.{:02}", abs / 100, abs % 100)
}

fn is_leap_year(year: i64) -> bool {
    year % 400 == 0 || (year % 4 == 0 && year % 100 != 0)
}

fn days_in_month(year: i64, month: i64) -> i64 {
    match month {
        1 | 3 | 5 | 7 | 8 | 10 | 12 => 31,
        4 | 6 | 9 | 11 => 30,
        2 => {
            if is_leap_year(year) {
                29
            } else {
                28
            }
        }
        _ => 0,
    }
}

fn parse_digit_slice(bytes: &[u8]) -> Option<i64> {
    let mut value = 0i64;
    for &byte in bytes {
        if !byte.is_ascii_digit() {
            return None;
        }
        value = value.checked_mul(10)?.checked_add(i64::from(byte - b'0'))?;
    }
    Some(value)
}

/// v1 时间解析（§4.6）：整串 i64（直接毫秒）否则严格 `YYYY-MM-DD HH:MM:SS` 按 UTC+8 减 8h。
pub fn parse_epoch_ms(raw: &str) -> Option<i64> {
    let text = ascii_trim(raw);
    if text.is_empty() {
        return None;
    }
    if let Some(value) = parse_i64_ascii(text) {
        return Some(value);
    }
    let bytes = text.as_bytes();
    if bytes.len() != 19
        || bytes[4] != b'-'
        || bytes[7] != b'-'
        || bytes[10] != b' '
        || bytes[13] != b':'
        || bytes[16] != b':'
    {
        return None;
    }
    let year = parse_digit_slice(&bytes[0..4])?;
    let month = parse_digit_slice(&bytes[5..7])?;
    let day = parse_digit_slice(&bytes[8..10])?;
    let hour = parse_digit_slice(&bytes[11..13])?;
    let minute = parse_digit_slice(&bytes[14..16])?;
    let second = parse_digit_slice(&bytes[17..19])?;
    if !(1..=12).contains(&month)
        || day < 1
        || day > days_in_month(year, month)
        || hour > 23
        || minute > 59
        || second > 59
    {
        return None;
    }
    let y = if month <= 2 { year - 1 } else { year };
    let era = (if y >= 0 { y } else { y - 399 }) / 400;
    let yoe = y - era * 400;
    let mp = month + if month > 2 { -3 } else { 9 };
    let doy = (153 * mp + 2) / 5 + day - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    let days = era
        .checked_mul(146_097)?
        .checked_add(doe)?
        .checked_sub(719_468)?;
    let secs_of_day = hour
        .checked_mul(3600)?
        .checked_add(minute.checked_mul(60)?)?
        .checked_add(second)?;
    days.checked_mul(86_400_000)?
        .checked_add(secs_of_day.checked_mul(1000)?)?
        .checked_sub(8 * 3_600_000)
}

/// v1 订单号净化（§4.8）：ASCII trim；空→None；1..128 且仅 `[A-Za-z0-9._:-]`。
pub fn sanitize_v1_order_id(raw: &str) -> Option<String> {
    let trimmed = ascii_trim(raw);
    if trimmed.is_empty() || trimmed.len() > 128 {
        return None;
    }
    if !trimmed
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b':' | b'-'))
    {
        return None;
    }
    Some(trimmed.to_string())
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
    let normalized = match (raw.as_deref(), field.value_type.as_str()) {
        (None, _) => None,
        (Some(value), "string") => {
            if value.is_empty() {
                None
            } else {
                Some(value.to_string())
            }
        }
        (Some(value), "int") => {
            let trimmed = ascii_trim(value);
            if trimmed.is_empty() {
                None
            } else {
                parse_i64_ascii(trimmed).map(|n| n.to_string())
            }
        }
        (Some(value), "decimal") => parse_v1_amount(value).map(format_cents_decimal),
        (Some(value), "epochMs") => parse_epoch_ms(value).map(|n| n.to_string()),
        (Some(value), _) => {
            if value.is_empty() {
                None
            } else {
                Some(value.to_string())
            }
        }
    };
    match normalized {
        Some(value) if !value.is_empty() => Ok(Some(value)),
        _ if field.optional => Ok(None),
        _ => Err(()),
    }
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
        let end = after.find('}')?;
        let token = &after[..end];
        rest = &after[end + 1..];
        if token == "now" {
            out.push_str(&now_ms.to_string());
            continue;
        }
        let (name, optional) = match token.strip_suffix('?') {
            Some(name) => (name, true),
            None => (token, false),
        };
        let found = vars.iter().find(|(key, _)| key == name);
        match found {
            Some((_, Some(value))) => out.push_str(value),
            Some((_, None)) if optional => {}
            _ => return None,
        }
    }
    out.push_str(rest);
    if out.is_empty() {
        None
    } else {
        Some(out)
    }
}

fn var_value(vars: &[(String, Option<String>)], key: &str) -> Option<String> {
    vars.iter()
        .find(|(name, _)| name == key)
        .and_then(|(_, value)| value.clone())
}

fn nonempty(value: Option<String>) -> Option<String> {
    value.filter(|s| !s.is_empty())
}

#[allow(clippy::too_many_arguments)]
fn build_result(
    pack: &V1RulePack,
    rule: &V1Rule,
    extract: &V1Extract,
    emit: &V1Emit,
    texts: &[String],
    now_ms: TimestampMs,
) -> Result<V1EvalResult, V1EvalReason> {
    let mut vars: Vec<(String, Option<String>)> = Vec::new();
    let fields: [(&str, &Option<V1ExtractField>); 7] = [
        ("amount", &extract.amount),
        ("merchant", &extract.merchant),
        ("orderId", &extract.order_id),
        ("time", &extract.time),
        ("account", &extract.account),
        ("accountTo", &extract.account_to),
        ("note", &extract.note),
    ];
    for (name, field) in fields {
        let value = match field {
            Some(field) => {
                extract_value(field, texts, now_ms).map_err(|_| V1EvalReason::ExtractFailed)?
            }
            None => None,
        };
        vars.push((name.to_string(), value));
    }

    let kind = match emit.kind.as_str() {
        "expense" => BillKind::Expense,
        "income" => BillKind::Income,
        "transfer" => BillKind::Transfer,
        _ => return Err(V1EvalReason::TemplateFailed),
    };
    let amount_text =
        resolve_template(&emit.amount, &vars, now_ms).ok_or(V1EvalReason::TemplateFailed)?;
    let amount = parse_v1_amount(&amount_text).ok_or(V1EvalReason::AmountInvalid)?;
    if amount <= 0 {
        return Err(V1EvalReason::AmountInvalid);
    }
    let time_ms = match emit
        .time
        .as_deref()
        .and_then(|t| resolve_template(t, &vars, now_ms))
    {
        Some(value) => {
            let trimmed = ascii_trim(&value);
            if trimmed.is_empty() || trimmed == "now" {
                now_ms
            } else {
                parse_epoch_ms(trimmed).unwrap_or(now_ms)
            }
        }
        None => now_ms,
    };
    let emit_merchant_raw = nonempty(
        emit.merchant
            .as_deref()
            .and_then(|t| resolve_template(t, &vars, now_ms)),
    );
    let extract_merchant = var_value(&vars, "merchant");
    let emit_note_raw = nonempty(
        emit.note
            .as_deref()
            .and_then(|t| resolve_template(t, &vars, now_ms)),
    );
    let extract_note = var_value(&vars, "note");
    let merchant = emit_merchant_raw
        .clone()
        .or_else(|| extract_merchant.clone());
    let note = emit_note_raw
        .or(extract_note)
        .or(emit_merchant_raw)
        .or(extract_merchant)
        .unwrap_or_default();
    let account_name = nonempty(
        emit.account_from
            .as_deref()
            .and_then(|t| resolve_template(t, &vars, now_ms)),
    )
    .or_else(|| var_value(&vars, "account"));
    let target_account_name = nonempty(
        emit.account_to
            .as_deref()
            .and_then(|t| resolve_template(t, &vars, now_ms)),
    )
    .or_else(|| var_value(&vars, "accountTo"));
    let category_name = nonempty(
        emit.category_hint
            .as_deref()
            .and_then(|t| resolve_template(t, &vars, now_ms)),
    );
    let raw_order_id = nonempty(
        emit.order_id
            .as_deref()
            .and_then(|t| resolve_template(t, &vars, now_ms)),
    )
    .or_else(|| var_value(&vars, "orderId"));
    let order_id = raw_order_id.and_then(|value| sanitize_v1_order_id(&value));
    let currency = match emit.currency.as_deref() {
        Some(template) => match resolve_template(template, &vars, now_ms) {
            Some(raw) if !raw.is_empty() => Some(ascii_trim(&raw).to_ascii_uppercase()),
            _ => None,
        },
        None => None,
    };
    let page = rule_page(rule);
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
    .map_err(|_| V1EvalReason::AmountInvalid)?;
    Ok(V1EvalResult {
        pack_id: pack.id.clone(),
        rule_id: rule.id.clone(),
        scene_id: SceneId::from_scene_str(&rule.scene),
        page,
        draft,
        account_name,
        target_account_name,
        category_name,
        merchant,
        currency,
        order_id,
        version_unknown: false,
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
                base.replace(r#""schema": 1"#, r#""schema": 3"#),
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
        // 1.0 的数学值为 i64 1，应接受；2 在旧 v1 解析器中报 unsupported_schema，在分派入口需 minEngine>=2，3 报 unsupported_schema。
        let one_dot_zero = base.replace(r#""schema": 1"#, r#""schema": 1.0"#);
        assert!(compile_pack(&parse(&one_dot_zero).expect("json")).is_ok());
        let two = base.replace(r#""schema": 1"#, r#""schema": 2"#);
        assert_eq!(
            compile_pack_v1_legacy(&parse(&two).expect("json"))
                .expect_err("legacy unsupported")
                .code,
            "unsupported_schema"
        );
        assert_eq!(
            compile_pack(&parse(&two).expect("json"))
                .expect_err("v2 min_engine_required")
                .code,
            "min_engine_required"
        );
        let three = base.replace(r#""schema": 1"#, r#""schema": 3"#);
        assert_eq!(
            compile_pack(&parse(&three).expect("json"))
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
            version: crate::VersionInfo::default(),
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
            version: crate::VersionInfo::default(),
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
                    Ok(value) => match compile_pack_v1_legacy(&value) {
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

#[cfg(test)]
mod simulate_vector_tests {
    #![allow(clippy::unwrap_used, clippy::expect_used)]
    use super::*;
    use crate::ascii_trim_v1;
    use crate::ocr::OcrLine;
    use crate::overrides::{AppOverride, Overrides, SceneOverride, VersionGroupOverride};
    use crate::v1json::{self, JsonValue};

    const SIMULATE_VECTORS: &str =
        include_str!("../../../docs/rules/test-vectors/simulate-cases.json");

    #[derive(Debug, Clone, PartialEq, Eq)]
    struct SimDraft {
        kind: String,
        amount_cents: i64,
        occurred_at_ms: i64,
        note: String,
        merchant: String,
        account_name: String,
        target_account_name: String,
        category_name: String,
        order_id: Option<String>,
        currency: Option<String>,
    }

    #[derive(Debug, Clone, PartialEq, Eq)]
    struct SimResult {
        matched_pack_id: Option<String>,
        matched_rule_id: Option<String>,
        scene_id: Option<String>,
        page: String,
        blocked: Option<String>,
        version_unknown: bool,
        draft: Option<SimDraft>,
        reason: Option<String>,
    }

    impl SimResult {
        fn empty(reason: &str) -> Self {
            Self {
                matched_pack_id: None,
                matched_rule_id: None,
                scene_id: None,
                page: "None".to_string(),
                blocked: None,
                version_unknown: false,
                draft: None,
                reason: Some(reason.to_string()),
            }
        }
    }

    struct Fixture {
        mode: RuleMode,
        package: String,
        activity: String,
        version_name: String,
        version_code: i64,
        now_ms: i64,
        texts: Vec<String>,
        lines: Vec<OcrLine>,
        ledger_currency: String,
    }

    fn req_str<'a>(value: &'a JsonValue, key: &str) -> &'a str {
        value
            .get(key)
            .and_then(JsonValue::as_str)
            .unwrap_or_else(|| panic!("missing/non-string {key}"))
    }

    fn req_i64(value: &JsonValue, key: &str) -> i64 {
        value
            .get(key)
            .and_then(JsonValue::as_i64)
            .unwrap_or_else(|| panic!("missing/non-int {key}"))
    }

    fn opt_str(value: Option<&JsonValue>) -> Option<String> {
        match value {
            None | Some(JsonValue::Null) => None,
            Some(JsonValue::String(s)) => Some(s.clone()),
            other => panic!("expected string|null, got {other:?}"),
        }
    }

    fn opt_bool(value: Option<&JsonValue>) -> Option<bool> {
        match value {
            None | Some(JsonValue::Null) => None,
            Some(JsonValue::Bool(b)) => Some(*b),
            other => panic!("expected bool|null, got {other:?}"),
        }
    }

    fn page_token(page: PageKind) -> &'static str {
        match page {
            PageKind::PaySuccess => "PaySuccess",
            PageKind::ReceiveSuccess => "ReceiveSuccess",
            PageKind::TransferSuccess => "TransferSuccess",
            PageKind::BillDetail => "BillDetail",
            PageKind::Unknown => "Unknown",
        }
    }

    fn scene_token(scene: &SceneId) -> Option<String> {
        if matches!(scene, SceneId::Unknown) {
            None
        } else {
            Some(scene.as_str().to_string())
        }
    }

    fn parse_mode(mode: &str) -> RuleMode {
        match mode {
            "a11y" => RuleMode::A11y,
            "notice" => RuleMode::Notice,
            "ocr" => RuleMode::Ocr,
            other => panic!("unknown mode {other}"),
        }
    }

    fn parse_fixture(value: &JsonValue) -> Fixture {
        let mode = parse_mode(req_str(value, "mode"));
        let texts = value
            .get("texts")
            .and_then(JsonValue::as_array)
            .unwrap_or(&[])
            .iter()
            .map(|v| v.as_str().expect("fixture text string").to_string())
            .collect::<Vec<_>>();
        let lines = value
            .get("lines")
            .and_then(JsonValue::as_array)
            .unwrap_or(&[])
            .iter()
            .map(|line| OcrLine {
                text: req_str(line, "text").to_string(),
                left: req_i64(line, "left") as i32,
                top: req_i64(line, "top") as i32,
                right: req_i64(line, "right") as i32,
                bottom: req_i64(line, "bottom") as i32,
                conf_permille: req_i64(line, "confPermille") as i32,
            })
            .collect::<Vec<_>>();
        Fixture {
            mode,
            package: req_str(value, "package").to_string(),
            activity: req_str(value, "activity").to_string(),
            version_name: req_str(value, "versionName").to_string(),
            version_code: req_i64(value, "versionCode"),
            now_ms: req_i64(value, "nowMs"),
            texts,
            lines,
            ledger_currency: req_str(value, "ledgerCurrency").to_string(),
        }
    }

    fn parse_overrides(value: Option<&JsonValue>) -> Overrides {
        let mut overrides = Overrides::empty();
        let Some(value) = value else {
            return overrides;
        };
        if matches!(value, JsonValue::Null) {
            return overrides;
        }
        overrides.loaded = true;
        if let Some(list) = value
            .get("ignoreVersionPackages")
            .and_then(JsonValue::as_array)
        {
            for pkg in list {
                overrides.apps.push(AppOverride {
                    pkg_spec: pkg
                        .as_str()
                        .expect("ignoreVersionPackages string")
                        .to_string(),
                    ignore_version: true,
                });
            }
        }
        if let Some(map) = value.get("versionGroups").and_then(JsonValue::as_object) {
            for (app_key, group_id) in map {
                overrides.version_groups.push(VersionGroupOverride {
                    app_key: app_key.clone(),
                    group_id: group_id.as_str().expect("group id string").to_string(),
                });
            }
        }
        if let Some(scenes) = value.get("scenes").and_then(JsonValue::as_object) {
            for (pkg, scene_map) in scenes {
                for (scene_id, entry) in scene_map
                    .as_object()
                    .expect("scenes package object must be object")
                {
                    let enabled = opt_bool(entry.get("enabled"));
                    let modes_off = entry
                        .get("modesOff")
                        .and_then(JsonValue::as_array)
                        .map(|items| {
                            items
                                .iter()
                                .map(|m| parse_mode(m.as_str().expect("modesOff string")))
                                .collect::<Vec<_>>()
                        })
                        .unwrap_or_default();
                    overrides.scenes.push(SceneOverride {
                        pkg_spec: pkg.clone(),
                        scene_id: scene_id.clone(),
                        enabled,
                        modes_off,
                    });
                }
            }
        }
        overrides
    }

    fn draft_sim(result: &V1EvalResult, currency: Option<String>) -> SimDraft {
        SimDraft {
            kind: match result.draft.kind {
                BillKind::Expense => "expense",
                BillKind::Income => "income",
                BillKind::Transfer => "transfer",
            }
            .to_string(),
            amount_cents: result.draft.amount,
            occurred_at_ms: result.draft.occurred_at,
            note: result.draft.note.clone(),
            merchant: result.merchant.clone().unwrap_or_default(),
            account_name: result.account_name.clone().unwrap_or_default(),
            target_account_name: result.target_account_name.clone().unwrap_or_default(),
            category_name: result.category_name.clone().unwrap_or_default(),
            order_id: result.order_id.clone(),
            currency,
        }
    }

    fn failure_sim(failure: &V1EvalFailure, reason: &str) -> SimResult {
        SimResult {
            matched_pack_id: Some(failure.pack_id.clone()),
            matched_rule_id: Some(failure.rule_id.clone()),
            scene_id: scene_token(&failure.scene_id),
            page: page_token(failure.page).to_string(),
            blocked: None,
            version_unknown: false,
            draft: None,
            reason: Some(reason.to_string()),
        }
    }

    fn matched_sim(
        result: &V1EvalResult,
        fixture: &Fixture,
        overrides: &Overrides,
        mode: RuleMode,
    ) -> SimResult {
        let scene = result.scene_id.as_str().to_string();
        let mut sim = SimResult {
            matched_pack_id: Some(result.pack_id.clone()),
            matched_rule_id: Some(result.rule_id.clone()),
            scene_id: scene_token(&result.scene_id),
            page: page_token(result.page).to_string(),
            blocked: None,
            version_unknown: result.version_unknown,
            draft: None,
            reason: None,
        };
        if !overrides.scene_enabled(&fixture.package, &scene) {
            sim.blocked = Some("scene_disabled".to_string());
            return sim;
        }
        if !overrides.mode_enabled(&fixture.package, &scene, mode) {
            sim.blocked = Some("mode_disabled".to_string());
            return sim;
        }
        if mode == RuleMode::Ocr {
            let currency = result.currency.clone().unwrap_or_else(|| "CNY".to_string());
            if !crate::ocr::is_iso_currency_code(&currency) {
                sim.reason = Some("ocr_invalid_currency".to_string());
                return sim;
            }
            if currency != fixture.ledger_currency {
                sim.reason = Some("ocr_currency_mismatch".to_string());
                return sim;
            }
            sim.draft = Some(draft_sim(result, Some(currency)));
            return sim;
        }
        sim.draft = Some(draft_sim(result, None));
        sim
    }

    #[allow(clippy::too_many_arguments)]
    fn eval_packs(
        packs: &[(i64, V1RulePack)],
        fixture: &Fixture,
        activity: Option<&str>,
        texts: &[String],
        mode: RuleMode,
        version: VersionInfo<'_>,
        overrides: &Overrides,
        now_ms: i64,
    ) -> Option<SimResult> {
        let mut last_failure: Option<SimResult> = None;
        let mut last_special: Option<SimResult> = None;
        let mut manual_missing = false;
        for (_, pack) in packs {
            match eval_pack_mode(
                pack,
                &fixture.package,
                activity,
                texts,
                mode,
                now_ms,
                version,
                overrides,
            ) {
                V1PackEval::Matched(result) => {
                    return Some(matched_sim(&result, fixture, overrides, mode));
                }
                V1PackEval::ManualGroupMissingForMode => {
                    manual_missing = true;
                }
                V1PackEval::ManualGroupNoDraft(failure) => {
                    last_failure = Some(failure_sim(&failure, "manual_group_no_draft"));
                }
                V1PackEval::RuleFailed(failure) => {
                    last_failure = Some(failure_sim(&failure, failure.reason.as_str()));
                }
                V1PackEval::VersionNotMatched => {
                    last_special = Some(SimResult::empty("version_not_matched"));
                }
                V1PackEval::PackNoMatch => {}
            }
        }
        if let Some(failure) = last_failure {
            return Some(failure);
        }
        if manual_missing {
            return Some(SimResult::empty("manual_group_missing_for_mode"));
        }
        last_special
    }

    fn pack_supports(packs: &[(i64, V1RulePack)], package: &str) -> bool {
        packs.iter().any(|(_, pack)| {
            pack.apps.iter().any(|app| {
                app.package_names
                    .iter()
                    .any(|spec| package_matches(spec, package))
            })
        })
    }

    fn simulate_case(case: &JsonValue) -> SimResult {
        let packs = case
            .get("packs")
            .and_then(JsonValue::as_array)
            .unwrap_or_else(|| panic!("case packs array"));
        let mut compiled: Vec<(i64, V1RulePack)> = packs
            .iter()
            .map(|entry| {
                let imported_at_ms = entry
                    .get("importedAtMs")
                    .and_then(JsonValue::as_i64)
                    .unwrap_or(0);
                let pack_value = entry.get("pack").expect("pack object");
                let pack = compile_pack(pack_value).unwrap_or_else(|e| {
                    panic!("pack compile failed: {e}");
                });
                (imported_at_ms, pack)
            })
            .collect();
        compiled.sort_by(|a, b| a.0.cmp(&b.0).then_with(|| a.1.id.cmp(&b.1.id)));
        let fixture = parse_fixture(case.get("fixture").expect("fixture"));
        let overrides = parse_overrides(case.get("overrides"));
        let version = VersionInfo::normalized(
            Some(fixture.version_name.as_str()),
            Some(fixture.version_code),
        );

        match fixture.mode {
            RuleMode::A11y => {
                if fixture.texts.is_empty()
                    || fixture
                        .texts
                        .iter()
                        .all(|text| ascii_trim_v1(text).is_empty())
                {
                    return SimResult::empty("no_text");
                }
                if crate::is_own_ui(&fixture.texts) {
                    return SimResult::empty("own_ui");
                }
                if crate::common::is_ignored_page(
                    &fixture.package,
                    &fixture.activity,
                    &fixture.texts,
                ) {
                    return SimResult::empty("ignored_page");
                }
                eval_packs(
                    &compiled,
                    &fixture,
                    Some(fixture.activity.as_str()),
                    &fixture.texts,
                    RuleMode::A11y,
                    version,
                    &overrides,
                    fixture.now_ms,
                )
                .unwrap_or_else(|| SimResult::empty("no_rule_matched"))
            }
            RuleMode::Notice => {
                if fixture.texts.is_empty()
                    || fixture
                        .texts
                        .iter()
                        .all(|text| ascii_trim_v1(text).is_empty())
                {
                    return SimResult::empty("no_text");
                }
                let title = ascii_trim_v1(&fixture.texts[0]);
                let body = fixture.texts[1..].join(" ");
                let joined = format!("{title} {body}");
                if !crate::subscription_notification_content_allowed(&joined) {
                    return SimResult::empty("notification_gate");
                }
                eval_packs(
                    &compiled,
                    &fixture,
                    None,
                    &fixture.texts,
                    RuleMode::Notice,
                    version,
                    &overrides,
                    fixture.now_ms,
                )
                .unwrap_or_else(|| SimResult::empty("no_rule_matched"))
            }
            RuleMode::Ocr => {
                if fixture.lines.is_empty()
                    || fixture
                        .lines
                        .iter()
                        .all(|line| ascii_trim_v1(&line.text).is_empty())
                {
                    return SimResult::empty("no_text");
                }
                if !pack_supports(&compiled, &fixture.package) {
                    return SimResult::empty("unsupported_package");
                }
                if crate::ocr::is_list_page(&fixture.lines) {
                    return SimResult::empty("list_page");
                }
                let mut ordered: Vec<&OcrLine> = fixture.lines.iter().collect();
                ordered.sort_by_key(|line| (line.top, line.left));
                let texts: Vec<String> = ordered.iter().map(|line| line.text.clone()).collect();
                eval_packs(
                    &compiled,
                    &fixture,
                    None,
                    &texts,
                    RuleMode::Ocr,
                    version,
                    &overrides,
                    fixture.now_ms,
                )
                .unwrap_or_else(|| SimResult::empty("no_rule_matched"))
            }
        }
    }

    fn assert_draft(case_id: &str, actual: &Option<SimDraft>, expected: &JsonValue) {
        if matches!(expected, JsonValue::Null) {
            assert!(actual.is_none(), "{case_id}: expected draft null");
            return;
        }
        let draft = actual
            .as_ref()
            .unwrap_or_else(|| panic!("{case_id}: expected draft, got null"));
        assert_eq!(
            draft.kind.as_str(),
            req_str(expected, "kind"),
            "{case_id}: draft.kind"
        );
        assert_eq!(
            draft.amount_cents,
            req_i64(expected, "amountCents"),
            "{case_id}: draft.amountCents"
        );
        assert_eq!(
            draft.occurred_at_ms,
            req_i64(expected, "occurredAtMs"),
            "{case_id}: draft.occurredAtMs"
        );
        for (field, actual_value, key) in [
            ("note", draft.note.as_str(), "note"),
            ("merchant", draft.merchant.as_str(), "merchant"),
            ("accountName", draft.account_name.as_str(), "accountName"),
            (
                "targetAccountName",
                draft.target_account_name.as_str(),
                "targetAccountName",
            ),
            ("categoryName", draft.category_name.as_str(), "categoryName"),
        ] {
            assert_eq!(
                actual_value,
                req_str(expected, key),
                "{case_id}: draft.{field}"
            );
        }
        assert_eq!(
            draft.order_id,
            opt_str(expected.get("orderId")),
            "{case_id}: draft.orderId"
        );
        assert_eq!(
            draft.currency,
            opt_str(expected.get("currency")),
            "{case_id}: draft.currency"
        );
    }

    fn assert_sim_result(case_id: &str, actual: &SimResult, expected: &JsonValue) {
        assert_eq!(
            actual.matched_pack_id,
            opt_str(expected.get("matchedPackId")),
            "{case_id}: matchedPackId"
        );
        assert_eq!(
            actual.matched_rule_id,
            opt_str(expected.get("matchedRuleId")),
            "{case_id}: matchedRuleId"
        );
        assert_eq!(
            actual.scene_id,
            opt_str(expected.get("sceneId")),
            "{case_id}: sceneId"
        );
        assert_eq!(actual.page, req_str(expected, "page"), "{case_id}: page");
        assert_eq!(
            actual.blocked,
            opt_str(expected.get("blocked")),
            "{case_id}: blocked"
        );
        assert_eq!(
            actual.version_unknown,
            expected
                .get("versionUnknown")
                .and_then(JsonValue::as_bool)
                .unwrap_or_else(|| panic!("{case_id}: versionUnknown")),
            "{case_id}: versionUnknown"
        );
        assert_draft(
            case_id,
            &actual.draft,
            expected.get("draft").expect("expect.draft"),
        );
        assert_eq!(
            actual.reason,
            opt_str(expected.get("reason")),
            "{case_id}: reason"
        );
    }

    fn is_kebab_id(id: &str) -> bool {
        if id.is_empty() || id.starts_with('-') || id.ends_with('-') || id.contains("--") {
            return false;
        }
        id.bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
    }

    #[test]
    fn simulate_vectors_match_runtime() {
        let root = v1json::parse(SIMULATE_VECTORS).expect("strict parse simulate vectors");
        assert_eq!(
            root.get("vectorSchema")
                .and_then(JsonValue::as_i64)
                .expect("vectorSchema"),
            1
        );
        assert_eq!(
            root.get("suite")
                .and_then(JsonValue::as_str)
                .expect("suite"),
            "simulate"
        );
        assert_eq!(
            root.get("spec").and_then(JsonValue::as_str).expect("spec"),
            "rule-pack-v1"
        );
        let cases = root
            .get("cases")
            .and_then(JsonValue::as_array)
            .expect("cases array");
        assert!(cases.len() >= 40, "simulate vectors must have >= 40 cases");
        let mut seen: Vec<String> = Vec::new();
        for (idx, case) in cases.iter().enumerate() {
            let id = case
                .get("id")
                .and_then(JsonValue::as_str)
                .unwrap_or_else(|| panic!("case {idx} id"));
            assert!(is_kebab_id(id), "case id not kebab-case: {id}");
            assert!(!seen.iter().any(|x| x == id), "duplicate id {id}");
            seen.push(id.to_string());
        }
        let required = [
            "a11y-basic-expense",
            "a11y-version-exact-wins",
            "a11y-version-prefix-longest",
            "a11y-version-codes-range",
            "a11y-version-tie-declaration",
            "a11y-version-mixed-constraint",
            "a11y-unknown-version-generic-fallback",
            "a11y-no-match-no-generic",
            "a11y-manual-group-skips-version",
            "a11y-manual-group-missing-mode",
            "a11y-manual-group-condition-fail-no-fallback",
            "a11y-ignore-version-wins-manual",
            "a11y-manual-group-stale-fallback-auto",
            "a11y-scene-disabled-blocks",
            "a11y-mode-disabled-blocks",
            "a11y-own-ui-gate",
            "a11y-ignored-page-gate",
            "a11y-pagekind-output-only",
            "a11y-label-substring-sameline",
            "a11y-amount-negative-rounding",
            "a11y-time-utc8-leap",
            "a11y-order-id-rule-priority",
            "a11y-order-id-invalid-fallback",
            "a11y-currency-ignored",
            "notice-empty-title-body-ok",
            "notice-all-empty-reject",
            "notice-deny-status",
            "notice-deny-marketing",
            "notice-paid-keyword-overrides-marketing",
            "notice-version-group",
            "ocr-version-name-code-match",
            "ocr-unknown-version-generic-only",
            "ocr-currency-default-cny-mismatch-non-cny",
            "ocr-currency-custom-match",
            "ocr-list-page-reject",
            "ocr-unsupported-package",
            "multi-pack-order-imported-at-id",
            "version-unknown-diagnostic-true",
            "version-unknown-diagnostic-false",
            "ocr-currency-invalid-iso",
            "version-unknown-cross-mode-false",
            "a11y-empty-texts-reject",
            "a11y-all-whitespace-reject",
            "a11y-when-empty-now-still-rejects-empty",
            "emit-note-empty-falls-to-merchant",
            "emit-orderid-empty-falls-to-extract",
            "emit-orderid-invalid-sanitize-fail-fallback",
            "ocr-currency-whitespace-reject",
            "ocr-currency-missing-default-cny",
            "ocr-currency-empty-template-defaults-cny",
            "extract-string-whitespace-ok",
            "time-i64-plus-leading-zero-ok",
            "time-year-0000-leap-ok",
            "time-invalid-0000-02-30-reject",
        ];
        for id in required {
            assert!(seen.iter().any(|x| x == id), "missing required id {id}");
        }
        for (idx, case) in cases.iter().enumerate() {
            let id = case
                .get("id")
                .and_then(JsonValue::as_str)
                .unwrap_or_else(|| panic!("case {idx} id"));
            let actual = simulate_case(case);
            assert_sim_result(
                id,
                &actual,
                case.get("expect")
                    .unwrap_or_else(|| panic!("{id}: expect object")),
            );
        }
    }

    #[test]
    fn fixed_canonical_version_vectors() {
        let none = V1VersionConstraint::default();
        let names = V1VersionConstraint {
            names_any: vec!["8.0.50".to_string()],
            ..Default::default()
        };
        let prefix = V1VersionConstraint {
            prefix: Some("8.0.".to_string()),
            ..Default::default()
        };
        let mixed = V1VersionConstraint {
            prefix: Some("8.0.".to_string()),
            codes_min: Some(100),
            codes_max: Some(200),
            codes_any: vec![100, 101],
            exclude_codes: vec![150],
            ..Default::default()
        };
        let non_bmp = V1VersionConstraint {
            names_any: vec!["\u{E000}".to_string(), "😀".to_string()],
            ..Default::default()
        };
        let vectors = [
            (
                &none,
                "{\"codesAny\":[],\"codesMax\":null,\"codesMin\":null,\"excludeCodes\":[],\"namesAny\":[],\"prefix\":null}",
                "022bf45c5e27afde9ba2a15fe5261f234b55b746ab829e77e85fc314b26e4899",
            ),
            (
                &names,
                "{\"codesAny\":[],\"codesMax\":null,\"codesMin\":null,\"excludeCodes\":[],\"namesAny\":[\"8.0.50\"],\"prefix\":null}",
                "6ba7eb454e251305216f447b233bae14fd07b2b6e7aea77b44c57620112057a0",
            ),
            (
                &prefix,
                "{\"codesAny\":[],\"codesMax\":null,\"codesMin\":null,\"excludeCodes\":[],\"namesAny\":[],\"prefix\":\"8.0.\"}",
                "af9ce7acf48c831c9bc6c1d3f88abe52b4f9a73f05c08bbe7130065543d52128",
            ),
            (
                &mixed,
                "{\"codesAny\":[100,101],\"codesMax\":200,\"codesMin\":100,\"excludeCodes\":[150],\"namesAny\":[],\"prefix\":\"8.0.\"}",
                "d0fd57e1b09ca55c7091856325de1cc9e8bba5bbfe3297dc73e45c84c7b39825",
            ),
            (
                &non_bmp,
                "{\"codesAny\":[],\"codesMax\":null,\"codesMin\":null,\"excludeCodes\":[],\"namesAny\":[\"\u{E000}\",\"😀\"],\"prefix\":null}",
                "d1df8475dbad84e395603ee9633e24f93cfff06597ea3b1aec19d8b59a981294",
            ),
        ];
        for (constraint, canonical, expected_id) in vectors {
            let actual_canonical = canonical_version_constraint(constraint);
            assert_eq!(actual_canonical, canonical, "canonical mismatch");
            assert_eq!(
                version_constraint_id(constraint),
                expected_id,
                "sha256 id mismatch"
            );
        }
    }
}
