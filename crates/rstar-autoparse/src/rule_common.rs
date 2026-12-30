//! 规则包共用辅助：错误类型、版本约束与版本组、包名匹配、订单号净化。
//!
//! 由 v2 静态编译与运行时共享；不再承载任何 v1 规则解析/求值逻辑。

use sha2::{Digest, Sha256};

use crate::catalog::RuleMode;
use crate::v2compile::V2CompiledPack;
use crate::VersionInfo;

pub use crate::common::parse_amount;

/// 单包最大规则数。
pub const MAX_RULES_PER_PACK: usize = 200;
/// 单包最大应用数。
pub const MAX_APPS_PER_PACK: usize = 50;

/// 规则包校验/编译错误（稳定错误码 + 首错字段路径）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RuleError {
    /// 稳定错误码（`invalid_scene` / `unsupported_schema` / ...）。
    pub code: &'static str,
    /// 首错字段路径（顶层字段名或 `apps[0].rules[0].id` 形式；无法定位时为 `None`）。
    pub field: Option<String>,
    /// 只用于诊断的细节（不含订阅正文/URL/路径）。
    pub detail: String,
}

impl RuleError {
    pub(crate) fn at(
        code: &'static str,
        field: impl Into<String>,
        detail: impl Into<String>,
    ) -> Self {
        Self {
            code,
            field: Some(field.into()),
            detail: detail.into(),
        }
    }
}

impl std::fmt::Display for RuleError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{}: {}", self.code, self.detail)
    }
}

/// 版本约束（未声明 = 全部版本）。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct VersionConstraint {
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

impl VersionConstraint {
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
        .map(crate::ascii_trim_v1)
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
pub fn canonical_version_constraint(c: &VersionConstraint) -> String {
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
pub fn version_constraint_id(c: &VersionConstraint) -> String {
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
pub struct VersionGroup {
    /// 组 id（canonical sha256）。
    pub id: String,
    /// 规范化版本约束。
    pub constraint: VersionConstraint,
    /// 组内最早声明索引。
    pub first_index: usize,
    /// 组内全部规则数（跨模式）。
    pub rule_count: u32,
    /// 组内规则索引（升序声明顺序）。
    pub rule_indices: Vec<usize>,
}

fn group_tier(c: &VersionConstraint) -> u8 {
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

/// 规则可用于版本分组的只读视图。
pub trait VersionGroupedRule {
    /// 版本约束。
    fn version_constraint(&self) -> &VersionConstraint;
    /// 编译期缓存的版本组 id。
    fn version_group_id(&self) -> &str;
}

impl VersionGroupedRule for crate::v2::ir::V2CompiledRule {
    fn version_constraint(&self) -> &VersionConstraint {
        &self.version
    }

    fn version_group_id(&self) -> &str {
        &self.version_group_id
    }
}

/// 按自动优先级排序版本组：tier1 names_any→tier2 prefix(标量长度降序)→tier3 codes/exclude→tier4 none；
/// 同 tier 按 first_index 升序。
pub fn version_groups<R: VersionGroupedRule>(rules: &[R]) -> Vec<VersionGroup> {
    let mut groups: Vec<VersionGroup> = Vec::new();
    for (index, rule) in rules.iter().enumerate() {
        let id = rule.version_group_id();
        if let Some(group) = groups.iter_mut().find(|group| group.id == id) {
            group.rule_count += 1;
            group.rule_indices.push(index);
        } else {
            groups.push(VersionGroup {
                id: id.to_string(),
                constraint: rule.version_constraint().clone(),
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

/// 运行时包名 spec 匹配（精确相等或以 `.` 结尾前缀 `starts_with`，大小写敏感）。
pub fn package_matches(spec: &str, pkg: &str) -> bool {
    if spec.ends_with('.') {
        pkg.starts_with(spec)
    } else {
        pkg == spec
    }
}

/// 判断 v2 规则包是否存在匹配运行时包名且含指定模式规则的 App（ADR-0103）。
pub(crate) fn has_applicable_v2_rule(pack: &V2CompiledPack, pkg: &str, mode: RuleMode) -> bool {
    pack.apps.iter().any(|app| {
        app.package_names
            .iter()
            .any(|spec| package_matches(spec, pkg))
            && app.rules.iter().any(|r| r.mode == mode)
    })
}

/// 订单号净化（§4.8）：ASCII trim；空→None；1..128 且仅 `[A-Za-z0-9._:-]`。
pub fn sanitize_order_id(raw: &str) -> Option<String> {
    let trimmed = crate::ascii_trim_v1(raw);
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
fn next_nonempty_trimmed(texts: &[String], start: usize) -> Option<String> {
    texts
        .iter()
        .skip(start)
        .map(|s| crate::ascii_trim_v1(s))
        .find(|s| !s.is_empty())
        .map(|s| s.to_string())
}

fn strip_label_prefix(mut s: &str) -> &str {
    loop {
        let next =
            s.trim_start_matches(|c: char| c == ':' || c == '：' || crate::is_ascii_ws_v1(c));
        if next.len() == s.len() {
            return next;
        }
        s = next;
    }
}

/// label/pair 取值算法（§4.3）：ASCII trim、整行==label 终止、余串去分隔符后立即返回。
pub fn label_value(texts: &[String], label: &str, take: &str) -> Option<String> {
    let label = crate::ascii_trim_v1(label);
    if label.is_empty() {
        return None;
    }
    for (idx, text) in texts.iter().enumerate() {
        let trimmed = crate::ascii_trim_v1(text);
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
            let rest = strip_label_prefix(crate::ascii_trim_v1(after));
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

/// 严格金额解析（§4.5）：ASCII trim；可选 +/-；整数部≥1 位；可选小数；checked i64；第三位≥5进分。
pub fn parse_strict_amount(raw: &str) -> Option<i64> {
    let text = crate::ascii_trim_v1(raw);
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
