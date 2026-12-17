//! v1 订阅规则包：校验、编译与三模式子集求值（ADR-0082）。
//!
//! 零依赖纯数据/纯函数；严格 JSON 由 [`crate::v1json`] 产出 AST。未实现特性
//! （`names.regex`、`when.engine`、文本正则、capture 提取等）在编译期以
//! `unsupported_rule_feature` 拒绝整包，不静默忽略。`V1RulePack` 只承载运行时
//! 求值所需字段；`updateUrl`/`checkUpdateUrl`/`author`/`supportUri` 等元数据留在
//! wrapper 原始 `pack` 中由 Dart 读取。

use rstar_core::{BillKind, DraftBill, TimestampMs};

use crate::catalog::{self, is_builtin_scene_id, RuleMode, SceneId};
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

/// v1 校验/编译错误（稳定错误码）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct V1RuleError {
    /// 稳定错误码（`invalid_scene` / `unsupported_rule_feature` / ...）。
    pub code: &'static str,
    /// 只用于诊断的细节（不含订阅正文/URL/路径）。
    pub detail: String,
}

impl V1RuleError {
    fn new(code: &'static str, detail: impl Into<String>) -> Self {
        Self {
            code,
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
    /// 包内名称。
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
    /// 账单方向模板（expense/income/transfer）。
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

/// 编译严格 JSON AST 为 `V1RulePack`。
pub fn compile_pack(root: &JsonValue) -> Result<V1RulePack, V1RuleError> {
    if root.as_object().is_none() {
        return Err(V1RuleError::new("invalid_json", "root must be object"));
    }
    let schema = root
        .get("schema")
        .and_then(JsonValue::as_i64)
        .ok_or_else(|| V1RuleError::new("invalid_json", "missing schema"))?;
    if schema != 1 {
        return Err(V1RuleError::new("unsupported_schema", "schema must be 1"));
    }
    let id = require_string(root, "id")?;
    if !valid_pack_id(&id) {
        return Err(V1RuleError::new("invalid_json", "invalid id"));
    }
    let name = require_string(root, "name")?;
    if name.trim().is_empty() || name.chars().count() > 200 {
        return Err(V1RuleError::new("invalid_json", "invalid name"));
    }
    let version = root
        .get("version")
        .and_then(JsonValue::as_i64)
        .filter(|v| *v >= 0)
        .ok_or_else(|| V1RuleError::new("invalid_json", "invalid version"))?;
    let min_engine = root
        .get("minEngine")
        .and_then(JsonValue::as_i64)
        .filter(|v| *v >= 0)
        .ok_or_else(|| V1RuleError::new("invalid_json", "invalid minEngine"))?;
    if min_engine > i64::from(ENGINE_V1) {
        return Err(V1RuleError::new("min_engine_too_new", "minEngine too new"));
    }
    let apps_value = root
        .get("apps")
        .and_then(JsonValue::as_array)
        .ok_or_else(|| V1RuleError::new("invalid_json", "missing apps"))?;
    if apps_value.is_empty() {
        return Err(V1RuleError::new("invalid_json", "apps empty"));
    }
    if apps_value.len() > MAX_APPS_PER_PACK {
        return Err(V1RuleError::new("too_many_rules", "too many apps"));
    }
    let mut declared_scene_ids: Vec<String> = Vec::new();
    let mut apps = Vec::new();
    let mut total_rules = 0usize;
    for app_value in apps_value {
        if app_value.as_object().is_none() {
            return Err(V1RuleError::new("invalid_json", "app must be object"));
        }
        let pkg_values = app_value
            .get("packageNames")
            .and_then(JsonValue::as_array)
            .ok_or_else(|| V1RuleError::new("invalid_json", "missing packageNames"))?;
        if pkg_values.is_empty() {
            return Err(V1RuleError::new("invalid_json", "empty packageNames"));
        }
        let mut package_names = Vec::new();
        for p in pkg_values {
            let spec = p
                .as_str()
                .ok_or_else(|| V1RuleError::new("invalid_json", "packageNames must be strings"))?;
            if !validate_pkg_spec(spec) {
                return Err(V1RuleError::new("invalid_json", "invalid package spec"));
            }
            package_names.push(spec.to_string());
        }
        let app_name = optional_clean_string(app_value.get("name"), 200)?;
        if let Some(modes) = app_value.get("modes") {
            validate_modes_array(modes)?;
        }
        if let Some(icon) = app_value.get("icon") {
            if icon.as_str().is_none() && !matches!(icon, JsonValue::Null) {
                return Err(V1RuleError::new("invalid_json", "invalid icon"));
            }
        }
        let mut scenes = Vec::new();
        if let Some(scene_values) = app_value.get("scenes") {
            let arr = scene_values
                .as_array()
                .ok_or_else(|| V1RuleError::new("invalid_scene", "scenes must be array"))?;
            for scene_value in arr {
                if scene_value.as_object().is_none() {
                    return Err(V1RuleError::new("invalid_scene", "scene must be object"));
                }
                let sid = scene_value
                    .get("id")
                    .and_then(JsonValue::as_str)
                    .ok_or_else(|| V1RuleError::new("invalid_scene", "scene id missing"))?;
                if !catalog::is_valid_scene_id(sid) {
                    return Err(V1RuleError::new("invalid_scene", "invalid scene id"));
                }
                if declared_scene_ids.iter().any(|x| x == sid) {
                    return Err(V1RuleError::new("invalid_scene", "duplicate scene id"));
                }
                declared_scene_ids.push(sid.to_string());
                let name = optional_text(scene_value.get("name"), 100)?;
                let name_en = optional_text(scene_value.get("nameEn"), 100)?;
                let aliases = parse_aliases(scene_value.get("aliases"))?;
                scenes.push(V1Scene {
                    id: sid.to_string(),
                    name,
                    name_en,
                    aliases,
                });
            }
        }
        let rules_values = app_value
            .get("rules")
            .and_then(JsonValue::as_array)
            .ok_or_else(|| V1RuleError::new("invalid_json", "missing rules"))?;
        let mut rules = Vec::new();
        let mut rule_ids: Vec<String> = Vec::new();
        for rule_value in rules_values {
            total_rules += 1;
            if total_rules > MAX_RULES_PER_PACK {
                return Err(V1RuleError::new("too_many_rules", "too many rules"));
            }
            let rule = parse_rule(rule_value, &scenes)?;
            if rule_ids.iter().any(|id| id == &rule.id) {
                return Err(V1RuleError::new("invalid_json", "duplicate rule id"));
            }
            rule_ids.push(rule.id.clone());
            rules.push(rule);
        }
        // 仅保留被至少一条规则引用的声明场景。
        let referenced: Vec<&str> = rules.iter().map(|r| r.scene.as_str()).collect();
        let scenes: Vec<V1Scene> = scenes
            .into_iter()
            .filter(|scene| referenced.iter().any(|id| *id == scene.id))
            .collect();
        apps.push(V1AppRule {
            package_names,
            name: app_name,
            scenes,
            rules,
        });
    }
    Ok(V1RulePack {
        schema: u32::try_from(schema).map_err(|_| V1RuleError::new("invalid_json", "schema"))?,
        id,
        name,
        version: u32::try_from(version).map_err(|_| V1RuleError::new("invalid_json", "version"))?,
        min_engine: u32::try_from(min_engine)
            .map_err(|_| V1RuleError::new("invalid_json", "minEngine"))?,
        apps,
    })
}

fn parse_rule(value: &JsonValue, app_scenes: &[V1Scene]) -> Result<V1Rule, V1RuleError> {
    if value.as_object().is_none() {
        return Err(V1RuleError::new("invalid_json", "rule must be object"));
    }
    let id = require_string(value, "id")?;
    if id.is_empty() || id.chars().count() > 128 {
        return Err(V1RuleError::new("invalid_json", "invalid rule id"));
    }
    let name = optional_clean_string(value.get("name"), 200)?;
    let mode_text = require_string(value, "mode")?;
    let mode = RuleMode::parse_str(&mode_text)
        .ok_or_else(|| V1RuleError::new("invalid_json", "invalid mode"))?;
    let scene = value
        .get("scene")
        .and_then(JsonValue::as_str)
        .ok_or_else(|| V1RuleError::new("invalid_scene", "rule.scene missing"))?;
    if !catalog::is_valid_scene_id(scene) {
        return Err(V1RuleError::new("invalid_scene", "rule.scene invalid"));
    }
    let declared_here = app_scenes.iter().any(|s| s.id == scene);
    if !declared_here && !is_builtin_scene_id(scene) {
        return Err(V1RuleError::new("invalid_scene", "rule.scene unresolved"));
    }
    if let Some(modes) = value.get("modes") {
        validate_modes_array(modes)?;
    }
    let version = match value.get("version") {
        None | Some(JsonValue::Null) => V1VersionConstraint::default(),
        Some(v) => parse_version_constraint(v)?,
    };
    let when = match value.get("when") {
        None => return Err(V1RuleError::new("invalid_json", "missing when")),
        Some(v) => parse_when(v)?,
    };
    let extract = match value.get("extract") {
        None | Some(JsonValue::Null) => V1Extract::default(),
        Some(v) => parse_extract(v)?,
    };
    let emit = match value.get("emit") {
        None => return Err(V1RuleError::new("invalid_json", "missing emit")),
        Some(v) => parse_emit(v)?,
    };
    if let Some(examples) = value.get("examples") {
        if examples.as_array().is_none() {
            return Err(V1RuleError::new("invalid_json", "examples must be array"));
        }
    }
    Ok(V1Rule {
        id,
        name,
        mode,
        scene: scene.to_string(),
        version,
        when,
        extract,
        emit,
    })
}

fn parse_version_constraint(value: &JsonValue) -> Result<V1VersionConstraint, V1RuleError> {
    if value.as_object().is_none() {
        return Err(V1RuleError::new("invalid_json", "version must be object"));
    }
    let mut out = V1VersionConstraint::default();
    for (key, val) in value.as_object().unwrap_or(&[]) {
        match key.as_str() {
            "codes" => {
                if val.as_object().is_none() {
                    return Err(V1RuleError::new("invalid_json", "codes must be object"));
                }
                for (ck, cv) in val.as_object().unwrap_or(&[]) {
                    match ck.as_str() {
                        "min" => out.codes_min = Some(require_i64(cv, "codes.min")?),
                        "max" => out.codes_max = Some(require_i64(cv, "codes.max")?),
                        "any" => out.codes_any = require_i64_array(cv, "codes.any")?,
                        _ => {
                            return Err(V1RuleError::new(
                                "unsupported_rule_feature",
                                "unknown version.codes field",
                            ))
                        }
                    }
                }
            }
            "excludeCodes" => out.exclude_codes = require_i64_array(val, "excludeCodes")?,
            "names" => {
                if val.as_object().is_none() {
                    return Err(V1RuleError::new("invalid_json", "names must be object"));
                }
                for (nk, nv) in val.as_object().unwrap_or(&[]) {
                    match nk.as_str() {
                        "prefix" => {
                            let p = nv.as_str().ok_or_else(|| {
                                V1RuleError::new("invalid_json", "prefix must be string")
                            })?;
                            if p.is_empty() || p.chars().count() > 64 {
                                return Err(V1RuleError::new("invalid_json", "invalid prefix"));
                            }
                            out.prefix = Some(p.to_string());
                        }
                        "any" => {
                            out.names_any = require_string_array(nv, "names.any")?;
                        }
                        "regex" => {
                            return Err(V1RuleError::new(
                                "unsupported_rule_feature",
                                "names.regex is not supported",
                            ))
                        }
                        _ => {
                            return Err(V1RuleError::new(
                                "unsupported_rule_feature",
                                "unknown version.names field",
                            ))
                        }
                    }
                }
            }
            _ => {
                return Err(V1RuleError::new(
                    "unsupported_rule_feature",
                    "unknown version field",
                ))
            }
        }
    }
    Ok(out)
}

fn parse_when(value: &JsonValue) -> Result<V1When, V1RuleError> {
    if value.as_object().is_none() {
        return Err(V1RuleError::new("invalid_json", "when must be object"));
    }
    let mut out = V1When::default();
    for (key, val) in value.as_object().unwrap_or(&[]) {
        match key.as_str() {
            "all" => out.all = parse_conditions(val)?,
            "any" => out.any = parse_conditions(val)?,
            "none" => out.none = parse_conditions(val)?,
            "activityIds" => out.activity_ids = require_string_array(val, "activityIds")?,
            "excludeActivityIds" => {
                out.exclude_activity_ids = require_string_array(val, "excludeActivityIds")?
            }
            "pageKind" => {
                out.page_kind = match val.as_str() {
                    Some("PaySuccess") => Some(PageKind::PaySuccess),
                    Some("ReceiveSuccess") => Some(PageKind::ReceiveSuccess),
                    Some("TransferSuccess") => Some(PageKind::TransferSuccess),
                    Some("BillDetail") => Some(PageKind::BillDetail),
                    Some("Unknown") => Some(PageKind::Unknown),
                    _ => return Err(V1RuleError::new("invalid_json", "invalid pageKind")),
                };
            }
            "engine" => {
                return Err(V1RuleError::new(
                    "unsupported_rule_feature",
                    "when.engine is reserved for builtin export",
                ))
            }
            "regex" | "title" | "text" => {
                return Err(V1RuleError::new(
                    "unsupported_rule_feature",
                    "unsupported when field",
                ))
            }
            _ => {
                return Err(V1RuleError::new(
                    "unsupported_rule_feature",
                    "unknown when field",
                ))
            }
        }
    }
    Ok(out)
}

fn parse_conditions(value: &JsonValue) -> Result<Vec<V1Condition>, V1RuleError> {
    let arr = value
        .as_array()
        .ok_or_else(|| V1RuleError::new("invalid_json", "conditions must be array"))?;
    let mut out = Vec::new();
    for item in arr {
        if item.as_object().is_none() {
            return Err(V1RuleError::new("invalid_json", "condition must be object"));
        }
        if let Some(text) = item.get("text") {
            match text {
                JsonValue::String(s) if !s.is_empty() => {
                    out.push(V1Condition::TextContains(s.clone()));
                }
                JsonValue::Object(entries) => {
                    if entries.iter().any(|(k, _)| k == "regex") {
                        return Err(V1RuleError::new(
                            "unsupported_rule_feature",
                            "text regex is not supported",
                        ));
                    }
                    return Err(V1RuleError::new(
                        "unsupported_rule_feature",
                        "unsupported text condition",
                    ));
                }
                _ => return Err(V1RuleError::new("invalid_json", "invalid text condition")),
            }
            continue;
        }
        if let Some(pair) = item.get("pair") {
            if pair.as_object().is_none() {
                return Err(V1RuleError::new("invalid_json", "pair must be object"));
            }
            let label = pair
                .get("label")
                .and_then(JsonValue::as_str)
                .filter(|s| !s.trim().is_empty())
                .ok_or_else(|| V1RuleError::new("invalid_json", "pair.label missing"))?
                .to_string();
            for (k, _) in pair.as_object().unwrap_or(&[]) {
                if !matches!(k.as_str(), "label" | "value") {
                    return Err(V1RuleError::new(
                        "unsupported_rule_feature",
                        "unsupported pair field",
                    ));
                }
            }
            let value_mode = pair
                .get("value")
                .and_then(JsonValue::as_str)
                .unwrap_or("nextLine")
                .to_string();
            if !matches!(value_mode.as_str(), "nextLine" | "sameLine" | "nextText") {
                return Err(V1RuleError::new(
                    "unsupported_rule_feature",
                    "unsupported pair value mode",
                ));
            }
            out.push(V1Condition::Pair { label, value_mode });
            continue;
        }
        return Err(V1RuleError::new(
            "unsupported_rule_feature",
            "unsupported condition",
        ));
    }
    Ok(out)
}

fn parse_extract(value: &JsonValue) -> Result<V1Extract, V1RuleError> {
    if value.as_object().is_none() {
        return Err(V1RuleError::new("invalid_json", "extract must be object"));
    }
    let mut out = V1Extract::default();
    for (key, val) in value.as_object().unwrap_or(&[]) {
        let field = parse_extract_field(val)?;
        match key.as_str() {
            "amount" => out.amount = Some(field),
            "merchant" => out.merchant = Some(field),
            "orderId" => out.order_id = Some(field),
            "time" => out.time = Some(field),
            "account" => out.account = Some(field),
            "accountTo" => out.account_to = Some(field),
            "note" => out.note = Some(field),
            _ => {
                return Err(V1RuleError::new(
                    "unsupported_rule_feature",
                    "unknown extract field",
                ))
            }
        }
    }
    Ok(out)
}

fn parse_extract_field(value: &JsonValue) -> Result<V1ExtractField, V1RuleError> {
    if value.as_object().is_none() {
        return Err(V1RuleError::new(
            "invalid_json",
            "extract field must be object",
        ));
    }
    let mut from = String::new();
    let mut value_type = "string".to_string();
    let mut label = None;
    let mut take = None;
    let mut optional = false;
    for (key, val) in value.as_object().unwrap_or(&[]) {
        match key.as_str() {
            "from" => {
                from = val
                    .as_str()
                    .ok_or_else(|| V1RuleError::new("invalid_json", "from must be string"))?
                    .to_string();
            }
            "type" => {
                value_type = val
                    .as_str()
                    .ok_or_else(|| V1RuleError::new("invalid_json", "type must be string"))?
                    .to_string();
            }
            "label" => {
                label = val.as_str().map(|s| s.to_string());
            }
            "take" => {
                take = val.as_str().map(|s| s.to_string());
            }
            "optional" => {
                optional = val
                    .as_bool()
                    .ok_or_else(|| V1RuleError::new("invalid_json", "optional must be bool"))?;
            }
            _ => {
                return Err(V1RuleError::new(
                    "unsupported_rule_feature",
                    "unsupported extract field property",
                ))
            }
        }
    }
    if !matches!(
        from.as_str(),
        "label" | "lineAfter.label" | "notice.title" | "notice.text" | "now"
    ) {
        return Err(V1RuleError::new(
            "unsupported_rule_feature",
            "unsupported extract source",
        ));
    }
    if !matches!(
        value_type.as_str(),
        "string" | "decimal" | "int" | "epochMs"
    ) {
        return Err(V1RuleError::new(
            "unsupported_rule_feature",
            "unsupported extract type",
        ));
    }
    if matches!(from.as_str(), "label" | "lineAfter.label") && label.is_none() {
        return Err(V1RuleError::new("invalid_json", "extract label missing"));
    }
    Ok(V1ExtractField {
        from,
        value_type,
        label,
        take,
        optional,
    })
}

fn parse_emit(value: &JsonValue) -> Result<V1Emit, V1RuleError> {
    if value.as_object().is_none() {
        return Err(V1RuleError::new("invalid_json", "emit must be object"));
    }
    let mut out = V1Emit::default();
    for (key, val) in value.as_object().unwrap_or(&[]) {
        let text = val
            .as_str()
            .ok_or_else(|| V1RuleError::new("invalid_json", "emit values must be strings"))?
            .to_string();
        match key.as_str() {
            "type" => out.kind = text,
            "amount" => out.amount = text,
            "currency" => out.currency = Some(text),
            "time" => out.time = Some(text),
            "merchant" => out.merchant = Some(text),
            "note" => out.note = Some(text),
            "accountFrom" => out.account_from = Some(text),
            "accountTo" => out.account_to = Some(text),
            "orderId" => out.order_id = Some(text),
            "categoryHint" => out.category_hint = Some(text),
            "item" | "channel" => {
                // 当前草稿字段无独立 item/channel 槽位；接受但忽略。
            }
            _ => {
                return Err(V1RuleError::new(
                    "unsupported_rule_feature",
                    "unsupported emit field",
                ))
            }
        }
    }
    if out.kind.trim().is_empty() || out.amount.trim().is_empty() {
        return Err(V1RuleError::new(
            "invalid_json",
            "emit type/amount required",
        ));
    }
    Ok(out)
}

fn parse_aliases(value: Option<&JsonValue>) -> Result<Vec<String>, V1RuleError> {
    let Some(value) = value else {
        return Ok(Vec::new());
    };
    let arr = value
        .as_array()
        .ok_or_else(|| V1RuleError::new("invalid_scene", "aliases must be array"))?;
    if arr.len() > 10 {
        return Err(V1RuleError::new("invalid_scene", "too many aliases"));
    }
    let mut out = Vec::new();
    for item in arr {
        let s = item
            .as_str()
            .ok_or_else(|| V1RuleError::new("invalid_scene", "alias must be string"))?;
        let cleaned = clean_text(s, 50);
        if !cleaned.is_empty() {
            out.push(cleaned);
        }
    }
    Ok(out)
}

fn validate_modes_array(value: &JsonValue) -> Result<(), V1RuleError> {
    let arr = value
        .as_array()
        .ok_or_else(|| V1RuleError::new("invalid_json", "modes must be array"))?;
    for item in arr {
        let text = item
            .as_str()
            .ok_or_else(|| V1RuleError::new("invalid_json", "mode must be string"))?;
        if RuleMode::parse_str(text).is_none() {
            return Err(V1RuleError::new("invalid_json", "unknown mode"));
        }
    }
    Ok(())
}

fn require_string(value: &JsonValue, key: &str) -> Result<String, V1RuleError> {
    value
        .get(key)
        .and_then(JsonValue::as_str)
        .map(|s| s.to_string())
        .ok_or_else(|| V1RuleError::new("invalid_json", format!("missing {key}")))
}

fn require_i64(value: &JsonValue, label: &str) -> Result<i64, V1RuleError> {
    value
        .as_i64()
        .ok_or_else(|| V1RuleError::new("invalid_json", format!("{label} must be int")))
}

fn require_i64_array(value: &JsonValue, label: &str) -> Result<Vec<i64>, V1RuleError> {
    let arr = value
        .as_array()
        .ok_or_else(|| V1RuleError::new("invalid_json", format!("{label} must be array")))?;
    let mut out = Vec::new();
    for item in arr {
        out.push(require_i64(item, label)?);
    }
    Ok(out)
}

fn require_string_array(value: &JsonValue, label: &str) -> Result<Vec<String>, V1RuleError> {
    let arr = value
        .as_array()
        .ok_or_else(|| V1RuleError::new("invalid_json", format!("{label} must be array")))?;
    let mut out = Vec::new();
    for item in arr {
        let s = item
            .as_str()
            .ok_or_else(|| V1RuleError::new("invalid_json", format!("{label} must be strings")))?;
        out.push(s.to_string());
    }
    Ok(out)
}

fn optional_clean_string(
    value: Option<&JsonValue>,
    max: usize,
) -> Result<Option<String>, V1RuleError> {
    match value {
        None | Some(JsonValue::Null) => Ok(None),
        Some(v) => {
            let s = v
                .as_str()
                .ok_or_else(|| V1RuleError::new("invalid_json", "expected string"))?;
            let cleaned = clean_text(s, max);
            Ok((!cleaned.is_empty()).then_some(cleaned))
        }
    }
}

fn optional_text(value: Option<&JsonValue>, max: usize) -> Result<Option<String>, V1RuleError> {
    optional_clean_string(value, max)
}

/// 裁剪、去控制字符、按 Unicode code points 截断。
fn clean_text(s: &str, max_chars: usize) -> String {
    let filtered: String = s
        .chars()
        .filter(|c| !c.is_control())
        .collect::<String>()
        .trim()
        .to_string();
    filtered.chars().take(max_chars).collect()
}

fn valid_pack_id(id: &str) -> bool {
    if id.is_empty() || id.chars().count() > 64 {
        return false;
    }
    let mut chars = id.chars();
    let Some(first) = chars.next() else {
        return false;
    };
    if !first.is_ascii_alphanumeric() {
        return false;
    }
    chars.all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-'))
}

fn validate_pkg_spec(spec: &str) -> bool {
    if spec.is_empty() || spec.len() > 128 {
        return false;
    }
    if spec.starts_with('.') || spec.contains("..") {
        return false;
    }
    if !spec
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b'-'))
    {
        return false;
    }
    true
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
                "unsupported_rule_feature",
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
}
