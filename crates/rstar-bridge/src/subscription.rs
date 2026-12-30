//! 订阅 wrapper 存储、有效规则聚合与动态白名单快照（ADR-0082 §5–§6）。
//!
//! 单一事实源：`filesDir/rules/subscriptions/<sha256(id)>.json`；无第二份 index。
//! 三类集合只在 [`WatchedState`] 计算，Rust 是 `watched_snapshot.txt` 唯一写方。

use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::SystemTime;

use rstar_autoparse::catalog::{
    self, RuleMode, ACTIVE_WATCHED_APPS, BUILTIN_OCR_PACKAGES, CANONICAL_APPS, SCENES,
};
use rstar_autoparse::overrides::Overrides;
use rstar_autoparse::rule_common::VersionConstraint;
use rstar_autoparse::v1json::{self, JsonValue};
use rstar_autoparse::v2compile::{self, V2CompiledPack};
use sha2::{Digest, Sha256};

use crate::api::{
    RuleAppDto, RuleCatalogDto, RuleModeDto, RuleModeStateDto, RuleSceneDto, RuleSubscriptionDto,
    RuleVersionDto, RuleVersionGroupDto,
};

/// 单 wrapper 上限（2 MiB）。
pub const MAX_SUB_BYTES: usize = 2 * 1024 * 1024;
/// 导入的原始规则包上限（1 MiB）。
pub const MAX_PACK_BYTES: usize = 1024 * 1024;
/// 受管无障碍联动集合上限。
pub const MAX_WATCH_PACKAGES: usize = 512;
/// 通知监听集合上限。
pub const MAX_NOTICE_PACKAGES: usize = 512;
/// OCR 按需采集集合上限。
pub const MAX_OCR_PACKAGES: usize = 512;
/// 订阅总数上限（含停用）。
pub const MAX_SUB_COUNT: usize = 64;
/// 受管规则总字节上限（override + 全部 wrapper）。
pub const MAX_RULES_TOTAL_BYTES: u64 = 16 * 1024 * 1024;
/// 快照失效 version 最高位。
pub const INVALID_HIGH_BIT: u64 = 0x8000_0000_0000_0000;
/// 待救援标记文件名。
pub const ROLLBACK_INCOMPLETE_MARKER: &str = ".rollback-incomplete";
/// 快照文件名。
pub const SNAPSHOT_FILE: &str = "watched_snapshot.txt";
/// 订阅子目录名。
pub const SUBSCRIPTIONS_DIR: &str = "subscriptions";

/// 官方规则包固定 id（ADR-0099/ADR-0100）。
pub const OFFICIAL_PACK_ID: &str = "rstar.official";

/// 官方规则白名单拉取链（顺序写死，与 Dart `kOfficialFeedUrls` 逐项一致）。
pub const OFFICIAL_FEED_URLS: [&str; 4] = [
    "https://cdn.jsdelivr.net/gh/SSRYLJRSS/rstar-jizhang@main/rules-feed/v2/official.json",
    "https://cdn.jsdmirror.com/gh/SSRYLJRSS/rstar-jizhang@main/rules-feed/v2/official.json",
    "https://raw.githubusercontent.com/SSRYLJRSS/rstar-jizhang/main/rules-feed/v2/official.json",
    "https://gh-proxy.com/https://raw.githubusercontent.com/SSRYLJRSS/rstar-jizhang/main/rules-feed/v2/official.json",
];

/// 已知官方来源 URL 集合（4 条白名单；与 Dart `kKnownOfficialSourceUrls` 一致）。
pub const KNOWN_OFFICIAL_SOURCE_URLS: [&str; 4] = [
    "https://cdn.jsdelivr.net/gh/SSRYLJRSS/rstar-jizhang@main/rules-feed/v2/official.json",
    "https://cdn.jsdmirror.com/gh/SSRYLJRSS/rstar-jizhang@main/rules-feed/v2/official.json",
    "https://raw.githubusercontent.com/SSRYLJRSS/rstar-jizhang/main/rules-feed/v2/official.json",
    "https://gh-proxy.com/https://raw.githubusercontent.com/SSRYLJRSS/rstar-jizhang/main/rules-feed/v2/official.json",
];

/// 官方订阅历史版本归档保留上限。
pub const OFFICIAL_ARCHIVE_MAX: usize = 3;

/// 归档子目录名（位于 `subscriptions/archive/`）。
pub const OFFICIAL_ARCHIVE_DIR: &str = "archive";

static SUBSCRIPTION_WRITE_LOCK: Mutex<()> = Mutex::new(());

fn lock_subscription_writes() -> std::sync::MutexGuard<'static, ()> {
    match SUBSCRIPTION_WRITE_LOCK.lock() {
        Ok(guard) => guard,
        Err(poisoned) => poisoned.into_inner(),
    }
}

/// 归一化官方 URL：trim、scheme/host 小写、去默认 443 端口，保留精确 path/query/fragment。
///
/// 与 Dart `normalizeOfficialUrl` 同口径；非法/非 https 返回 None，不猜别名。
pub fn normalize_official_url(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed.len() > 2048 {
        return None;
    }
    if trimmed.chars().any(|c| c.is_control() || c.is_whitespace()) {
        return None;
    }
    let (scheme, rest) = trimmed.split_once("://")?;
    if !scheme.eq_ignore_ascii_case("https") || rest.is_empty() {
        return None;
    }
    let authority_end = rest.find(['/', '?', '#']).unwrap_or(rest.len());
    let authority = &rest[..authority_end];
    let after = &rest[authority_end..];
    if authority.is_empty() || authority.contains('@') {
        return None;
    }
    let hostport = authority;
    if hostport.starts_with('[') {
        let close = hostport.find(']')?;
        let host = hostport[..=close].to_ascii_lowercase();
        let port_raw = hostport[close + 1..].strip_prefix(':');
        let port = match port_raw {
            Some(p) if !p.is_empty() && p.bytes().all(|b| b.is_ascii_digit()) => {
                let num = p.parse::<u32>().ok()?;
                if num == 443 {
                    String::new()
                } else {
                    format!(":{num}")
                }
            }
            Some(_) => return None,
            None => String::new(),
        };
        return Some(format!("https://{host}{port}{after}"));
    }
    let (host_raw, port_raw) = match hostport.rsplit_once(':') {
        Some((h, p)) if !h.contains(':') => (h, Some(p)),
        _ => (hostport, None),
    };
    if host_raw.is_empty() {
        return None;
    }
    let host = host_raw.to_ascii_lowercase();
    let mut port = String::new();
    if let Some(p) = port_raw {
        if p.is_empty() || !p.bytes().all(|b| b.is_ascii_digit()) {
            return None;
        }
        let num = p.parse::<u32>().ok()?;
        if num != 443 {
            port = format!(":{num}");
        }
    }
    Some(format!("https://{host}{port}{after}"))
}

/// 规范化后的 URL 是否在已知官方来源白名单 4 条内。
pub fn is_known_official_source_url(raw: &str) -> bool {
    let Some(normalized) = normalize_official_url(raw) else {
        return false;
    };
    KNOWN_OFFICIAL_SOURCE_URLS
        .iter()
        .any(|url| normalize_official_url(url).as_deref() == Some(normalized.as_str()))
}

/// 官方订阅统一身份：包 id 固定且 sourceUrl 规范化后在白名单内（4 镜像同源）。
pub fn is_official_subscription(pack_id: &str, source_url: Option<&str>) -> bool {
    pack_id == OFFICIAL_PACK_ID && source_url.is_some_and(is_known_official_source_url)
}

fn sha256_hex(bytes: &[u8]) -> String {
    let mut hasher = Sha256::new();
    hasher.update(bytes);
    let digest = hasher.finalize();
    let mut out = String::with_capacity(64);
    for b in digest {
        use std::fmt::Write as _;
        let _ = write!(out, "{b:02x}");
    }
    out
}

fn is_lower_hex64(s: &str) -> bool {
    s.len() == 64
        && s.bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

/// 订阅 wrapper（内存表示）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SubscriptionWrapper {
    /// 包装版本（== 1）。
    pub storage_version: u32,
    /// 是否启用。
    pub enabled: bool,
    /// 首次导入时间。
    pub imported_at_ms: i64,
    /// 最近更新时间。
    pub updated_at_ms: i64,
    /// `link` | `file`。
    pub source_kind: String,
    /// 链接来源 URL（仅 link）。
    pub source_url: Option<String>,
    /// 文件来源 basename（仅 file）。
    pub source_file_name: Option<String>,
    /// 文件订阅更新锚点。
    pub update_base_url: Option<String>,
    /// 用户改名/导入名。
    pub display_name: Option<String>,
    /// 校验通过的规则包。
    pub pack: V2CompiledPack,
    /// `pack` 的规范 JSON 文本。
    pub pack_json: String,
    /// `pack` 原文 SHA-256。
    pub pack_sha256: String,
}

/// 目录扫描结果。
#[derive(Debug, Clone, Default)]
pub struct SubscriptionScan {
    /// 有效 wrapper（按 importedAtMs 升序、id 字典序）。
    pub wrappers: Vec<SubscriptionWrapper>,
    /// 损坏/非法文件（文件名 hash + 稳定错误码）。
    pub corrupt: Vec<CorruptSubscription>,
    /// 仅稳定错误码 + 文件内序号，不含路径/正文。
    pub warnings: Vec<String>,
}

/// 损坏的订阅文件条目。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CorruptSubscription {
    /// 文件名（不含 `.json`）。
    pub file_key: String,
    /// 稳定错误码。
    pub error_code: String,
}

// ===== JSON 序列化（零依赖） =====

fn push_json_string(out: &mut String, value: &str) {
    out.push('"');
    for ch in value.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => {
                use std::fmt::Write as _;
                let _ = write!(out, "\\u{:04x}", c as u32);
            }
            c => out.push(c),
        }
    }
    out.push('"');
}

fn push_opt_string(out: &mut String, value: Option<&str>) {
    match value {
        Some(v) => push_json_string(out, v),
        None => out.push_str("null"),
    }
}

fn canonical_json(value: &JsonValue, out: &mut String) {
    match value {
        JsonValue::Null => out.push_str("null"),
        JsonValue::Bool(true) => out.push_str("true"),
        JsonValue::Bool(false) => out.push_str("false"),
        JsonValue::Number(n) => out.push_str(n),
        JsonValue::String(s) => push_json_string(out, s),
        JsonValue::Array(items) => {
            out.push('[');
            for (i, item) in items.iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                canonical_json(item, out);
            }
            out.push(']');
        }
        JsonValue::Object(entries) => {
            out.push('{');
            for (i, (key, value)) in entries.iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                push_json_string(out, key);
                out.push(':');
                canonical_json(value, out);
            }
            out.push('}');
        }
    }
}

fn serialize_wrapper(wrapper: &SubscriptionWrapper) -> String {
    let mut out = String::new();
    out.push_str("{\"storageVersion\":1,\"enabled\":");
    out.push_str(if wrapper.enabled { "true" } else { "false" });
    out.push_str(&format!(
        ",\"importedAtMs\":{},\"updatedAtMs\":{}",
        wrapper.imported_at_ms, wrapper.updated_at_ms
    ));
    out.push_str(",\"sourceKind\":");
    push_json_string(&mut out, &wrapper.source_kind);
    out.push_str(",\"sourceUrl\":");
    push_opt_string(&mut out, wrapper.source_url.as_deref());
    out.push_str(",\"sourceFileName\":");
    push_opt_string(&mut out, wrapper.source_file_name.as_deref());
    out.push_str(",\"updateBaseUrl\":");
    push_opt_string(&mut out, wrapper.update_base_url.as_deref());
    out.push_str(",\"displayName\":");
    push_opt_string(&mut out, wrapper.display_name.as_deref());
    out.push_str(",\"pack\":");
    out.push_str(&wrapper.pack_json);
    out.push_str(",\"packSha256\":");
    push_json_string(&mut out, &wrapper.pack_sha256);
    out.push('}');
    out
}

// ===== 校验与读写 =====

fn is_https_url_basic(value: &str) -> bool {
    let trimmed = value.trim();
    if trimmed.is_empty() || trimmed.len() > 2048 || trimmed != value {
        return false;
    }
    if trimmed.chars().any(|c| c.is_control() || c.is_whitespace()) {
        return false;
    }
    let Some(rest) = trimmed.strip_prefix("https://") else {
        return false;
    };
    let host_end = rest.find(['/', '?', '#']).unwrap_or(rest.len());
    host_end > 0
}

fn normalize_display_name(raw: Option<&str>) -> Result<Option<String>, String> {
    let Some(raw) = raw else {
        return Ok(None);
    };
    let cleaned: String = raw.trim().chars().filter(|c| !c.is_control()).collect();
    let cleaned = cleaned.trim();
    if cleaned.is_empty() {
        return Ok(None);
    }
    if cleaned.chars().count() > 40 {
        return Err("invalid_display_name".to_string());
    }
    Ok(Some(cleaned.to_string()))
}

fn validate_source_file_name(name: &str) -> bool {
    !name.is_empty()
        && name.chars().count() <= 100
        && !name.contains('/')
        && !name.contains('\\')
        && !name.chars().any(|c| c.is_control())
        && name != "."
        && name != ".."
}

fn parse_opt_string(
    root: &JsonValue,
    key: &str,
    allow_null: bool,
) -> Result<Option<String>, String> {
    match root.get(key) {
        Some(JsonValue::Null) if allow_null => Ok(None),
        Some(JsonValue::String(s)) => Ok(Some(s.clone())),
        _ => Err("invalid_json".to_string()),
    }
}

fn parse_pack_raw(raw: &[u8]) -> Result<(V2CompiledPack, String, String), String> {
    if raw.len() > MAX_PACK_BYTES {
        return Err("file_too_large".to_string());
    }
    let value = v1json::parse_raw(raw, MAX_PACK_BYTES)
        .map_err(|e| v1json::public_code(e.code).to_string())?;
    let pack = v2compile::compile_v2_pack(&value).map_err(|e| e.code.to_string())?;
    let mut canonical = String::new();
    canonical_json(&value, &mut canonical);
    let pack_sha256 = sha256_hex(canonical.as_bytes());
    Ok((pack, canonical, pack_sha256))
}

/// wrapper 信封元数据（不含 pack 校验）；用于旧/损坏 wrapper 更新时保留来源字段。
struct WrapperEnvelope {
    enabled: bool,
    imported_at_ms: i64,
    updated_at_ms: i64,
    source_kind: String,
    source_url: Option<String>,
    source_file_name: Option<String>,
    update_base_url: Option<String>,
    display_name: Option<String>,
}

fn parse_wrapper_envelope(value: &JsonValue) -> Result<WrapperEnvelope, String> {
    if !matches!(value, JsonValue::Object(_)) {
        return Err("invalid_json".to_string());
    }
    let storage_version = value
        .get("storageVersion")
        .and_then(JsonValue::as_i64)
        .ok_or_else(|| "invalid_json".to_string())?;
    if storage_version != 1 {
        return Err("unsupported_schema".to_string());
    }
    let enabled = value
        .get("enabled")
        .and_then(JsonValue::as_bool)
        .ok_or_else(|| "invalid_json".to_string())?;
    let imported_at_ms = value
        .get("importedAtMs")
        .and_then(JsonValue::as_i64)
        .filter(|v| *v >= 0)
        .ok_or_else(|| "invalid_json".to_string())?;
    let updated_at_ms = value
        .get("updatedAtMs")
        .and_then(JsonValue::as_i64)
        .filter(|v| *v >= 0)
        .ok_or_else(|| "invalid_json".to_string())?;
    let source_kind = value
        .get("sourceKind")
        .and_then(JsonValue::as_str)
        .ok_or_else(|| "invalid_json".to_string())?
        .to_string();
    if source_kind != "link" && source_kind != "file" {
        return Err("invalid_json".to_string());
    }
    let source_url = parse_opt_string(value, "sourceUrl", true)?;
    let source_file_name = parse_opt_string(value, "sourceFileName", true)?;
    if source_kind == "link" {
        if source_file_name.is_some() || !source_url.as_deref().is_some_and(is_https_url_basic) {
            return Err("invalid_json".to_string());
        }
    } else if source_url.is_some()
        || !source_file_name
            .as_deref()
            .is_some_and(validate_source_file_name)
    {
        return Err("invalid_json".to_string());
    }
    let update_base_url = parse_opt_string(value, "updateBaseUrl", true)?;
    if let Some(url) = update_base_url.as_deref() {
        if !is_https_url_basic(url) {
            return Err("invalid_json".to_string());
        }
    }
    let display_name =
        normalize_display_name(parse_opt_string(value, "displayName", true)?.as_deref())
            .map_err(|_| "invalid_json".to_string())?;
    Ok(WrapperEnvelope {
        enabled,
        imported_at_ms,
        updated_at_ms,
        source_kind,
        source_url,
        source_file_name,
        update_base_url,
        display_name,
    })
}

fn parse_wrapper_envelope_bytes(bytes: &[u8]) -> Option<WrapperEnvelope> {
    let value = v1json::parse_raw(bytes, MAX_SUB_BYTES).ok()?;
    parse_wrapper_envelope(&value).ok()
}

/// 解析并校验 wrapper 字节。
pub fn parse_wrapper_bytes(bytes: &[u8]) -> Result<SubscriptionWrapper, String> {
    if bytes.len() > MAX_SUB_BYTES {
        return Err("file_too_large".to_string());
    }
    let (value, pack_span) = v1json::parse_raw_with_top_level_span(bytes, MAX_SUB_BYTES, "pack")
        .map_err(|e| v1json::public_code(e.code).to_string())?;
    let envelope = parse_wrapper_envelope(&value)?;
    let pack_value = value
        .get("pack")
        .ok_or_else(|| "invalid_json".to_string())?;
    if !matches!(pack_value, JsonValue::Object(_)) {
        return Err("invalid_json".to_string());
    }
    // wrapper 单文件 ≤2 MiB，但内嵌 pack 的原始 UTF-8 跨度与规范化字节均受
    // 共享 1 MiB 上限约束；原始跨度需按解析层记录的 token 边界判断，防止空白填充绕过。
    let raw_pack_len = pack_span
        .map(|(start, end)| end.saturating_sub(start))
        .unwrap_or(0);
    if raw_pack_len > MAX_PACK_BYTES {
        return Err("file_too_large".to_string());
    }
    let mut pack_json = String::new();
    canonical_json(pack_value, &mut pack_json);
    if pack_json.len() > MAX_PACK_BYTES {
        return Err("file_too_large".to_string());
    }
    let pack = v2compile::compile_v2_pack(pack_value).map_err(|e| e.code.to_string())?;
    let computed_sha = sha256_hex(pack_json.as_bytes());
    let expected_sha = value
        .get("packSha256")
        .and_then(JsonValue::as_str)
        .ok_or_else(|| "invalid_json".to_string())?;
    if !is_lower_hex64(expected_sha) || expected_sha != computed_sha {
        return Err("storage_conflict".to_string());
    }
    Ok(SubscriptionWrapper {
        storage_version: 1,
        enabled: envelope.enabled,
        imported_at_ms: envelope.imported_at_ms,
        updated_at_ms: envelope.updated_at_ms,
        source_kind: envelope.source_kind,
        source_url: envelope.source_url,
        source_file_name: envelope.source_file_name,
        update_base_url: envelope.update_base_url,
        display_name: envelope.display_name,
        pack,
        pack_json,
        pack_sha256: computed_sha,
    })
}

fn subscriptions_dir(rules_dir: &Path) -> PathBuf {
    rules_dir.join(SUBSCRIPTIONS_DIR)
}

fn wrapper_file_key(id: &str) -> String {
    sha256_hex(id.as_bytes())
}

fn wrapper_path(rules_dir: &Path, id: &str) -> PathBuf {
    subscriptions_dir(rules_dir).join(format!("{}.json", wrapper_file_key(id)))
}

fn replace_file_atomic(path: &Path, bytes: &[u8]) -> Result<(), String> {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent).map_err(|_| "storage_error".to_string())?;
    }
    let file_name = path
        .file_name()
        .and_then(|s| s.to_str())
        .ok_or_else(|| "storage_error".to_string())?;
    let tmp = path.with_file_name(format!(".{file_name}.tmp"));
    let bak = path.with_file_name(format!(".{file_name}.bak"));
    {
        use std::io::Write;
        let mut file = std::fs::File::create(&tmp).map_err(|_| "storage_error".to_string())?;
        file.write_all(bytes)
            .map_err(|_| "storage_error".to_string())?;
        file.sync_all().map_err(|_| "storage_error".to_string())?;
    }
    if path.exists() {
        let _ = std::fs::remove_file(&bak);
        std::fs::rename(path, &bak).map_err(|_| "storage_error".to_string())?;
        if std::fs::rename(&tmp, path).is_err() {
            let _ = std::fs::rename(&bak, path);
            let _ = std::fs::remove_file(&tmp);
            return Err("storage_error".to_string());
        }
        let _ = std::fs::remove_file(&bak);
    } else {
        std::fs::rename(&tmp, path).map_err(|_| {
            let _ = std::fs::remove_file(&tmp);
            "storage_error".to_string()
        })?;
    }
    sync_parent_dir(path);
    Ok(())
}

fn sync_parent_dir(path: &Path) {
    #[cfg(unix)]
    if let Some(parent) = path.parent() {
        if let Ok(dir) = std::fs::File::open(parent) {
            let _ = dir.sync_all();
        }
    }
    #[cfg(not(unix))]
    let _ = path;
}

// ===== 官方订阅归档（ADR-0100） =====

fn archive_root(rules_dir: &Path) -> PathBuf {
    subscriptions_dir(rules_dir).join(OFFICIAL_ARCHIVE_DIR)
}

fn archive_pack_dir(rules_dir: &Path, id: &str) -> PathBuf {
    archive_root(rules_dir).join(sha256_hex(id.as_bytes()))
}

fn archive_version_path(rules_dir: &Path, id: &str, version: u32) -> PathBuf {
    archive_pack_dir(rules_dir, id).join(format!("{version}.json"))
}

fn archive_versions(rules_dir: &Path, id: &str) -> Vec<(u32, PathBuf)> {
    let dir = archive_pack_dir(rules_dir, id);
    let mut out = Vec::new();
    if let Ok(entries) = std::fs::read_dir(&dir) {
        for entry in entries.flatten() {
            let name = entry.file_name().to_string_lossy().into_owned();
            let Some(stem) = name.strip_suffix(".json") else {
                continue;
            };
            let Ok(version) = stem.parse::<u32>() else {
                continue;
            };
            if format!("{version}.json") != name {
                continue;
            }
            let Ok(meta) = std::fs::symlink_metadata(entry.path()) else {
                continue;
            };
            if meta.is_file() {
                out.push((version, entry.path()));
            }
        }
    }
    out
}

fn prune_archives(rules_dir: &Path, id: &str, keep_version: Option<u32>) {
    let mut versions = archive_versions(rules_dir, id);
    versions.sort_by_key(|a| std::cmp::Reverse(a.0));
    let mut keep: Vec<u32> = Vec::new();
    if let Some(v) = keep_version {
        if versions.iter().any(|(ver, _)| *ver == v) {
            keep.push(v);
        }
    }
    for (ver, _) in &versions {
        if keep.len() >= OFFICIAL_ARCHIVE_MAX {
            break;
        }
        if !keep.contains(ver) {
            keep.push(*ver);
        }
    }
    for (ver, path) in versions {
        if !keep.contains(&ver) {
            let _ = std::fs::remove_file(&path);
        }
    }
}

/// 写入一份官方订阅归档副本；失败由调用方决定是否忽略（不阻断当前订阅）。
fn save_archive_pack(
    rules_dir: &Path,
    pack_id: &str,
    version: u32,
    pack_json: &str,
    pack: &V2CompiledPack,
    keep_version: Option<u32>,
) -> Result<(), String> {
    if pack_id != OFFICIAL_PACK_ID {
        return Err("official_archive_not_allowed".to_string());
    }
    if pack.schema != 2 || pack.min_engine != 2 {
        return Err("unsupported_schema".to_string());
    }
    if pack_json.len() > MAX_PACK_BYTES {
        return Err("file_too_large".to_string());
    }
    let path = archive_version_path(rules_dir, pack_id, version);
    replace_file_atomic(&path, pack_json.as_bytes())?;
    prune_archives(rules_dir, pack_id, keep_version);
    Ok(())
}

fn archive_official_wrapper(rules_dir: &Path, wrapper: &SubscriptionWrapper) {
    if !is_official_subscription(&wrapper.pack.id, wrapper.source_url.as_deref()) {
        return;
    }
    // 失败不影响当前订阅（ADR-0100）。
    let _ = save_archive_pack(
        rules_dir,
        &wrapper.pack.id,
        wrapper.pack.version,
        &wrapper.pack_json,
        &wrapper.pack,
        None,
    );
}

/// 列出官方订阅的有效归档（按版本降序；损坏条目跳过不删除）。
pub fn list_official_subscription_archives(
    rules_dir: &Path,
    pack_id: &str,
) -> Result<Vec<crate::api::RuleSubscriptionArchiveDto>, String> {
    if pack_id != OFFICIAL_PACK_ID {
        return Err("official_archive_not_allowed".to_string());
    }
    let target = wrapper_path(rules_dir, pack_id);
    match std::fs::read(&target) {
        Ok(bytes) => {
            let Ok(old) = parse_wrapper_bytes(&bytes) else {
                return Err("official_archive_not_allowed".to_string());
            };
            if old.pack.id != pack_id
                || !is_official_subscription(&old.pack.id, old.source_url.as_deref())
            {
                return Err("official_archive_not_allowed".to_string());
            }
        }
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
            return Ok(Vec::new());
        }
        Err(_) => return Err("storage_conflict".to_string()),
    }
    let mut out = Vec::new();
    for (version, path) in archive_versions(rules_dir, pack_id) {
        let Ok(meta) = std::fs::symlink_metadata(&path) else {
            continue;
        };
        if meta.len() > MAX_PACK_BYTES as u64 {
            continue;
        }
        let Ok(bytes) = std::fs::read(&path) else {
            continue;
        };
        let Ok((pack, _pack_json, pack_sha256)) = parse_pack_raw(&bytes) else {
            continue;
        };
        if pack.schema != 2 || pack.min_engine != 2 {
            continue;
        }
        if pack.id != pack_id || pack.version != version {
            continue;
        }
        let app_count = pack.apps.len() as u32;
        let rule_count: u32 = pack.apps.iter().map(|a| a.rules.len() as u32).sum();
        out.push(crate::api::RuleSubscriptionArchiveDto {
            version,
            pack_name: pack.name.clone(),
            pack_sha256,
            app_count,
            rule_count,
        });
    }
    out.sort_by_key(|a| std::cmp::Reverse(a.version));
    Ok(out)
}

/// 恢复官方订阅归档旧版（允许降级；保留 wrapper 元数据与覆盖/版本偏好）。
pub fn restore_official_subscription_archive(
    rules_dir: &Path,
    pack_id: &str,
    version: u32,
    now_ms: i64,
) -> Result<SubscriptionWrapper, String> {
    let _guard = lock_subscription_writes();
    if pack_id != OFFICIAL_PACK_ID {
        return Err("official_archive_not_allowed".to_string());
    }
    let archive_path = archive_version_path(rules_dir, pack_id, version);
    let meta = match std::fs::symlink_metadata(&archive_path) {
        Ok(meta) => meta,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
            return Err("archive_not_found".to_string())
        }
        Err(_) => return Err("storage_error".to_string()),
    };
    if !meta.is_file() || meta.file_type().is_symlink() || meta.len() > MAX_PACK_BYTES as u64 {
        return Err("archive_corrupt".to_string());
    }
    let bytes = std::fs::read(&archive_path).map_err(|_| "storage_error".to_string())?;
    let (pack, pack_json, pack_sha256) = match parse_pack_raw(&bytes) {
        Ok(parsed) => parsed,
        Err(code)
            if matches!(
                code.as_str(),
                "unsupported_schema" | "min_engine_required" | "min_engine_too_new"
            ) =>
        {
            return Err("unsupported_schema".to_string())
        }
        Err(_) => return Err("archive_corrupt".to_string()),
    };
    if pack.schema != 2 || pack.min_engine != 2 {
        return Err("unsupported_schema".to_string());
    }
    if pack.id != pack_id || pack.version != version {
        return Err("archive_corrupt".to_string());
    }
    let target = wrapper_path(rules_dir, pack_id);
    let old_bytes = match std::fs::read(&target) {
        Ok(bytes) => bytes,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
            return Err("not_found".to_string())
        }
        Err(_) => return Err("storage_conflict".to_string()),
    };
    let old = parse_wrapper_bytes(&old_bytes).map_err(|_| "storage_conflict".to_string())?;
    if old.pack.id != pack_id || !is_official_subscription(&old.pack.id, old.source_url.as_deref())
    {
        return Err("official_archive_not_allowed".to_string());
    }
    // 同版本恢复属于无操作，避免无意义覆盖并改写 updated_at_ms。
    if old.pack.version == version {
        return Ok(old);
    }
    // 先保留当前版本，再恢复目标版本（目标版本本身已存在，保留它）。
    let _ = save_archive_pack(
        rules_dir,
        &old.pack.id,
        old.pack.version,
        &old.pack_json,
        &old.pack,
        Some(version),
    );
    let _ = save_archive_pack(
        rules_dir,
        pack_id,
        version,
        &pack_json,
        &pack,
        Some(version),
    );
    let wrapper = SubscriptionWrapper {
        storage_version: 1,
        enabled: old.enabled,
        imported_at_ms: old.imported_at_ms,
        updated_at_ms: now_ms,
        source_kind: old.source_kind,
        source_url: old.source_url,
        source_file_name: old.source_file_name,
        update_base_url: old.update_base_url,
        display_name: old.display_name,
        pack,
        pack_json,
        pack_sha256,
    };
    let text = serialize_wrapper(&wrapper);
    validate_limits(rules_dir, &target, text.len())?;
    replace_file_atomic(&target, text.as_bytes())?;
    let read_back =
        parse_wrapper_bytes(&std::fs::read(&target).map_err(|_| "storage_error".to_string())?)
            .map_err(|_| "storage_error".to_string())?;
    if read_back != wrapper {
        return Err("storage_error".to_string());
    }
    clear_subscription_caches();
    Ok(wrapper)
}

/// 扫描订阅目录：损坏文件隔离，不删除。
pub fn scan_subscriptions(rules_dir: &Path) -> SubscriptionScan {
    let dir = subscriptions_dir(rules_dir);
    let mut names: Vec<String> = Vec::new();
    if let Ok(entries) = std::fs::read_dir(&dir) {
        for entry in entries.flatten() {
            let name = entry.file_name().to_string_lossy().into_owned();
            let Some(stem) = name.strip_suffix(".json") else {
                continue;
            };
            if !is_lower_hex64(stem) {
                continue;
            }
            let meta = match std::fs::symlink_metadata(entry.path()) {
                Ok(m) => m,
                Err(_) => continue,
            };
            if !meta.is_file() {
                continue;
            }
            names.push(name);
        }
    }
    names.sort();
    let mut scan = SubscriptionScan::default();
    for (idx, name) in names.iter().enumerate() {
        let file_index = idx + 1;
        let file_key = name.trim_end_matches(".json").to_string();
        let path = dir.join(name);
        let meta = match std::fs::metadata(&path) {
            Ok(m) => m,
            Err(_) => {
                scan.warnings
                    .push(format!("file {file_index}: storage_error"));
                scan.corrupt.push(CorruptSubscription {
                    file_key,
                    error_code: "storage_error".to_string(),
                });
                continue;
            }
        };
        if meta.len() > MAX_SUB_BYTES as u64 {
            scan.warnings
                .push(format!("file {file_index}: file_too_large"));
            scan.corrupt.push(CorruptSubscription {
                file_key,
                error_code: "file_too_large".to_string(),
            });
            continue;
        }
        let bytes = match std::fs::read(&path) {
            Ok(b) => b,
            Err(_) => {
                scan.warnings
                    .push(format!("file {file_index}: storage_error"));
                scan.corrupt.push(CorruptSubscription {
                    file_key,
                    error_code: "storage_error".to_string(),
                });
                continue;
            }
        };
        match parse_wrapper_bytes(&bytes) {
            Ok(wrapper) => {
                if wrapper_file_key(&wrapper.pack.id) != file_key {
                    scan.warnings
                        .push(format!("file {file_index}: storage_conflict"));
                    scan.corrupt.push(CorruptSubscription {
                        file_key,
                        error_code: "storage_conflict".to_string(),
                    });
                    continue;
                }
                scan.wrappers.push(wrapper);
            }
            Err(code) => {
                scan.warnings.push(format!("file {file_index}: {code}"));
                scan.corrupt.push(CorruptSubscription {
                    file_key,
                    error_code: code,
                });
            }
        }
    }
    scan.wrappers.sort_by(|a, b| {
        a.imported_at_ms
            .cmp(&b.imported_at_ms)
            .then_with(|| a.pack.id.cmp(&b.pack.id))
    });
    scan
}

fn total_managed_bytes(rules_dir: &Path, exclude: Option<&Path>) -> u64 {
    let mut total = 0u64;
    let override_path = crate::overrides::overrides_path(rules_dir);
    if std::fs::metadata(&override_path).is_ok() {
        total = total.saturating_add(
            std::fs::metadata(&override_path)
                .map(|m| m.len())
                .unwrap_or(0),
        );
    }
    let dir = subscriptions_dir(rules_dir);
    if let Ok(entries) = std::fs::read_dir(&dir) {
        for entry in entries.flatten() {
            let name = entry.file_name().to_string_lossy().into_owned();
            let Some(stem) = name.strip_suffix(".json") else {
                continue;
            };
            if !is_lower_hex64(stem) {
                continue;
            }
            if let Some(exclude) = exclude {
                if exclude.file_name() == Some(entry.file_name().as_os_str()) {
                    continue;
                }
            }
            if let Ok(meta) = std::fs::symlink_metadata(entry.path()) {
                if meta.is_file() {
                    total = total.saturating_add(meta.len());
                }
            }
        }
    }
    total
}

fn validate_limits(rules_dir: &Path, target: &Path, bytes_len: usize) -> Result<(), String> {
    if bytes_len > MAX_SUB_BYTES {
        return Err("file_too_large".to_string());
    }
    let total = total_managed_bytes(rules_dir, Some(target)).saturating_add(bytes_len as u64);
    if total > MAX_RULES_TOTAL_BYTES {
        return Err("rules_storage_limit".to_string());
    }
    Ok(())
}

/// 导入/更新一个订阅包（同 id 需 `force_update` 且 version 严格前进）。
#[allow(clippy::too_many_arguments)]
pub fn import_pack(
    rules_dir: &Path,
    raw: &[u8],
    source_kind: &str,
    source_url: Option<&str>,
    source_file_name: Option<&str>,
    display_name: Option<&str>,
    now_ms: i64,
    force_update: bool,
) -> Result<SubscriptionWrapper, String> {
    let _guard = lock_subscription_writes();
    if source_kind == "link" {
        if !source_url.is_some_and(is_https_url_basic) || source_file_name.is_some() {
            return Err("invalid_json".to_string());
        }
    } else if source_kind == "file" {
        if source_url.is_some() || !source_file_name.is_some_and(validate_source_file_name) {
            return Err("invalid_json".to_string());
        }
    } else {
        return Err("invalid_json".to_string());
    }
    let display_name = normalize_display_name(display_name)?;
    let (pack, pack_json, pack_sha256) = parse_pack_raw(raw)?;
    let incoming_official =
        source_kind == "link" && source_url.is_some_and(is_known_official_source_url);
    if pack.id == OFFICIAL_PACK_ID && !incoming_official {
        return Err("official_id_source_conflict".to_string());
    }
    let target = wrapper_path(rules_dir, &pack.id);
    let existing = if target.exists() {
        let bytes = std::fs::read(&target).map_err(|_| "storage_conflict".to_string())?;
        match parse_wrapper_bytes(&bytes) {
            Ok(old) if old.pack.id == pack.id => Some(old),
            Ok(_) => return Err("storage_conflict".to_string()),
            // 旧预发布/损坏 wrapper：重导合法包直接原子替换，不删其它文件。
            Err(_) => None,
        }
    } else {
        None
    };
    let wrapper = match existing {
        Some(old) => {
            let old_official = is_official_subscription(&old.pack.id, old.source_url.as_deref());
            if old.pack.id == OFFICIAL_PACK_ID && !old_official {
                return Err("official_id_source_conflict".to_string());
            }
            let same_source = if old.pack.id == OFFICIAL_PACK_ID && incoming_official {
                old_official
            } else if old.source_kind == "file" && source_kind == "file" {
                // 文件→文件同 id 视为同一文件的更新，不比较 sourceFileName。
                true
            } else if old.source_kind == "link" && source_kind == "link" {
                same_link_source_url(old.source_url.as_deref(), source_url)
            } else {
                false
            };
            if !same_source {
                return Err("duplicate_subscription_id".to_string());
            }
            if !force_update {
                return Err("duplicate_subscription_id".to_string());
            }
            if pack.version <= old.pack.version {
                return Err("version_not_advanced".to_string());
            }
            archive_official_wrapper(rules_dir, &old);
            SubscriptionWrapper {
                storage_version: 1,
                enabled: old.enabled,
                imported_at_ms: old.imported_at_ms,
                updated_at_ms: now_ms,
                source_kind: old.source_kind,
                source_url: old.source_url,
                source_file_name: old.source_file_name,
                update_base_url: old.update_base_url,
                display_name: old.display_name,
                pack,
                pack_json,
                pack_sha256,
            }
        }
        None => {
            let dir = subscriptions_dir(rules_dir);
            let count = std::fs::read_dir(&dir)
                .map(|it| {
                    it.flatten()
                        .filter(|e| {
                            let name = e.file_name().to_string_lossy().into_owned();
                            name.strip_suffix(".json").is_some_and(is_lower_hex64)
                                && e.path().is_file()
                        })
                        .count()
                })
                .unwrap_or(0);
            if count >= MAX_SUB_COUNT {
                return Err("too_many_subscriptions".to_string());
            }
            SubscriptionWrapper {
                storage_version: 1,
                enabled: true,
                imported_at_ms: now_ms,
                updated_at_ms: now_ms,
                source_kind: source_kind.to_string(),
                source_url: source_url.map(str::to_string),
                source_file_name: source_file_name.map(str::to_string),
                update_base_url: None,
                display_name,
                pack,
                pack_json,
                pack_sha256,
            }
        }
    };
    let text = serialize_wrapper(&wrapper);
    validate_limits(rules_dir, &target, text.len())?;
    replace_file_atomic(&target, text.as_bytes())?;
    let read_back =
        parse_wrapper_bytes(&std::fs::read(&target).map_err(|_| "storage_error".to_string())?)
            .map_err(|_| "storage_error".to_string())?;
    if read_back != wrapper {
        return Err("storage_error".to_string());
    }
    archive_official_wrapper(rules_dir, &wrapper);
    clear_subscription_caches();
    Ok(wrapper)
}

fn same_link_source_url(old: Option<&str>, new: Option<&str>) -> bool {
    let (Some(old), Some(new)) = (old, new) else {
        return false;
    };
    match (normalize_official_url(old), normalize_official_url(new)) {
        (Some(a), Some(b)) => a == b,
        _ => old == new,
    }
}

/// 全量更新（同 id，version 必须严格前进；保留来源/启用/改名/导入时间）。
pub fn update_pack(
    rules_dir: &Path,
    raw: &[u8],
    now_ms: i64,
) -> Result<SubscriptionWrapper, String> {
    let _guard = lock_subscription_writes();
    let (pack, pack_json, pack_sha256) = parse_pack_raw(raw)?;
    let target = wrapper_path(rules_dir, &pack.id);
    if !target.exists() {
        return Err("not_found".to_string());
    }
    let bytes = std::fs::read(&target).map_err(|_| "storage_conflict".to_string())?;
    let old_wrapper = match parse_wrapper_bytes(&bytes) {
        Ok(old) if old.pack.id != pack.id => return Err("storage_conflict".to_string()),
        Ok(old) => Some(old),
        Err(_) => None,
    };
    let old_envelope = if old_wrapper.is_none() {
        parse_wrapper_envelope_bytes(&bytes)
    } else {
        None
    };
    let wrapper = match old_wrapper {
        Some(old) => {
            if pack.version <= old.pack.version {
                return Err("version_not_advanced".to_string());
            }
            archive_official_wrapper(rules_dir, &old);
            SubscriptionWrapper {
                storage_version: 1,
                enabled: old.enabled,
                imported_at_ms: old.imported_at_ms,
                updated_at_ms: now_ms,
                source_kind: old.source_kind,
                source_url: old.source_url,
                source_file_name: old.source_file_name,
                update_base_url: old.update_base_url,
                display_name: old.display_name,
                pack,
                pack_json,
                pack_sha256,
            }
        }
        None => {
            // 旧预发布/损坏 wrapper：按可恢复信封元数据原子替换为合法包。
            let envelope = old_envelope.ok_or_else(|| "storage_conflict".to_string())?;
            SubscriptionWrapper {
                storage_version: 1,
                enabled: envelope.enabled,
                imported_at_ms: envelope.imported_at_ms,
                updated_at_ms: now_ms,
                source_kind: envelope.source_kind,
                source_url: envelope.source_url,
                source_file_name: envelope.source_file_name,
                update_base_url: envelope.update_base_url,
                display_name: envelope.display_name,
                pack,
                pack_json,
                pack_sha256,
            }
        }
    };
    let text = serialize_wrapper(&wrapper);
    validate_limits(rules_dir, &target, text.len())?;
    replace_file_atomic(&target, text.as_bytes())?;
    let read_back =
        parse_wrapper_bytes(&std::fs::read(&target).map_err(|_| "storage_error".to_string())?)
            .map_err(|_| "storage_error".to_string())?;
    if read_back != wrapper {
        return Err("storage_error".to_string());
    }
    archive_official_wrapper(rules_dir, &wrapper);
    clear_subscription_caches();
    Ok(wrapper)
}

/// 只改 wrapper `displayName`（不改 pack/version/其它元数据）。
pub fn rename_subscription(
    rules_dir: &Path,
    id: &str,
    display_name: &str,
) -> Result<SubscriptionWrapper, String> {
    let _guard = lock_subscription_writes();
    let trimmed = display_name.trim();
    if trimmed.is_empty() {
        return Err("invalid_display_name".to_string());
    }
    let normalized =
        normalize_display_name(Some(trimmed))?.ok_or_else(|| "invalid_display_name".to_string())?;
    let target = wrapper_path(rules_dir, id);
    let old = parse_wrapper_bytes(&std::fs::read(&target).map_err(|_| "not_found".to_string())?)
        .map_err(|_| "storage_conflict".to_string())?;
    if old.pack.id != id {
        return Err("storage_conflict".to_string());
    }
    let wrapper = SubscriptionWrapper {
        display_name: Some(normalized),
        ..old
    };
    let text = serialize_wrapper(&wrapper);
    validate_limits(rules_dir, &target, text.len())?;
    replace_file_atomic(&target, text.as_bytes())?;
    clear_subscription_caches();
    Ok(wrapper)
}

/// 启用/停用订阅（只改 `enabled`）。
pub fn set_subscription_enabled(
    rules_dir: &Path,
    id: &str,
    enabled: bool,
) -> Result<SubscriptionWrapper, String> {
    let _guard = lock_subscription_writes();
    let target = wrapper_path(rules_dir, id);
    let old = parse_wrapper_bytes(&std::fs::read(&target).map_err(|_| "not_found".to_string())?)
        .map_err(|_| "storage_conflict".to_string())?;
    if old.pack.id != id {
        return Err("storage_conflict".to_string());
    }
    let wrapper = SubscriptionWrapper { enabled, ..old };
    let text = serialize_wrapper(&wrapper);
    validate_limits(rules_dir, &target, text.len())?;
    replace_file_atomic(&target, text.as_bytes())?;
    clear_subscription_caches();
    Ok(wrapper)
}

/// 删除有效订阅（按 pack id 计算文件 hash）；只删 wrapper，不清覆盖文件。
pub fn delete_subscription(rules_dir: &Path, id: &str) -> Result<(), String> {
    let _guard = lock_subscription_writes();
    let target = wrapper_path(rules_dir, id);
    match std::fs::remove_file(&target) {
        Ok(()) => {
            sync_parent_dir(&target);
            clear_subscription_caches();
            Ok(())
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            clear_subscription_caches();
            Ok(())
        }
        Err(_) => Err("storage_error".to_string()),
    }
}

/// 删除损坏订阅文件（按 64 位小写 hex 文件名键）。
pub fn delete_subscription_file(rules_dir: &Path, file_key: &str) -> Result<(), String> {
    let _guard = lock_subscription_writes();
    if !is_lower_hex64(file_key) {
        return Err("invalid_json".to_string());
    }
    let target = subscriptions_dir(rules_dir).join(format!("{file_key}.json"));
    match std::fs::remove_file(&target) {
        Ok(()) => {
            sync_parent_dir(&target);
            clear_subscription_caches();
            Ok(())
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            clear_subscription_caches();
            Ok(())
        }
        Err(_) => Err("storage_error".to_string()),
    }
}

/// 列出订阅 DTO（有效 + 损坏；用于 M3 列表）。
pub fn subscription_dtos(rules_dir: &Path) -> Vec<RuleSubscriptionDto> {
    let scan = scan_subscriptions(rules_dir);
    let mut out = Vec::new();
    for wrapper in scan.wrappers {
        let app_count = wrapper.pack.apps.len() as u32;
        let rule_count: u32 = wrapper.pack.apps.iter().map(|a| a.rules.len() as u32).sum();
        out.push(RuleSubscriptionDto {
            id: Some(wrapper.pack.id.clone()),
            file_key: wrapper_file_key(&wrapper.pack.id),
            display_name: wrapper
                .display_name
                .clone()
                .or_else(|| Some(wrapper.pack.name.clone())),
            pack_name: wrapper.pack.name.clone(),
            version: wrapper.pack.version,
            enabled: wrapper.enabled,
            valid: true,
            error_code: None,
            source_kind: wrapper.source_kind.clone(),
            source_url: wrapper.source_url.clone(),
            source_file_name: wrapper.source_file_name.clone(),
            update_base_url: wrapper.update_base_url.clone(),
            imported_at_ms: wrapper.imported_at_ms,
            updated_at_ms: wrapper.updated_at_ms,
            app_count,
            rule_count,
        });
    }
    for corrupt in scan.corrupt {
        out.push(RuleSubscriptionDto {
            id: None,
            file_key: corrupt.file_key,
            display_name: None,
            pack_name: String::new(),
            version: 0,
            enabled: false,
            valid: false,
            error_code: Some(corrupt.error_code),
            source_kind: String::new(),
            source_url: None,
            source_file_name: None,
            update_base_url: None,
            imported_at_ms: 0,
            updated_at_ms: 0,
            app_count: 0,
            rule_count: 0,
        });
    }
    out
}

// ===== 生效订阅缓存（JNI 候选用） =====

struct ActivePacksCache {
    dir: PathBuf,
    signature: Vec<(String, Option<SystemTime>, u64)>,
    packs: Vec<V2CompiledPack>,
}

static ACTIVE_PACKS: Mutex<Option<ActivePacksCache>> = Mutex::new(None);

fn subs_dir_signature(rules_dir: &Path) -> Vec<(String, Option<SystemTime>, u64)> {
    let dir = subscriptions_dir(rules_dir);
    let mut sig = Vec::new();
    if let Ok(entries) = std::fs::read_dir(&dir) {
        for entry in entries.flatten() {
            let name = entry.file_name().to_string_lossy().into_owned();
            let Some(stem) = name.strip_suffix(".json") else {
                continue;
            };
            if !is_lower_hex64(stem) {
                continue;
            }
            if let Ok(meta) = std::fs::symlink_metadata(entry.path()) {
                if meta.is_file() {
                    sig.push((name, meta.modified().ok(), meta.len()));
                }
            }
        }
    }
    sig.sort_by(|a, b| a.0.cmp(&b.0));
    sig
}

/// 当前启用的有效订阅（按 importedAtMs/id 排序），带目录指纹缓存。
pub fn active_packs(rules_dir: &Path) -> Vec<V2CompiledPack> {
    let signature = subs_dir_signature(rules_dir);
    if let Ok(guard) = ACTIVE_PACKS.lock() {
        if let Some(cache) = guard.as_ref() {
            if cache.dir == rules_dir && cache.signature == signature {
                return cache.packs.clone();
            }
        }
    }
    let scan = scan_subscriptions(rules_dir);
    let packs: Vec<V2CompiledPack> = scan
        .wrappers
        .into_iter()
        .filter(|w| w.enabled)
        .map(|w| w.pack)
        .collect();
    if let Ok(mut guard) = ACTIVE_PACKS.lock() {
        *guard = Some(ActivePacksCache {
            dir: rules_dir.to_path_buf(),
            signature,
            packs: packs.clone(),
        });
    }
    packs
}

/// 清订阅派生缓存。
pub fn clear_subscription_caches() {
    if let Ok(mut guard) = ACTIVE_PACKS.lock() {
        *guard = None;
    }
}

// ===== 动态白名单与快照 =====

struct WatchedState {
    initialized: bool,
    valid: bool,
    version: u64,
    last_valid_version: u64,
    invalid_seq: u64,
    rescue_blocked: bool,
    watch: Vec<String>,
    notice: Vec<String>,
    ocr: Vec<String>,
    rules_dir: Option<PathBuf>,
}

impl WatchedState {
    const fn new() -> Self {
        WatchedState {
            initialized: false,
            valid: false,
            version: 0,
            last_valid_version: 0,
            invalid_seq: 0,
            rescue_blocked: false,
            watch: Vec::new(),
            notice: Vec::new(),
            ocr: Vec::new(),
            rules_dir: None,
        }
    }
}

#[cfg(not(test))]
static WATCHED: Mutex<WatchedState> = Mutex::new(WatchedState::new());

#[cfg(test)]
thread_local! {
    static WATCHED: Mutex<WatchedState> = const { Mutex::new(WatchedState::new()) };
}

fn with_watched<R>(f: impl FnOnce(&mut WatchedState) -> R) -> R {
    #[cfg(not(test))]
    {
        match WATCHED.lock() {
            Ok(mut guard) => f(&mut guard),
            Err(poisoned) => f(&mut poisoned.into_inner()),
        }
    }
    #[cfg(test)]
    {
        WATCHED.with(|cell| match cell.lock() {
            Ok(mut guard) => f(&mut guard),
            Err(poisoned) => f(&mut poisoned.into_inner()),
        })
    }
}

fn wall_clock_ms() -> i64 {
    SystemTime::now()
        .duration_since(SystemTime::UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

fn marker_exists(rules_dir: &Path) -> bool {
    std::fs::symlink_metadata(rules_dir.join(ROLLBACK_INCOMPLETE_MARKER)).is_ok()
}

fn snapshot_path(rules_dir: &Path) -> PathBuf {
    rules_dir.join(SNAPSHOT_FILE)
}

fn remove_or_stale_snapshot(rules_dir: &Path, opid: &str) {
    let path = snapshot_path(rules_dir);
    if std::fs::symlink_metadata(&path).is_err() {
        return;
    }
    if std::fs::remove_file(&path).is_err() {
        let safe: String = opid
            .chars()
            .filter(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-'))
            .collect();
        let safe = if safe.is_empty() {
            "recovery".to_string()
        } else {
            safe
        };
        let stale = rules_dir.join(format!(".watched_snapshot.stale-{safe}"));
        let _ = std::fs::rename(&path, &stale);
    }
}

fn invalid_version_of(state: &WatchedState) -> u64 {
    let seq = state.invalid_seq.max(1) & !INVALID_HIGH_BIT;
    INVALID_HIGH_BIT | seq
}

fn mark_invalid_locked(state: &mut WatchedState, rules_dir: Option<&Path>, opid: &str) {
    if state.valid || state.invalid_seq == 0 {
        state.invalid_seq = state.invalid_seq.wrapping_add(1).max(1);
    }
    state.valid = false;
    state.watch.clear();
    state.notice.clear();
    state.ocr.clear();
    state.initialized = true;
    if let Some(dir) = rules_dir {
        state.rules_dir = Some(dir.to_path_buf());
        remove_or_stale_snapshot(dir, opid);
    }
}

fn push_unique(target: &mut Vec<String>, value: &str) {
    if !target.iter().any(|v| v == value) {
        target.push(value.to_string());
    }
}

fn compute_sets(
    wrappers: &[SubscriptionWrapper],
    overrides: &Overrides,
) -> (Vec<String>, Vec<String>, Vec<String>, Vec<String>) {
    let mut watch: Vec<String> = catalog::active_watched_packages()
        .into_iter()
        .map(str::to_string)
        .collect();
    let mut notice: Vec<String> = catalog::builtin_notice_packages()
        .into_iter()
        .map(str::to_string)
        .collect();
    let mut ocr: Vec<String> = BUILTIN_OCR_PACKAGES
        .iter()
        .map(|s| (*s).to_string())
        .collect();
    for wrapper in wrappers.iter().filter(|w| w.enabled) {
        for app in &wrapper.pack.apps {
            for rule in &app.rules {
                for pkg in &app.package_names {
                    if !rstar_autoparse::v2schema::is_allowed_v2_pkg_spec_for_mode(pkg, rule.mode) {
                        continue;
                    }
                    if !overrides.scene_enabled(pkg, &rule.scene) {
                        continue;
                    }
                    if !overrides.mode_enabled(pkg, &rule.scene, rule.mode) {
                        continue;
                    }
                    match rule.mode {
                        RuleMode::A11y => push_unique(&mut watch, pkg),
                        RuleMode::Notice => push_unique(&mut notice, pkg),
                        RuleMode::Ocr => push_unique(&mut ocr, pkg),
                    }
                }
            }
        }
    }
    let mut warnings = Vec::new();
    if watch.len() > MAX_WATCH_PACKAGES {
        watch.truncate(MAX_WATCH_PACKAGES);
        warnings.push("watched_set_limit_exceeded".to_string());
    }
    if notice.len() > MAX_NOTICE_PACKAGES {
        notice.truncate(MAX_NOTICE_PACKAGES);
        warnings.push("notice_set_limit_exceeded".to_string());
    }
    if ocr.len() > MAX_OCR_PACKAGES {
        ocr.truncate(MAX_OCR_PACKAGES);
        warnings.push("ocr_set_limit_exceeded".to_string());
    }
    (watch, notice, ocr, warnings)
}

fn snapshot_text(version: u64, watch: &[String], notice: &[String], ocr: &[String]) -> String {
    let mut out = String::new();
    out.push_str("schema=1\n");
    out.push_str(&format!("version={version}\n"));
    for value in watch {
        out.push_str(&format!("watch={value}\n"));
    }
    for value in notice {
        out.push_str(&format!("notice={value}\n"));
    }
    for value in ocr {
        out.push_str(&format!("ocr={value}\n"));
    }
    out
}

fn write_snapshot_atomic(
    rules_dir: &Path,
    version: u64,
    watch: &[String],
    notice: &[String],
    ocr: &[String],
) -> Result<(), String> {
    std::fs::create_dir_all(rules_dir).map_err(|_| "storage_error".to_string())?;
    let path = snapshot_path(rules_dir);
    let text = snapshot_text(version, watch, notice, ocr);
    replace_file_atomic(&path, text.as_bytes())
}

struct RefreshComputed {
    scan: SubscriptionScan,
    watch: Vec<String>,
    notice: Vec<String>,
    ocr: Vec<String>,
    set_warnings: Vec<String>,
    overrides_warning: Option<String>,
}

fn compute_from_disk(rules_dir: &Path) -> RefreshComputed {
    let scan = scan_subscriptions(rules_dir);
    let (overrides, status) = crate::overrides::load_overrides_with_status(rules_dir);
    let (watch, notice, ocr, set_warnings) = compute_sets(&scan.wrappers, &overrides);
    RefreshComputed {
        scan,
        watch,
        notice,
        ocr,
        set_warnings,
        overrides_warning: status.warning,
    }
}

fn same_sets(state: &WatchedState, watch: &[String], notice: &[String], ocr: &[String]) -> bool {
    state.watch == watch && state.notice == notice && state.ocr == ocr
}

/// 刷新结果（FRB DTO 构建用）。
#[derive(Debug, Clone)]
pub struct WatchedRefresh {
    /// 当前有效/失效 version。
    pub version: u64,
    /// 当前三类集合（失效时为空）。
    pub watch: Vec<String>,
    /// 通知集合。
    pub notice: Vec<String>,
    /// OCR 集合。
    pub ocr: Vec<String>,
    /// 订阅/覆盖加载 warnings。
    pub warnings: Vec<String>,
    /// 有效 wrapper 数（含停用）。
    pub pack_count: u32,
}

fn refresh_locked_internal(
    rules_dir: &Path,
    force_rebuild: bool,
) -> Result<WatchedRefresh, String> {
    if marker_exists(rules_dir) || with_watched(|s| s.rescue_blocked) {
        with_watched(|state| {
            state.rescue_blocked = true;
            mark_invalid_locked(state, Some(rules_dir), &format!("{}", wall_clock_ms()));
        });
        return Err("rollback_incomplete".to_string());
    }
    let computed = compute_from_disk(rules_dir);
    let mut warnings = computed.scan.warnings.clone();
    warnings.extend(computed.set_warnings);
    if let Some(w) = computed.overrides_warning.as_ref() {
        warnings.push(w.clone());
    }
    with_watched(|state| {
        state.rules_dir = Some(rules_dir.to_path_buf());
        let invalid_before = !state.valid && (state.invalid_seq > 0 || state.initialized);
        let force = force_rebuild || invalid_before;
        let changed =
            !state.valid || !same_sets(state, &computed.watch, &computed.notice, &computed.ocr);
        let need_write = !state.valid || changed || force;
        if !need_write {
            state.initialized = true;
            return Ok(WatchedRefresh {
                version: state.version,
                watch: state.watch.clone(),
                notice: state.notice.clone(),
                ocr: state.ocr.clone(),
                warnings,
                pack_count: computed.scan.wrappers.len() as u32,
            });
        }
        let next_version = if force {
            state.last_valid_version.saturating_add(1).max(1)
        } else if state.valid {
            state.version.saturating_add(1).max(1)
        } else {
            state.last_valid_version.saturating_add(1).max(1)
        };
        if write_snapshot_atomic(
            rules_dir,
            next_version,
            &computed.watch,
            &computed.notice,
            &computed.ocr,
        )
        .is_err()
        {
            if state.valid && same_sets(state, &computed.watch, &computed.notice, &computed.ocr) {
                return Ok(WatchedRefresh {
                    version: state.version,
                    watch: state.watch.clone(),
                    notice: state.notice.clone(),
                    ocr: state.ocr.clone(),
                    warnings,
                    pack_count: computed.scan.wrappers.len() as u32,
                });
            }
            mark_invalid_locked(state, Some(rules_dir), &format!("{}", wall_clock_ms()));
            return Err("storage_error".to_string());
        }
        state.initialized = true;
        state.valid = true;
        state.version = next_version;
        state.last_valid_version = next_version;
        state.watch = computed.watch;
        state.notice = computed.notice;
        state.ocr = computed.ocr;
        Ok(WatchedRefresh {
            version: next_version,
            watch: state.watch.clone(),
            notice: state.notice.clone(),
            ocr: state.ocr.clone(),
            warnings,
            pack_count: computed.scan.wrappers.len() as u32,
        })
    })
}

/// 正常刷新入口（FRB `reload_subscriptions`/`invalidate_rule_caches`）：
/// 恢复门活动时拒绝；见到待救援标记拒绝并保持失效。
pub fn refresh_watched(rules_dir: &Path, force_rebuild: bool) -> Result<WatchedRefresh, String> {
    if crate::recovery_gate::is_active() {
        with_watched(|state| {
            mark_invalid_locked(state, Some(rules_dir), "recovery");
        });
        return Err("recovery_active".to_string());
    }
    refresh_locked_internal(rules_dir, force_rebuild)
}

/// 恢复临界区内的内部无门重载（规则 `Committed`/`RolledBack` 重建使用）：
/// 不取恢复门、不调公开入口；写盘成功后才置有效。
pub fn reload_subscriptions_locked(rules_dir: &Path) -> Result<WatchedRefresh, String> {
    refresh_locked_internal(rules_dir, true)
}

/// 将状态置失效并移出旧快照（恢复提交前调用）。
///
/// 每次调用都递增 `invalid_seq`（即使此前已失效），保证新的失效 version
/// 与旧有效 version 及此前失效值都不同；`last_valid_version` 保持不变。
pub fn invalidate_for_recovery(rules_dir: &Path, opid: &str) {
    with_watched(|state| {
        state.invalid_seq = state.invalid_seq.wrapping_add(1).max(1);
        state.valid = false;
        state.watch.clear();
        state.notice.clear();
        state.ocr.clear();
        state.initialized = true;
        state.rules_dir = Some(rules_dir.to_path_buf());
        remove_or_stale_snapshot(rules_dir, opid);
    });
}

/// 进程内是否处于待救援状态（`rescue_blocked`）。
pub fn rescue_blocked() -> bool {
    with_watched(|state| state.rescue_blocked)
}

/// 立即在进程内置 `rescue_blocked=true`、失效并移出旧快照（不依赖磁盘标记）。
pub fn mark_rescue_blocked(rules_dir: &Path) {
    let opid = format!("{}", wall_clock_ms());
    with_watched(|state| {
        state.rescue_blocked = true;
        state.rules_dir = Some(rules_dir.to_path_buf());
        mark_invalid_locked(state, Some(rules_dir), &opid);
    });
}

/// 保存/恢复路径标记同步：`open_db` 启动时检查 `.rollback-incomplete`。
/// 只置位不清除；见标记时令状态失效并移出旧快照，不扫描残 live。
pub fn sync_marker_on_open_db(rules_dir: &Path) {
    if !marker_exists(rules_dir) {
        return;
    }
    with_watched(|state| {
        state.rescue_blocked = true;
        state.rules_dir = Some(rules_dir.to_path_buf());
        mark_invalid_locked(state, Some(rules_dir), &format!("{}", wall_clock_ms()));
    });
}

/// 清除待救援状态（仅成功 `Committed` 且磁盘标记删除后由恢复路径调用）。
pub fn clear_rescue_blocked() {
    with_watched(|state| state.rescue_blocked = false);
}

/// JNI `nativeRefreshWatched` 实现：非阻塞 `recovery_gate::try_read()` 探测，
/// 失败/待救援/标记存在均返回高位置 1 的失效 version；成功则正常重算。
pub fn native_refresh_watched(files_dir: &Path) -> u64 {
    let rules_dir = files_dir.join("rules");
    let _read_guard = match crate::recovery_gate::try_read() {
        Ok(guard) => guard,
        Err(_) => {
            return with_watched(|state| {
                state.rules_dir = Some(rules_dir);
                invalid_version_of(state)
            });
        }
    };
    match refresh_locked_internal(&rules_dir, false) {
        Ok(refresh) => refresh.version,
        Err(_) => with_watched(|state| {
            state.rules_dir = Some(rules_dir);
            invalid_version_of(state)
        }),
    }
}

/// JNI `nativeWatchedVersion` 实现。
pub fn native_watched_version() -> u64 {
    if crate::recovery_gate::is_active() {
        return with_watched(|state| invalid_version_of(state));
    }
    with_watched(|state| {
        let dir = state.rules_dir.clone();
        if dir.as_deref().is_some_and(marker_exists) {
            if state.valid || state.invalid_seq == 0 {
                mark_invalid_locked(state, dir.as_deref(), &format!("{}", wall_clock_ms()));
            }
            return invalid_version_of(state);
        }
        if state.rescue_blocked {
            return invalid_version_of(state);
        }
        if !state.initialized {
            return 0;
        }
        if state.valid {
            state.version
        } else {
            invalid_version_of(state)
        }
    })
}

/// JNI `nativeIsWatchedPackage` 兼容回退：有效状态查 watch；否则回退内置活跃集合。
pub fn jni_is_watched_package(pkg: &str) -> bool {
    let fallback = || ActiveWatchFallback::contains(pkg);
    if crate::recovery_gate::is_active() {
        return fallback();
    }
    let state_info = with_watched(|state| {
        if !state.initialized || !state.valid || state.rescue_blocked {
            return None;
        }
        if state.rules_dir.as_deref().is_some_and(marker_exists) {
            return None;
        }
        Some(state.watch.clone())
    });
    match state_info {
        Some(watch) => package_in_set(pkg, &watch),
        None => fallback(),
    }
}

struct ActiveWatchFallback;

impl ActiveWatchFallback {
    fn contains(pkg: &str) -> bool {
        active_watched_packages_ref()
            .iter()
            .any(|pattern| pattern_matches(pattern, pkg))
    }
}

fn active_watched_packages_ref() -> Vec<&'static str> {
    let mut out: Vec<&'static str> = Vec::new();
    for (_, patterns) in ACTIVE_WATCHED_APPS {
        for p in *patterns {
            if !out.contains(p) {
                out.push(*p);
            }
        }
    }
    out
}

fn pattern_matches(pattern: &str, pkg: &str) -> bool {
    if pattern.ends_with('.') {
        pkg.starts_with(pattern)
    } else {
        pkg == pattern
    }
}

fn package_in_set(pkg: &str, set: &[String]) -> bool {
    if set.iter().any(|p| p == pkg) {
        return true;
    }
    let mut best: Option<(usize, &str)> = None;
    for candidate in set {
        if candidate.ends_with('.') && pkg.starts_with(candidate.as_str()) {
            let len = candidate.len();
            if best.is_none_or(|(best_len, _)| len > best_len) {
                best = Some((len, candidate.as_str()));
            }
        }
    }
    best.is_some()
}

/// 清空/重置 watched 状态（仅测试使用）。
#[cfg(test)]
pub(crate) fn reset_watched_state_for_tests() {
    clear_subscription_caches();
    crate::overrides::clear_overrides_cache();
    crate::rules::clear_rules_cache();
    with_watched(|state| {
        *state = WatchedState::new();
    });
}

// ===== 目录/FRB 入口辅助 =====

// ===== 目录 DTO 构建 =====

fn mode_dto(mode: RuleMode) -> RuleModeDto {
    match mode {
        RuleMode::A11y => RuleModeDto::A11y,
        RuleMode::Notice => RuleModeDto::Notice,
        RuleMode::Ocr => RuleModeDto::Ocr,
    }
}

struct NormalizedVersionFields {
    names_any: Vec<String>,
    codes_any: Vec<i64>,
    exclude_codes: Vec<i64>,
}

fn normalized_version_fields(version: &VersionConstraint) -> NormalizedVersionFields {
    let mut names_any = version.names_any.clone();
    names_any.sort_by(|a, b| a.as_bytes().cmp(b.as_bytes()));
    let mut codes_any = version.codes_any.clone();
    codes_any.sort_unstable();
    let mut exclude_codes = version.exclude_codes.clone();
    exclude_codes.sort_unstable();
    NormalizedVersionFields {
        names_any,
        codes_any,
        exclude_codes,
    }
}

fn version_dto_sub(rule_id: &str, mode: RuleMode, version: &VersionConstraint) -> RuleVersionDto {
    let kind = version.kind();
    let fields = normalized_version_fields(version);
    let (summary_key, summary_arg) = match kind {
        "none" => ("ruleVersionNone", None),
        "prefix" => ("ruleVersionPrefix", version.prefix.clone()),
        "names" => ("ruleVersionNames", Some(fields.names_any.join(", "))),
        _ => ("ruleVersionCodes", None),
    };
    RuleVersionDto {
        rule_id: rule_id.to_string(),
        mode: mode_dto(mode),
        kind: kind.to_string(),
        prefix: version.prefix.clone(),
        names_any: fields.names_any,
        codes_min: version.codes_min,
        codes_max: version.codes_max,
        codes_any: fields.codes_any,
        exclude_codes: fields.exclude_codes,
        summary_key: summary_key.to_string(),
        summary_arg,
    }
}

fn version_groups_dto(app: &rstar_autoparse::v2compile::V2CompiledApp) -> Vec<RuleVersionGroupDto> {
    rstar_autoparse::rule_common::version_groups(&app.rules)
        .into_iter()
        .map(|group| {
            let fields = normalized_version_fields(&group.constraint);
            RuleVersionGroupDto {
                id: group.id,
                kind: group.constraint.kind().to_string(),
                prefix: group.constraint.prefix.clone(),
                names_any: fields.names_any,
                codes_min: group.constraint.codes_min,
                codes_max: group.constraint.codes_max,
                codes_any: fields.codes_any,
                exclude_codes: fields.exclude_codes,
                rule_count: group.rule_count,
            }
        })
        .collect()
}

fn override_flag(values: &[bool], any_key: bool) -> (bool, bool) {
    let all_true = !values.is_empty() && values.iter().all(|v| *v);
    let any_true = values.iter().any(|v| *v);
    (all_true, any_key && any_true && !all_true)
}

fn canonical_visible(key: &str) -> bool {
    ACTIVE_WATCHED_APPS.iter().any(|(k, _)| *k == key)
}

/// 构建 `RuleCatalogDto`（无 IO 错误时也返回；覆盖 warnings 只含行号+错误码）。
pub fn rule_catalog_at(rules_dir: Option<&Path>) -> RuleCatalogDto {
    let (overrides, mut overrides_status) = match rules_dir {
        Some(dir) => crate::overrides::load_overrides_with_status(dir),
        None => (
            Overrides::empty(),
            crate::overrides::OverridesStatus {
                loaded: false,
                warning: None,
            },
        ),
    };
    let wrappers = match rules_dir {
        Some(dir) => scan_subscriptions(dir).wrappers,
        None => Vec::new(),
    };
    let mut mixed_any = false;
    let mut apps: Vec<RuleAppDto> = Vec::new();

    for app in CANONICAL_APPS {
        let active = canonical_visible(app.key);
        let watch_status = active;
        let packages: Vec<String> = app
            .packages
            .iter()
            .map(|p| p.pattern().to_string())
            .collect();
        let probe_packages: Vec<String> = app
            .probe_packages
            .iter()
            .map(|s| (*s).to_string())
            .collect();
        let override_keys: Vec<String> =
            app.override_keys.iter().map(|s| (*s).to_string()).collect();
        let ignore_flags: Vec<bool> = override_keys
            .iter()
            .map(|k| overrides.ignore_version(k))
            .collect();
        let (ignore_version, mixed) = override_flag(&ignore_flags, override_keys.len() > 1);
        mixed_any |= mixed;

        // 系统行只保留 App 开关与包名事实；规则与场景由订阅包提供（ADR-0101）。
        let active_modes: Vec<RuleModeDto> = Vec::new();
        let scenes: Vec<RuleSceneDto> = Vec::new();
        let has_version_constraints = false;
        apps.push(RuleAppDto {
            key: app.key.to_string(),
            packages,
            probe_packages,
            override_keys,
            watched: watch_status,
            visible_in_app_tab: active,
            active_modes,
            has_version_constraints,
            ignore_version,
            builtin: true,
            subscription_id: None,
            display_name: None,
            version_groups: Vec::new(),
            selected_version_group: None,
            version_group_fallback: false,
            scenes,
        });
    }

    for wrapper in &wrappers {
        for (app_index, app) in wrapper.pack.apps.iter().enumerate() {
            let key = format!("sub:{}:{}", wrapper.pack.id, app_index);
            let override_keys = app.package_names.clone();
            let packages = app.package_names.clone();
            let probe_packages: Vec<String> = app
                .package_names
                .iter()
                .filter(|p| !p.ends_with('.'))
                .cloned()
                .collect();
            let ignore_flags: Vec<bool> = override_keys
                .iter()
                .map(|k| overrides.ignore_version(k))
                .collect();
            let (ignore_version, mixed) = override_flag(&ignore_flags, override_keys.len() > 1);
            mixed_any |= mixed;
            let visible = wrapper.enabled && !app.rules.is_empty();
            let watched = wrapper.enabled
                && app.rules.iter().any(|rule| {
                    rule.mode == RuleMode::A11y
                        && override_keys.iter().any(|k| {
                            overrides.scene_enabled(k, &rule.scene)
                                && overrides.mode_enabled(k, &rule.scene, rule.mode)
                        })
                });
            let mut active_modes: Vec<RuleModeDto> = Vec::new();
            let mut scenes: Vec<RuleSceneDto> = Vec::new();
            let mut has_version_constraints = false;
            let version_groups = version_groups_dto(app);
            let selected_version_group = overrides.version_group_scoped(&key).map(str::to_string);
            let version_group_fallback = selected_version_group
                .as_deref()
                .is_some_and(|id| !version_groups.iter().any(|group| group.id == id));
            for scene in &app.scenes {
                let scene_rules: Vec<_> =
                    app.rules.iter().filter(|r| r.scene == scene.id).collect();
                if scene_rules.is_empty() {
                    continue;
                }
                let scene_enabled = override_keys
                    .iter()
                    .all(|k| overrides.scene_enabled(k, &scene.id));
                let mut declared: Vec<RuleMode> = Vec::new();
                for rule in &scene_rules {
                    if !declared.contains(&rule.mode) {
                        declared.push(rule.mode);
                    }
                }
                let mut modes: Vec<RuleModeStateDto> = Vec::new();
                for mode in declared {
                    let mode_enabled = override_keys
                        .iter()
                        .all(|k| overrides.mode_enabled(k, &scene.id, mode));
                    if visible
                        && scene_enabled
                        && mode_enabled
                        && !active_modes.contains(&mode_dto(mode))
                    {
                        active_modes.push(mode_dto(mode));
                    }
                    modes.push(RuleModeStateDto {
                        mode: mode_dto(mode),
                        enabled: mode_enabled,
                    });
                }
                let versions: Vec<RuleVersionDto> = scene_rules
                    .iter()
                    .map(|rule| {
                        let dto = version_dto_sub(&rule.id, rule.mode, &rule.version);
                        if dto.kind != "none" {
                            has_version_constraints = true;
                        }
                        dto
                    })
                    .collect();
                let builtin_scene = SCENES.iter().find(|s| s.id == scene.id);
                scenes.push(RuleSceneDto {
                    id: scene.id.clone(),
                    name_key: builtin_scene.map(|s| s.name_key.to_string()),
                    name: scene.name.clone(),
                    name_en: scene.name_en.clone(),
                    aliases: scene.aliases.clone(),
                    enabled: scene_enabled,
                    modes,
                    versions,
                    source: format!("subscription:{}", wrapper.pack.id),
                });
            }
            apps.push(RuleAppDto {
                key,
                packages,
                probe_packages,
                override_keys,
                watched,
                visible_in_app_tab: visible,
                active_modes,
                has_version_constraints,
                ignore_version,
                builtin: false,
                subscription_id: Some(wrapper.pack.id.clone()),
                display_name: wrapper
                    .display_name
                    .clone()
                    .or_else(|| Some(wrapper.pack.name.clone())),
                version_groups,
                selected_version_group,
                version_group_fallback,
                scenes,
            });
        }
    }

    if mixed_any {
        let warning = match overrides_status.warning.take() {
            Some(existing) if !existing.is_empty() => format!("{existing}; mixed_app_override"),
            _ => "mixed_app_override".to_string(),
        };
        overrides_status.warning = Some(warning);
    }

    RuleCatalogDto {
        schema_version: 1,
        apps,
        overrides: crate::api::OverridesStatusDto {
            loaded: overrides_status.loaded,
            warning: overrides_status.warning,
        },
    }
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used, clippy::expect_used)]

    use super::*;
    use std::sync::atomic::{AtomicU64, Ordering};

    static SEQ: AtomicU64 = AtomicU64::new(1);

    fn temp_dir(label: &str) -> PathBuf {
        let n = SEQ.fetch_add(1, Ordering::SeqCst);
        let dir = std::env::temp_dir().join(format!(
            "rstar-sub-test-{}-{}-{}",
            std::process::id(),
            label,
            n
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn sample_pack_json(id: &str, version: u64, pkg: &str, mode: &str, scene: &str) -> String {
        let source = match mode {
            "ocr" => "ocr.lines",
            "notice" => "notice.texts",
            _ => "a11y.texts",
        };
        format!(
            r#"{{
  "schema": 2,
  "id": "{id}",
  "name": "Sample rules",
  "version": {version},
  "minEngine": 2,
  "updateUrl": "https://example.com/rules.json",
  "apps": [
    {{
      "packageNames": ["{pkg}"],
      "name": "Sample",
      "scenes": [
        {{"id": "{scene}", "name": "Pay", "nameEn": "Pay", "aliases": ["p"]}}
      ],
      "rules": [
        {{
          "id": "sample.rule",
          "name": "Sample rule",
          "mode": "{mode}",
          "scene": "{scene}",
          "when": {{"all": [{{"source": "{source}", "op": "contains", "text": "PAY_OK"}}]}},
          "steps": [
            {{"op": "transform", "as": "amtText", "source": "literal", "value": "9.90", "ops": [{{"op": "trim"}}]}},
            {{"op": "extract", "as": "amount", "source": "value:amtText", "kind": "decimal", "required": true}}
          ],
          "emit": {{"type": "expense", "amount": "{{amount}}", "currency": "CNY"}}
        }}
      ]
    }}
  ]
}}"#
        )
    }

    #[test]
    fn import_scans_and_hash_filename() {
        reset_watched_state_for_tests();
        let dir = temp_dir("import");
        let raw = sample_pack_json("example.pack", 1, "com.example.pay", "a11y", "example.pay");
        let wrapper = import_pack(
            &dir,
            raw.as_bytes(),
            "file",
            None,
            Some("rules.json"),
            Some("My rules"),
            1000,
            false,
        )
        .unwrap();
        assert_eq!(wrapper.pack.id, "example.pack");
        let path = subscriptions_dir(&dir).join(format!("{}.json", sha256_hex(b"example.pack")));
        assert!(path.exists());
        let scan = scan_subscriptions(&dir);
        assert_eq!(scan.wrappers.len(), 1);
        assert!(scan.corrupt.is_empty());
        assert_eq!(scan.wrappers[0].display_name.as_deref(), Some("My rules"));
        // 同 id 未确认更新 → duplicate_subscription_id
        assert_eq!(
            import_pack(
                &dir,
                raw.as_bytes(),
                "file",
                None,
                Some("rules.json"),
                None,
                2000,
                false
            )
            .unwrap_err(),
            "duplicate_subscription_id"
        );
        // 版本未前进 → version_not_advanced
        assert_eq!(
            import_pack(
                &dir,
                raw.as_bytes(),
                "file",
                None,
                Some("rules.json"),
                None,
                2000,
                true
            )
            .unwrap_err(),
            "version_not_advanced"
        );
        let raw2 = sample_pack_json("example.pack", 2, "com.example.pay", "a11y", "example.pay");
        let updated = import_pack(
            &dir,
            raw2.as_bytes(),
            "file",
            None,
            Some("rules.json"),
            None,
            2000,
            true,
        )
        .unwrap();
        assert_eq!(updated.pack.version, 2);
        assert!(updated.enabled);
        assert_eq!(updated.display_name.as_deref(), Some("My rules"));
        assert_eq!(updated.imported_at_ms, 1000);
        assert_eq!(updated.updated_at_ms, 2000);
    }

    #[test]
    fn corrupt_file_isolated_and_delete_keeps_override() {
        reset_watched_state_for_tests();
        let dir = temp_dir("corrupt");
        let sub_dir = subscriptions_dir(&dir);
        std::fs::create_dir_all(&sub_dir).unwrap();
        let bad_key = sha256_hex(b"bad");
        std::fs::write(sub_dir.join(format!("{bad_key}.json")), b"{bad").unwrap();
        std::fs::write(sub_dir.join("unknown.tmp"), b"x").unwrap();
        let scan = scan_subscriptions(&dir);
        assert_eq!(scan.wrappers.len(), 0);
        assert_eq!(scan.corrupt.len(), 1);
        assert_eq!(scan.warnings, vec!["file 1: invalid_json".to_string()]);
        let dtos = subscription_dtos(&dir);
        assert_eq!(dtos.len(), 1);
        assert!(!dtos[0].valid);
        delete_subscription_file(&dir, &bad_key).unwrap();
        assert!(!sub_dir.join(format!("{bad_key}.json")).exists());
        assert!(sub_dir.join("unknown.tmp").exists());
    }

    #[test]
    fn json5_zip_and_strict_probe_errors() {
        let dir = temp_dir("probe");
        for json5 in [
            br#"{
  // comment
  schema: 1
}"#
            .as_slice(),
            b"{'schema': 1}",
            b"{schema: 1}",
            b"{\"schema\": 1,}",
        ] {
            assert_eq!(
                import_pack(&dir, json5, "file", None, Some("x.json"), None, 1, false).unwrap_err(),
                "json5_unsupported"
            );
        }
        let zip = [0x1f, 0x8b, 0x00, 0x01];
        assert_eq!(
            import_pack(&dir, &zip, "file", None, Some("x.gz"), None, 1, false).unwrap_err(),
            "zip_unsupported"
        );
        // 严格 JSON 缺 schema/必填字段走 invalid_json，不再有第三方专有码。
        assert_eq!(
            import_pack(
                &dir,
                br#"{"id":"a","name":"n","version":1,"minEngine":1,"apps":[]}"#,
                "file",
                None,
                Some("x.json"),
                None,
                1,
                false
            )
            .unwrap_err(),
            "invalid_json"
        );
        // 严格 JSON 未知/已删键按未知键扫描归 unsupported_rule_feature。
        let old_style = sample_pack_json("old.pack", 1, "com.a", "a11y", "example.pay")
            .replace("\"packageNames\"", "\"modes\":[\"a11y\"],\"packageNames\"");
        assert_eq!(
            import_pack(
                &dir,
                old_style.as_bytes(),
                "file",
                None,
                Some("old.json"),
                None,
                1,
                false
            )
            .unwrap_err(),
            "unsupported_rule_feature"
        );
        // 字符串值含 JSON5/旧格式字样不误判。
        let quoted = sample_pack_json("quoted.pack", 1, "com.a", "a11y", "example.pay")
            .replace("Sample rules", "globalGroups // matches /* action */");
        let imported = import_pack(
            &dir,
            quoted.as_bytes(),
            "file",
            None,
            Some("quoted.json"),
            None,
            1,
            false,
        )
        .unwrap();
        assert_eq!(imported.pack.id, "quoted.pack");
    }

    #[test]
    fn rename_enabled_and_delete_wrapper() {
        reset_watched_state_for_tests();
        let dir = temp_dir("crud");
        let raw = sample_pack_json("crud.pack", 1, "com.example.pay", "notice", "example.pay");
        import_pack(
            &dir,
            raw.as_bytes(),
            "link",
            Some("https://example.com/rules.json"),
            None,
            None,
            1000,
            false,
        )
        .unwrap();
        let r = rename_subscription(&dir, "crud.pack", "Renamed").unwrap();
        assert_eq!(r.display_name.as_deref(), Some("Renamed"));
        let r = set_subscription_enabled(&dir, "crud.pack", false).unwrap();
        assert!(!r.enabled);
        delete_subscription(&dir, "crud.pack").unwrap();
        assert!(scan_subscriptions(&dir).wrappers.is_empty());
    }

    #[test]
    fn watched_snapshot_versions_and_override_updates() {
        reset_watched_state_for_tests();
        let dir = temp_dir("watched");
        let raw = sample_pack_json("watch.pack", 1, "com.example.pay", "a11y", "example.pay");
        import_pack(
            &dir,
            raw.as_bytes(),
            "file",
            None,
            Some("rules.json"),
            None,
            1000,
            false,
        )
        .unwrap();
        let refresh = refresh_watched(&dir, false).unwrap();
        assert_eq!(refresh.version, 1);
        assert!(refresh.watch.contains(&"com.example.pay".to_string()));
        assert!(!refresh.notice.contains(&"com.example.pay".to_string()));
        assert!(!refresh.ocr.contains(&"com.example.pay".to_string()));
        let snapshot = std::fs::read_to_string(snapshot_path(&dir)).unwrap();
        assert!(snapshot.contains("schema=1\n"));
        assert!(snapshot.contains("version=1\n"));
        assert!(snapshot.contains("watch=com.example.pay\n"));
        assert!(snapshot.contains("watch=com.tencent.mm\n"));
        assert!(!snapshot.contains("notice=com.example.pay\n"));
        // 内容不变不升版
        let again = refresh_watched(&dir, false).unwrap();
        assert_eq!(again.version, 1);
        // 写覆盖关闭 scene → 集合变化升版
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(
            crate::overrides::overrides_path(&dir),
            "[meta]\nschema = 1\n\n[scene:com.example.pay:example.pay]\nenabled = 0\n",
        )
        .unwrap();
        crate::overrides::clear_overrides_cache();
        let changed = refresh_watched(&dir, false).unwrap();
        assert_eq!(changed.version, 2);
        assert!(!changed.watch.contains(&"com.example.pay".to_string()));
        // 待救援标记 → 拒绝重建、高位置 1
        std::fs::write(dir.join(ROLLBACK_INCOMPLETE_MARKER), "schema=1\n").unwrap();
        assert_eq!(
            refresh_watched(&dir, false).unwrap_err(),
            "rollback_incomplete"
        );
        let v = native_watched_version();
        assert_ne!(v & INVALID_HIGH_BIT, 0);
        assert!(!snapshot_path(&dir).exists());
    }

    #[test]
    fn catalog_visibility_and_modes() {
        reset_watched_state_for_tests();
        let dir = temp_dir("catalog");
        let off = rule_catalog_at(None);
        let alipay = off.apps.iter().find(|a| a.key == "alipay").unwrap();
        assert!(alipay.visible_in_app_tab);
        assert!(alipay.watched);
        assert!(alipay.active_modes.is_empty());
        assert!(alipay.scenes.is_empty());
        let douyin = off.apps.iter().find(|a| a.key == "douyin").unwrap();
        assert!(!douyin.visible_in_app_tab);
        assert!(!douyin.watched);
        assert!(douyin.active_modes.is_empty());

        let raw = sample_pack_json("sub.pack", 1, "com.example.pay", "notice", "example.pay");
        import_pack(
            &dir,
            raw.as_bytes(),
            "file",
            None,
            Some("rules.json"),
            None,
            1000,
            false,
        )
        .unwrap();
        let cat = rule_catalog_at(Some(&dir));
        let sub = cat.apps.iter().find(|a| a.key == "sub:sub.pack:0").unwrap();
        assert!(sub.visible_in_app_tab);
        assert!(!sub.builtin);
        assert!(!sub.watched);
        assert_eq!(sub.active_modes, vec![RuleModeDto::Notice]);
        assert_eq!(sub.scenes.len(), 1);
        assert_eq!(sub.scenes[0].id, "example.pay");
        assert_eq!(sub.scenes[0].source, "subscription:sub.pack");
        assert!(sub.scenes[0].name_key.is_none());

        set_subscription_enabled(&dir, "sub.pack", false).unwrap();
        let cat = rule_catalog_at(Some(&dir));
        let sub = cat.apps.iter().find(|a| a.key == "sub:sub.pack:0").unwrap();
        assert!(!sub.visible_in_app_tab);
        assert!(!sub.watched);
    }

    #[test]
    fn system_catalog_rows_carry_no_rules_and_no_official_means_no_rule() {
        reset_watched_state_for_tests();
        let off = rule_catalog_at(None);
        assert_eq!(off.apps.len(), 10);
        for app in &off.apps {
            assert!(app.builtin, "{}", app.key);
            assert!(app.scenes.is_empty(), "{}", app.key);
            assert!(app.active_modes.is_empty(), "{}", app.key);
            assert!(!app.has_version_constraints, "{}", app.key);
        }

        let rules = rstar_autoparse::Ruleset::builtin();
        let no_subs: &[rstar_autoparse::V2CompiledPack] = &[];
        let cands = rstar_autoparse::RuleCandidates {
            compat_rules: Some(&rules),
            subscriptions: no_subs,
            preferred_pack_id: None,
        };
        let texts = vec!["支付成功".to_string(), "¥23.45".to_string()];
        let pi = rstar_autoparse::PageInput {
            package: "com.tencent.mm",
            activity: "x",
            version: rstar_autoparse::VersionInfo::default(),
            texts: &texts,
            now_ms: 1_760_000_000_000,
            utc_offset_ms: 28_800_000,
            hour: 12,
            extra_ali_activities: &[],
        };
        let a11y = rstar_autoparse::parse_candidates_with_overrides(
            pi,
            &cands,
            &rstar_autoparse::overrides::Overrides::empty(),
        );
        assert_eq!(a11y.page, rstar_autoparse::PageKind::Unknown);
        assert!(a11y.draft.is_none());

        let notice = rstar_autoparse::parse_notification_candidates_with_overrides(
            "com.tencent.mm",
            &texts,
            1_760_000_000_000,
            12,
            rstar_autoparse::VersionInfo::default(),
            &cands,
            &rstar_autoparse::overrides::Overrides::empty(),
        );
        assert_eq!(notice.page, rstar_autoparse::PageKind::Unknown);
        assert!(notice.draft.is_none());

        let lines = vec![
            rstar_autoparse::ocr::OcrLine {
                text: "账单详情".into(),
                left: 0,
                top: 0,
                right: 100,
                bottom: 20,
                conf_permille: 900,
            },
            rstar_autoparse::ocr::OcrLine {
                text: "¥12.00".into(),
                left: 0,
                top: 40,
                right: 100,
                bottom: 60,
                conf_permille: 900,
            },
        ];
        let oi = rstar_autoparse::ocr::OcrInput {
            package: "com.tencent.mm",
            version: rstar_autoparse::VersionInfo::default(),
            lines: &lines,
            now_ms: 1_760_000_000_000,
            utc_offset_ms: 28_800_000,
            hour: 12,
        };
        let ocr_cands = rstar_autoparse::ocr::OcrCandidates {
            subscriptions: no_subs,
            preferred_pack_id: None,
        };
        let err = rstar_autoparse::ocr::parse_ocr_candidates_with_diag(
            &oi,
            &ocr_cands,
            &rstar_autoparse::overrides::Overrides::empty(),
        )
        .unwrap_err();
        assert!(matches!(err, rstar_autoparse::ocr::OcrParseError::NoRule));
    }

    #[test]
    fn watched_state_isolation_and_limits() {
        reset_watched_state_for_tests();
        let dir = temp_dir("limits");
        // 生成 65 个最小包
        for i in 0..MAX_SUB_COUNT {
            let raw = sample_pack_json(
                &format!("p{i}"),
                1,
                "com.example.pay",
                "a11y",
                "example.pay",
            );
            import_pack(
                &dir,
                raw.as_bytes(),
                "file",
                None,
                Some("rules.json"),
                None,
                i as i64,
                false,
            )
            .unwrap();
        }
        let raw = sample_pack_json("p64", 1, "com.example.pay", "a11y", "example.pay");
        assert_eq!(
            import_pack(
                &dir,
                raw.as_bytes(),
                "file",
                None,
                Some("rules.json"),
                None,
                100,
                false
            )
            .unwrap_err(),
            "too_many_subscriptions"
        );
    }

    #[test]
    fn recovery_invalidation_forces_unique_versions_and_marker_sync() {
        reset_watched_state_for_tests();
        let files_dir = temp_dir("recovery-files");
        let dir = files_dir.join("rules");
        std::fs::create_dir_all(&dir).unwrap();
        let raw = sample_pack_json("rec.pack", 1, "com.example.pay", "a11y", "example.pay");
        import_pack(
            &dir,
            raw.as_bytes(),
            "file",
            None,
            Some("rules.json"),
            None,
            1000,
            false,
        )
        .unwrap();
        let r1 = refresh_watched(&dir, false).unwrap();
        assert_eq!(r1.version, 1);
        assert!(snapshot_path(&dir).is_file());

        // 失效：每次递增 invalid_seq，version 高位置 1 且互不相同；快照移出
        invalidate_for_recovery(&dir, "op1");
        let v_inv1 = native_watched_version();
        assert_ne!(v_inv1 & INVALID_HIGH_BIT, 0);
        assert!(!snapshot_path(&dir).exists());
        invalidate_for_recovery(&dir, "op2");
        let v_inv2 = native_watched_version();
        assert_ne!(v_inv2 & INVALID_HIGH_BIT, 0);
        assert_ne!(v_inv1, v_inv2);

        // 恢复后强制重建：version = last_valid_version + 1，恢复有效
        let rebuilt = reload_subscriptions_locked(&dir).unwrap();
        assert_eq!(rebuilt.version, 2);
        assert_eq!(native_watched_version(), 2);
        let snap = std::fs::read_to_string(snapshot_path(&dir)).unwrap();
        assert!(snap.contains("version=2\n"));
        assert!(snap.contains("watch=com.example.pay\n"));

        // 恢复门活动：native_refresh_watched 返回失效高 bit，白名单回退内置集合
        {
            let gate = crate::recovery_gate::enter("test_refresh_gate").unwrap();
            let v = native_refresh_watched(&files_dir);
            assert_ne!(v & INVALID_HIGH_BIT, 0, "{v}");
            assert!(jni_is_watched_package("com.tencent.mm"));
            // 自定义订阅包在恢复门内按内置集合判定（false）
            assert!(!jni_is_watched_package("com.example.pay"));
            drop(gate);
        }

        // 标记存在：即使先前已失效仍须移出旧快照并置 rescue_blocked
        invalidate_for_recovery(&dir, "op3");
        std::fs::write(snapshot_path(&dir), "stale-snapshot").unwrap();
        std::fs::write(dir.join(ROLLBACK_INCOMPLETE_MARKER), "schema=1\n").unwrap();
        sync_marker_on_open_db(&dir);
        assert!(rescue_blocked());
        assert!(!snapshot_path(&dir).exists());
        assert!(refresh_watched(&dir, false).is_err());
        let v = native_watched_version();
        assert_ne!(v & INVALID_HIGH_BIT, 0);
        let vn = native_refresh_watched(&files_dir);
        assert_ne!(vn & INVALID_HIGH_BIT, 0);
        assert!(rescue_blocked());

        // native_refresh_watched 见标记也返回高 bit 且不写快照
        reset_watched_state_for_tests();
        let vn2 = native_refresh_watched(&files_dir);
        assert_ne!(vn2 & INVALID_HIGH_BIT, 0);
        assert!(!snapshot_path(&dir).exists());
        assert!(rescue_blocked());

        // 清除标记与 rescue_blocked 后恢复正常
        std::fs::remove_file(dir.join(ROLLBACK_INCOMPLETE_MARKER)).unwrap();
        reset_watched_state_for_tests();
        let ok = refresh_watched(&dir, false).unwrap();
        assert_eq!(ok.version, 1);
    }

    fn legacy_wrapper_bytes(id: &str, pack_json: &str) -> Vec<u8> {
        let text = format!(
            "{{\"storageVersion\":1,\"enabled\":true,\"importedAtMs\":1000,\"updatedAtMs\":1000,\
             \"sourceKind\":\"file\",\"sourceUrl\":null,\"sourceFileName\":\"legacy.json\",\
             \"updateBaseUrl\":null,\"displayName\":\"Legacy\",\"pack\":{pack_json},\
             \"packSha256\":\"{}\"}}",
            "0".repeat(64)
        );
        let _ = id;
        text.into_bytes()
    }

    #[test]
    fn wrapper_embedded_pack_over_pack_limit_is_file_too_large() {
        reset_watched_state_for_tests();
        let mut pack = String::from(
            r#"{"schema":1,"id":"oversized.pack","name":"Big","version":1,"minEngine":1,"pad":["#,
        );
        let chunk = "a".repeat(4000);
        for i in 0..300 {
            if i > 0 {
                pack.push(',');
            }
            pack.push('"');
            pack.push_str(&chunk);
            pack.push('"');
        }
        pack.push_str("]}");
        assert!(pack.len() > MAX_PACK_BYTES);
        let wrapper = legacy_wrapper_bytes("oversized.pack", &pack);
        assert!(wrapper.len() > MAX_PACK_BYTES);
        assert!(wrapper.len() <= MAX_SUB_BYTES);
        assert_eq!(parse_wrapper_bytes(&wrapper).unwrap_err(), "file_too_large");

        let dir = temp_dir("wrapper-pack-large");
        let sub_dir = subscriptions_dir(&dir);
        std::fs::create_dir_all(&sub_dir).unwrap();
        let key = sha256_hex(b"oversized.pack");
        std::fs::write(sub_dir.join(format!("{key}.json")), &wrapper).unwrap();
        let scan = scan_subscriptions(&dir);
        assert!(scan.wrappers.is_empty());
        assert_eq!(scan.corrupt.len(), 1);
        assert_eq!(scan.corrupt[0].file_key, key);
        assert_eq!(scan.corrupt[0].error_code, "file_too_large");
        assert!(active_packs(&dir).is_empty());
    }

    #[test]
    fn wrapper_raw_pack_span_over_limit_whitespace_padding_rejected() {
        reset_watched_state_for_tests();
        let compact = sample_pack_json("padded.pack", 1, "com.example.pay", "a11y", "padded.pay");
        let mut padded_pack = String::with_capacity(MAX_PACK_BYTES + 4096);
        padded_pack.push('{');
        padded_pack.push_str(&" ".repeat(MAX_PACK_BYTES + 1024));
        padded_pack.push_str(&compact[1..]);
        assert!(padded_pack.len() > MAX_PACK_BYTES);
        // 直接导入路径仍按整文件 ≤1 MiB。
        assert_eq!(
            parse_pack_raw(padded_pack.as_bytes()).unwrap_err(),
            "file_too_large"
        );
        // 规范化后 pack 很小：旧的 canonical-only 检查会放过该输入。
        let pack_value = v1json::parse_raw(padded_pack.as_bytes(), MAX_SUB_BYTES).unwrap();
        let mut canonical = String::new();
        canonical_json(&pack_value, &mut canonical);
        assert!(canonical.len() < MAX_PACK_BYTES);

        let wrapper = legacy_wrapper_bytes("padded.pack", &padded_pack);
        assert!(wrapper.len() <= MAX_SUB_BYTES);
        let (_, span) =
            v1json::parse_raw_with_top_level_span(&wrapper, MAX_SUB_BYTES, "pack").unwrap();
        let (start, end) = span.expect("pack span");
        assert_eq!(&wrapper[start..end], padded_pack.as_bytes());
        assert!(end - start > MAX_PACK_BYTES);

        assert_eq!(parse_wrapper_bytes(&wrapper).unwrap_err(), "file_too_large");
        let dir = temp_dir("wrapper-pack-raw-padding");
        let sub_dir = subscriptions_dir(&dir);
        std::fs::create_dir_all(&sub_dir).unwrap();
        let key = sha256_hex(b"padded.pack");
        std::fs::write(sub_dir.join(format!("{key}.json")), &wrapper).unwrap();
        let scan = scan_subscriptions(&dir);
        assert!(scan.wrappers.is_empty());
        assert_eq!(scan.corrupt.len(), 1);
        assert_eq!(scan.corrupt[0].file_key, key);
        assert_eq!(scan.corrupt[0].error_code, "file_too_large");
        assert!(active_packs(&dir).is_empty());
        let _ = std::fs::remove_dir_all(&dir);

        // 紧凑合法 pack（≤1 MiB）仍可正常解析/扫描，原向量与导入路径不退化。
        let compact_dir = temp_dir("wrapper-pack-compact-ok");
        let compact_raw =
            sample_pack_json("compact.pack", 1, "com.example.pay", "a11y", "compact.pay");
        let imported = import_pack(
            &compact_dir,
            compact_raw.as_bytes(),
            "file",
            None,
            Some("compact.json"),
            None,
            1000,
            false,
        )
        .unwrap();
        assert_eq!(imported.pack.id, "compact.pack");
        let key = sha256_hex(b"compact.pack");
        let wrapper_bytes =
            std::fs::read(subscriptions_dir(&compact_dir).join(format!("{key}.json"))).unwrap();
        assert!(wrapper_bytes.len() <= MAX_PACK_BYTES);
        assert_eq!(
            parse_wrapper_bytes(&wrapper_bytes).unwrap().pack.id,
            "compact.pack"
        );
        let scan = scan_subscriptions(&compact_dir);
        assert_eq!(scan.wrappers.len(), 1);
        assert!(scan.corrupt.is_empty());
        let _ = std::fs::remove_dir_all(&compact_dir);
    }

    #[test]
    fn legacy_wrapper_corrupt_untouched_catalog_and_reimport_recovery() {
        reset_watched_state_for_tests();
        let dir = temp_dir("legacy-wrap");
        let sub_dir = subscriptions_dir(&dir);
        std::fs::create_dir_all(&sub_dir).unwrap();
        let old_removed = r#"{"schema":1,"id":"legacy.removed","name":"Legacy","version":1,"minEngine":1,"apps":[{"packageNames":["com.legacy.pay"],"scenes":[{"id":"legacy.pay"}],"rules":[{"id":"legacy.r1","mode":"a11y","scene":"legacy.pay","when":{},"emit":{"type":"expense","amount":"0","item":"x"}}]}]}"#;
        let old_version_null = r#"{"schema":1,"id":"legacy.nullver","name":"Legacy","version":1,"minEngine":1,"apps":[{"packageNames":["com.legacy.pay"],"scenes":[{"id":"legacy.pay"}],"rules":[{"id":"legacy.r2","mode":"a11y","scene":"legacy.pay","version":null,"when":{},"emit":{"type":"expense","amount":"0"}}]}]}"#;
        let old_builtin = r#"{"schema":1,"id":"legacy.scene","name":"Legacy","version":1,"minEngine":1,"apps":[{"packageNames":["com.legacy.pay"],"scenes":[{"id":"legacy.pay"}],"rules":[{"id":"legacy.r3","mode":"a11y","scene":"wechat.pay_success","when":{},"emit":{"type":"expense","amount":"0"}}]}]}"#;
        let cases = [
            ("legacy.removed", old_removed, "unsupported_schema"),
            ("legacy.nullver", old_version_null, "unsupported_schema"),
            ("legacy.scene", old_builtin, "unsupported_schema"),
        ];
        let mut originals = Vec::new();
        for (id, pack_json, _) in cases {
            let key = sha256_hex(id.as_bytes());
            let bytes = legacy_wrapper_bytes(id, pack_json);
            std::fs::write(sub_dir.join(format!("{key}.json")), &bytes).unwrap();
            originals.push((key, bytes));
        }
        let scan = scan_subscriptions(&dir);
        assert!(scan.wrappers.is_empty());
        assert_eq!(scan.corrupt.len(), 3);
        for (id, _, expected) in cases {
            let key = sha256_hex(id.as_bytes());
            let corrupt = scan
                .corrupt
                .iter()
                .find(|c| c.file_key == key)
                .unwrap_or_else(|| panic!("missing corrupt {id}"));
            assert_eq!(corrupt.error_code, expected, "{id}");
        }
        for (key, bytes) in &originals {
            assert_eq!(
                std::fs::read(sub_dir.join(format!("{key}.json"))).unwrap(),
                *bytes,
                "旧 wrapper 原字节不得被删除或修改"
            );
        }
        assert!(active_packs(&dir).is_empty());
        let dtos = subscription_dtos(&dir);
        assert_eq!(dtos.len(), 3);
        assert!(dtos.iter().all(|d| !d.valid));
        let cat = rule_catalog_at(Some(&dir));
        assert!(!cat.apps.iter().any(|a| a.key.starts_with("sub:")));

        // 重导合法包：同 id 原子替换损坏 wrapper，其余损坏文件与字节不动。
        let valid = sample_pack_json("legacy.removed", 1, "com.legacy.pay", "a11y", "legacy.pay");
        let imported = import_pack(
            &dir,
            valid.as_bytes(),
            "file",
            None,
            Some("legacy.json"),
            None,
            2000,
            false,
        )
        .unwrap();
        assert_eq!(imported.pack.id, "legacy.removed");
        let scan = scan_subscriptions(&dir);
        assert_eq!(scan.wrappers.len(), 1);
        assert_eq!(scan.corrupt.len(), 2);
        let cat = rule_catalog_at(Some(&dir));
        assert!(cat.apps.iter().any(|a| a.key == "sub:legacy.removed:0"));
        for (idx, (key, bytes)) in originals.iter().enumerate().skip(1) {
            let _ = idx;
            assert_eq!(
                std::fs::read(sub_dir.join(format!("{key}.json"))).unwrap(),
                *bytes
            );
        }

        // 更新另一个旧 wrapper：原子替换并保留信封来源元数据。
        let updated = sample_pack_json("legacy.nullver", 2, "com.legacy.pay", "a11y", "legacy.pay");
        let updated_wrapper = update_pack(&dir, updated.as_bytes(), 3000).unwrap();
        assert_eq!(updated_wrapper.pack.id, "legacy.nullver");
        assert_eq!(
            updated_wrapper.source_file_name.as_deref(),
            Some("legacy.json")
        );
        assert_eq!(updated_wrapper.display_name.as_deref(), Some("Legacy"));
        assert_eq!(updated_wrapper.imported_at_ms, 1000);
        assert_eq!(updated_wrapper.updated_at_ms, 3000);
        let scan = scan_subscriptions(&dir);
        assert_eq!(scan.wrappers.len(), 2);
        assert_eq!(scan.corrupt.len(), 1);
        assert_eq!(scan.corrupt[0].error_code, "unsupported_schema");
    }
    #[test]
    fn catalog_exposes_version_groups_selected_and_fallback_per_sub_app() {
        reset_watched_state_for_tests();
        let dir = temp_dir("version-groups");
        let raw = r#"{
  "schema": 2,
  "id": "multi.pack",
  "name": "Multi version",
  "version": 1,
  "minEngine": 2,
  "apps": [
    {
      "packageNames": ["com.a.one"],
      "scenes": [{"id": "example.one", "name": "Example"}],
      "rules": [
        {"id": "r.codes", "mode": "a11y", "scene": "example.one", "version": {"codes": {"min": 100, "max": 200, "any": [150, 100]}}, "when": {"all": [{"source": "a11y.texts", "op": "contains", "text": "PAY_OK"}]}, "steps": [{"op": "transform", "as": "t", "source": "literal", "value": "1.00", "ops": [{"op": "trim"}]}, {"op": "extract", "as": "a", "source": "value:t", "kind": "decimal"}], "emit": {"type": "expense", "amount": "{a}"}},
        {"id": "r.prefix", "mode": "a11y", "scene": "example.one", "version": {"names": {"prefix": "8.0."}, "codes": {"min": 100}}, "when": {"all": [{"source": "a11y.texts", "op": "contains", "text": "PAY_OK"}]}, "steps": [{"op": "transform", "as": "t", "source": "literal", "value": "1.00", "ops": [{"op": "trim"}]}, {"op": "extract", "as": "a", "source": "value:t", "kind": "decimal"}], "emit": {"type": "expense", "amount": "{a}"}},
        {"id": "r.names1", "mode": "a11y", "scene": "example.one", "version": {"names": {"any": ["9.0.0", "8.0.50"]}}, "when": {"all": [{"source": "a11y.texts", "op": "contains", "text": "PAY_OK"}]}, "steps": [{"op": "transform", "as": "t", "source": "literal", "value": "1.00", "ops": [{"op": "trim"}]}, {"op": "extract", "as": "a", "source": "value:t", "kind": "decimal"}], "emit": {"type": "expense", "amount": "{a}"}},
        {"id": "r.names2", "mode": "a11y", "scene": "example.one", "version": {"names": {"any": ["8.0.50", "9.0.0"]}}, "when": {"all": [{"source": "a11y.texts", "op": "contains", "text": "PAY_OK"}]}, "steps": [{"op": "transform", "as": "t", "source": "literal", "value": "1.00", "ops": [{"op": "trim"}]}, {"op": "extract", "as": "a", "source": "value:t", "kind": "decimal"}], "emit": {"type": "expense", "amount": "{a}"}},
        {"id": "r.none", "mode": "a11y", "scene": "example.one", "when": {"all": [{"source": "a11y.texts", "op": "contains", "text": "PAY_OK"}]}, "steps": [{"op": "transform", "as": "t", "source": "literal", "value": "1.00", "ops": [{"op": "trim"}]}, {"op": "extract", "as": "a", "source": "value:t", "kind": "decimal"}], "emit": {"type": "expense", "amount": "{a}"}}
      ]
    },
    {
      "packageNames": ["com.a.two"],
      "scenes": [{"id": "example.two", "name": "Example"}],
      "rules": [
        {"id": "r.two", "mode": "a11y", "scene": "example.two", "version": {"names": {"any": ["1.0.0"]}}, "when": {"all": [{"source": "a11y.texts", "op": "contains", "text": "PAY_OK"}]}, "steps": [{"op": "transform", "as": "t", "source": "literal", "value": "1.00", "ops": [{"op": "trim"}]}, {"op": "extract", "as": "a", "source": "value:t", "kind": "decimal"}], "emit": {"type": "expense", "amount": "{a}"}}
      ]
    }
  ]
}"#;
        import_pack(
            &dir,
            raw.as_bytes(),
            "file",
            None,
            Some("rules.json"),
            None,
            1000,
            false,
        )
        .unwrap();

        let cat = rule_catalog_at(Some(&dir));
        let app0 = cat
            .apps
            .iter()
            .find(|a| a.key == "sub:multi.pack:0")
            .unwrap();
        assert_eq!(app0.version_groups.len(), 4);
        let kinds: Vec<&str> = app0
            .version_groups
            .iter()
            .map(|g| g.kind.as_str())
            .collect();
        assert_eq!(kinds, vec!["names", "prefix", "codes", "none"]);
        let names = &app0.version_groups[0];
        assert_eq!(names.names_any, vec!["8.0.50", "9.0.0"]);
        assert_eq!(names.rule_count, 2);
        assert!(names.prefix.is_none());
        assert!(names.codes_any.is_empty());
        assert_eq!(names.id.len(), 64);
        assert!(names
            .id
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b)));
        let prefix = &app0.version_groups[1];
        assert_eq!(prefix.prefix.as_deref(), Some("8.0."));
        assert_eq!(prefix.codes_min, Some(100));
        assert_eq!(prefix.rule_count, 1);
        let codes = &app0.version_groups[2];
        assert_eq!(codes.codes_min, Some(100));
        assert_eq!(codes.codes_max, Some(200));
        assert_eq!(codes.codes_any, vec![100, 150]);
        assert!(codes.exclude_codes.is_empty());
        assert_eq!(codes.rule_count, 1);
        let none = &app0.version_groups[3];
        assert_eq!(none.kind, "none");
        assert_eq!(none.rule_count, 1);
        assert!(app0.selected_version_group.is_none());
        assert!(!app0.version_group_fallback);
        let app1 = cat
            .apps
            .iter()
            .find(|a| a.key == "sub:multi.pack:1")
            .unwrap();
        assert_eq!(app1.version_groups.len(), 1);
        let two_id = app1.version_groups[0].id.clone();
        let names_id = names.id.clone();
        let stale_id = "f".repeat(64);
        assert_ne!(two_id, names_id);
        assert_eq!(stale_id.len(), 64);

        // 两个订阅 app 条目独立选择；内置 wechat 忽略 version 段且 DTO 恒空。
        let overrides_path = crate::overrides::overrides_path(&dir);
        std::fs::write(
            &overrides_path,
            format!(
                "[meta]\nschema = 1\n[version:sub:multi.pack:0]\nversion_group = {names_id}\n\
                 [version:sub:multi.pack:1]\nversion_group = {two_id}\n\
                 [version:wechat]\nversion_group = {names_id}\n"
            ),
        )
        .unwrap();
        crate::overrides::clear_overrides_cache();
        let cat2 = rule_catalog_at(Some(&dir));
        let app0 = cat2
            .apps
            .iter()
            .find(|a| a.key == "sub:multi.pack:0")
            .unwrap();
        assert_eq!(
            app0.selected_version_group.as_deref(),
            Some(names_id.as_str())
        );
        assert!(!app0.version_group_fallback);
        let app1 = cat2
            .apps
            .iter()
            .find(|a| a.key == "sub:multi.pack:1")
            .unwrap();
        assert_eq!(
            app1.selected_version_group.as_deref(),
            Some(two_id.as_str())
        );
        assert!(!app1.version_group_fallback);
        let wechat = cat2.apps.iter().find(|a| a.key == "wechat").unwrap();
        assert!(wechat.builtin);
        assert!(wechat.version_groups.is_empty());
        assert!(wechat.selected_version_group.is_none());
        assert!(!wechat.version_group_fallback);

        // 仅 app0 变 stale：fallback 独立为 true，app1 仍有效。
        std::fs::write(
            &overrides_path,
            format!(
                "[meta]\nschema = 1\n[version:sub:multi.pack:0]\nversion_group = {stale_id}\n\
                 [version:sub:multi.pack:1]\nversion_group = {two_id}\n"
            ),
        )
        .unwrap();
        crate::overrides::clear_overrides_cache();
        let cat3 = rule_catalog_at(Some(&dir));
        let app0 = cat3
            .apps
            .iter()
            .find(|a| a.key == "sub:multi.pack:0")
            .unwrap();
        assert_eq!(
            app0.selected_version_group.as_deref(),
            Some(stale_id.as_str())
        );
        assert!(app0.version_group_fallback);
        let app1 = cat3
            .apps
            .iter()
            .find(|a| a.key == "sub:multi.pack:1")
            .unwrap();
        assert_eq!(
            app1.selected_version_group.as_deref(),
            Some(two_id.as_str())
        );
        assert!(!app1.version_group_fallback);
    }
    #[test]
    fn version_dto_sub_keeps_all_mixed_fields_and_utf8_sorted_names() {
        use rstar_autoparse::rule_common::VersionConstraint;

        let prefix_mixed = VersionConstraint {
            prefix: Some("8.0.".to_string()),
            names_any: Vec::new(),
            codes_min: Some(100),
            codes_max: Some(200),
            codes_any: vec![150, 100],
            exclude_codes: vec![120, 110],
        };
        let dto = version_dto_sub("r.prefix", RuleMode::A11y, &prefix_mixed);
        assert_eq!(dto.kind, "prefix");
        assert_eq!(dto.prefix.as_deref(), Some("8.0."));
        assert!(dto.names_any.is_empty());
        assert_eq!(dto.codes_min, Some(100));
        assert_eq!(dto.codes_max, Some(200));
        assert_eq!(dto.codes_any, vec![100, 150]);
        assert_eq!(dto.exclude_codes, vec![110, 120]);
        assert_eq!(dto.summary_key, "ruleVersionPrefix");
        assert_eq!(dto.summary_arg.as_deref(), Some("8.0."));

        let names_mixed = VersionConstraint {
            prefix: Some("8.0.".to_string()),
            names_any: vec![
                "😀".to_string(),
                "8.0.50".to_string(),
                "\u{E000}".to_string(),
            ],
            codes_min: Some(100),
            codes_max: Some(200),
            codes_any: vec![100, 101],
            exclude_codes: vec![150],
        };
        let dto = version_dto_sub("r.names", RuleMode::Ocr, &names_mixed);
        assert_eq!(dto.kind, "names");
        assert_eq!(dto.prefix.as_deref(), Some("8.0."));
        assert_eq!(dto.names_any, vec!["8.0.50", "\u{E000}", "😀"]);
        assert_eq!(dto.codes_min, Some(100));
        assert_eq!(dto.codes_max, Some(200));
        assert_eq!(dto.codes_any, vec![100, 101]);
        assert_eq!(dto.exclude_codes, vec![150]);
        assert_eq!(dto.summary_key, "ruleVersionNames");
        assert_eq!(dto.summary_arg.as_deref(), Some("8.0.50, \u{E000}, 😀"));
    }

    #[test]
    fn catalog_scene_versions_share_structured_fields_with_version_groups() {
        reset_watched_state_for_tests();
        let dir = temp_dir("scene-versions-mixed");
        let raw = r#"{
  "schema": 2,
  "id": "mixed.pack",
  "name": "Mixed constraint",
  "version": 1,
  "minEngine": 2,
  "apps": [
    {
      "packageNames": ["com.mix.one"],
      "scenes": [{"id": "example.mix", "name": "Example"}],
      "rules": [
        {
          "id": "r.mix",
          "mode": "a11y",
          "scene": "example.mix",
          "version": {
            "names": {"prefix": "8.0.", "any": ["😀", "8.0.50", ""]},
            "codes": {"min": 100, "max": 200, "any": [150, 100]},
            "excludeCodes": [120, 110]
          },
          "when": {"all": [{"source": "a11y.texts", "op": "contains", "text": "PAY_OK"}]},
          "steps": [{"op": "transform", "as": "t", "source": "literal", "value": "1.00", "ops": [{"op": "trim"}]}, {"op": "extract", "as": "a", "source": "value:t", "kind": "decimal"}],
          "emit": {"type": "expense", "amount": "{a}"}
        }
      ]
    }
  ]
}"#;
        import_pack(
            &dir,
            raw.as_bytes(),
            "file",
            None,
            Some("rules.json"),
            None,
            1000,
            false,
        )
        .unwrap();
        let cat = rule_catalog_at(Some(&dir));
        let app = cat
            .apps
            .iter()
            .find(|a| a.key == "sub:mixed.pack:0")
            .unwrap();
        assert_eq!(app.version_groups.len(), 1);
        let group = &app.version_groups[0];
        assert_eq!(group.kind, "names");
        assert_eq!(group.prefix.as_deref(), Some("8.0."));
        assert_eq!(group.names_any, vec!["8.0.50", "", "😀"]);
        assert_eq!(group.codes_min, Some(100));
        assert_eq!(group.codes_max, Some(200));
        assert_eq!(group.codes_any, vec![100, 150]);
        assert_eq!(group.exclude_codes, vec![110, 120]);
        let scene = app.scenes.iter().find(|s| s.id == "example.mix").unwrap();
        let version = scene
            .versions
            .iter()
            .find(|v| v.rule_id == "r.mix")
            .unwrap();
        assert_eq!(version.kind, group.kind);
        assert_eq!(version.prefix, group.prefix);
        assert_eq!(version.names_any, group.names_any);
        assert_eq!(version.codes_min, group.codes_min);
        assert_eq!(version.codes_max, group.codes_max);
        assert_eq!(version.codes_any, group.codes_any);
        assert_eq!(version.exclude_codes, group.exclude_codes);
        assert_eq!(version.summary_key, "ruleVersionNames");
        assert_eq!(version.summary_arg.as_deref(), Some("8.0.50, , 😀"));
    }

    fn official_pack_json_with_min_engine(version: u64, min_engine: u64) -> String {
        let template = r#"{
  "schema": 2,
  "id": "rstar.official",
  "name": "Official Rules",
  "version": __VERSION__,
  "minEngine": __MIN_ENGINE__,
  "apps": [
    {
      "packageNames": ["com.eg.android.AlipayGphone"],
      "scenes": [
        {"id": "alipay.pay_success", "name": "支付成功", "nameEn": "Payment Success"}
      ],
      "rules": [
        {
          "id": "alipay.a11y.pay_success",
          "name": "支付成功",
          "mode": "a11y",
          "scene": "alipay.pay_success",
          "when": {"all": [{"source": "a11y.texts", "op": "contains", "text": "支付成功"}]},
          "steps": [{"op": "extract", "as": "amount", "source": "a11y.texts", "kind": "builtinMoney", "required": true}],
          "emit": {"type": "expense", "amount": "{amount}", "pageKind": "PaySuccess", "sourcePolicy": "default"}
        }
      ],
      "name": "支付宝"
    }
  ],
  "author": "Rstar Example",
  "supportUri": "https://example.invalid/support"
}"#;
        template
            .replace("__VERSION__", &version.to_string())
            .replace("__MIN_ENGINE__", &min_engine.to_string())
    }

    fn official_pack_json(version: u64) -> String {
        official_pack_json_with_min_engine(version, 2)
    }

    fn legacy_official_pack_json(version: u64) -> String {
        format!(
            r#"{{"schema":1,"id":"rstar.official","name":"Legacy","version":{version},"minEngine":1,"apps":[]}}"#
        )
    }

    fn import_official(
        dir: &Path,
        version: u64,
        source_url: &str,
        force: bool,
    ) -> SubscriptionWrapper {
        import_pack(
            dir,
            official_pack_json(version).as_bytes(),
            "link",
            Some(source_url),
            None,
            Some("Official"),
            1000 * version as i64,
            force,
        )
        .unwrap()
    }

    #[test]
    fn official_constants_identity_and_url_normalization() {
        let expected = [
            "https://cdn.jsdelivr.net/gh/SSRYLJRSS/rstar-jizhang@main/rules-feed/v2/official.json",
            "https://cdn.jsdmirror.com/gh/SSRYLJRSS/rstar-jizhang@main/rules-feed/v2/official.json",
            "https://raw.githubusercontent.com/SSRYLJRSS/rstar-jizhang/main/rules-feed/v2/official.json",
            "https://gh-proxy.com/https://raw.githubusercontent.com/SSRYLJRSS/rstar-jizhang/main/rules-feed/v2/official.json",
        ];
        assert_eq!(OFFICIAL_FEED_URLS, expected);
        assert_eq!(KNOWN_OFFICIAL_SOURCE_URLS, expected);
        for url in KNOWN_OFFICIAL_SOURCE_URLS {
            assert!(
                is_official_subscription(OFFICIAL_PACK_ID, Some(url)),
                "{url}"
            );
            let upper_host = url.replacen("https://", "HTTPS://", 1);
            assert!(is_known_official_source_url(&upper_host), "{url}");
        }
        assert!(is_known_official_source_url(
            "https://cdn.jsdelivr.net:443/gh/SSRYLJRSS/rstar-jizhang@main/rules-feed/v2/official.json"
        ));
        assert!(!is_known_official_source_url(
            "https://cdn.jsdelivr.net/gh/SSRYLJRSS/rstar-jizhang@main/rules-feed/v2/official.json?x=1"
        ));
        assert!(!is_official_subscription(OFFICIAL_PACK_ID, None));
        assert!(!is_official_subscription(
            OFFICIAL_PACK_ID,
            Some("https://example.com/official.json")
        ));
        assert!(!is_official_subscription(
            "other.pack",
            Some(KNOWN_OFFICIAL_SOURCE_URLS[0])
        ));
        assert_eq!(
            normalize_official_url("  HTTPS://EXAMPLE.COM:443/a/b?x=1#f  ").as_deref(),
            Some("https://example.com/a/b?x=1#f")
        );
        assert_eq!(normalize_official_url("http://example.com/a"), None);
        assert_eq!(
            normalize_official_url(
                "https://attacker@raw.githubusercontent.com/SSRYLJRSS/rstar-jizhang/main/rules-feed/v2/official.json"
            ),
            None
        );
        assert_eq!(
            normalize_official_url(
                "https://user:pass@cdn.jsdelivr.net/gh/SSRYLJRSS/rstar-jizhang@main/rules-feed/v2/official.json"
            ),
            None
        );
        assert_eq!(
            normalize_official_url("https://@example.com/official.json"),
            None
        );
    }

    #[test]
    fn duplicate_rules_file_file_and_third_party_cross_source() {
        reset_watched_state_for_tests();
        let dir = temp_dir("duplicate");
        let v1 = sample_pack_json("dup.pack", 1, "com.example.pay", "a11y", "example.pay");
        let v2 = sample_pack_json("dup.pack", 2, "com.example.pay", "a11y", "example.pay");
        let v3 = sample_pack_json("dup.pack", 3, "com.example.pay", "a11y", "example.pay");
        import_pack(
            &dir,
            v1.as_bytes(),
            "file",
            None,
            Some("first.json"),
            None,
            1000,
            false,
        )
        .unwrap();
        // file→file 同 id 一律同一文件更新，不比较 sourceFileName。
        assert_eq!(
            import_pack(
                &dir,
                v2.as_bytes(),
                "file",
                None,
                Some("renamed.json"),
                None,
                2000,
                false
            )
            .unwrap_err(),
            "duplicate_subscription_id"
        );
        assert_eq!(
            import_pack(
                &dir,
                v1.as_bytes(),
                "file",
                None,
                Some("renamed.json"),
                None,
                2000,
                true
            )
            .unwrap_err(),
            "version_not_advanced"
        );
        let updated = import_pack(
            &dir,
            v2.as_bytes(),
            "file",
            None,
            Some("renamed.json"),
            None,
            2000,
            true,
        )
        .unwrap();
        assert_eq!(updated.pack.version, 2);
        assert_eq!(updated.source_file_name.as_deref(), Some("first.json"));
        // file→link 跨来源拒绝（即使 version 前进且 force=true）。
        assert_eq!(
            import_pack(
                &dir,
                v3.as_bytes(),
                "link",
                Some("https://example.com/rules.json"),
                None,
                None,
                3000,
                true
            )
            .unwrap_err(),
            "duplicate_subscription_id"
        );

        // link→link 同规范化 URL 允许；不同 URL / link→file 拒绝。
        let dir2 = temp_dir("duplicate-link");
        import_pack(
            &dir2,
            v1.as_bytes(),
            "link",
            Some("https://Example.com:443/rules.json"),
            None,
            None,
            1000,
            false,
        )
        .unwrap();
        let same = import_pack(
            &dir2,
            v2.as_bytes(),
            "link",
            Some("https://example.com/rules.json"),
            None,
            None,
            2000,
            true,
        )
        .unwrap();
        assert_eq!(same.pack.version, 2);
        assert_eq!(
            same.source_url.as_deref(),
            Some("https://Example.com:443/rules.json")
        );
        assert_eq!(
            import_pack(
                &dir2,
                v3.as_bytes(),
                "link",
                Some("https://example.com/other.json"),
                None,
                None,
                3000,
                true
            )
            .unwrap_err(),
            "duplicate_subscription_id"
        );
        assert_eq!(
            import_pack(
                &dir2,
                v3.as_bytes(),
                "file",
                None,
                Some("rules.json"),
                None,
                3000,
                true
            )
            .unwrap_err(),
            "duplicate_subscription_id"
        );
    }

    #[test]
    fn official_identity_exemption_and_source_conflict() {
        reset_watched_state_for_tests();
        let dir = temp_dir("official-identity");
        // 官方 id + 任意白名单镜像首导成功。
        let first = import_official(&dir, 2, OFFICIAL_FEED_URLS[0], false);
        assert!(is_official_subscription(
            &first.pack.id,
            first.source_url.as_deref()
        ));
        // 已有官方镜像 A，再导入同 id + 另一镜像 B（force + version 前进）视为同一官方源。
        let second = import_official(&dir, 3, OFFICIAL_FEED_URLS[3], true);
        assert_eq!(second.pack.version, 3);
        assert_eq!(second.source_url.as_deref(), Some(OFFICIAL_FEED_URLS[0]));
        assert!(is_official_subscription(
            &second.pack.id,
            second.source_url.as_deref()
        ));
        // 同 id 非白名单链接 / 文件 → official_id_source_conflict。
        assert_eq!(
            import_pack(
                &dir,
                official_pack_json(4).as_bytes(),
                "link",
                Some("https://example.com/official.json"),
                None,
                None,
                9000,
                true
            )
            .unwrap_err(),
            "official_id_source_conflict"
        );
        assert_eq!(
            import_pack(
                &dir,
                official_pack_json(4).as_bytes(),
                "file",
                None,
                Some("official.json"),
                None,
                9000,
                true
            )
            .unwrap_err(),
            "official_id_source_conflict"
        );
        // 未安装时官方 id 同样拒绝非官方来源。
        let dir2 = temp_dir("official-conflict-initial");
        assert_eq!(
            import_pack(
                &dir2,
                official_pack_json(2).as_bytes(),
                "link",
                Some("https://example.com/official.json"),
                None,
                None,
                1000,
                false
            )
            .unwrap_err(),
            "official_id_source_conflict"
        );
        assert!(scan_subscriptions(&dir2).wrappers.is_empty());
    }

    #[test]
    fn official_archives_limit_restore_preserve_and_errors() {
        reset_watched_state_for_tests();
        let dir = temp_dir("official-archive");
        name_and_enable_fixture(&dir);
        for version in 2..=5 {
            let force = version > 2;
            import_official(&dir, version, OFFICIAL_FEED_URLS[2], force);
        }
        let archives = list_official_subscription_archives(&dir, OFFICIAL_PACK_ID).unwrap();
        let versions: Vec<u32> = archives.iter().map(|a| a.version).collect();
        assert_eq!(versions, vec![5, 4, 3]);
        for v in 3..=5 {
            assert!(archive_version_path(&dir, OFFICIAL_PACK_ID, v).exists());
        }
        assert!(!archive_version_path(&dir, OFFICIAL_PACK_ID, 2).exists());

        let before = scan_subscriptions(&dir).wrappers[0].clone();
        assert_eq!(before.pack.version, 5);
        // 覆盖文件保持逐字节不变。
        std::fs::write(
            crate::overrides::overrides_path(&dir),
            "[meta]\nschema = 1\n\n[version:sub:rstar.official:0]\nversion_group = aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n",
        )
        .unwrap();
        let override_before = std::fs::read(crate::overrides::overrides_path(&dir)).unwrap();
        // 恢复旧版 3（允许降级；保留元数据；updatedAtMs 更新）。
        let restored =
            restore_official_subscription_archive(&dir, OFFICIAL_PACK_ID, 3, 50_000).unwrap();
        assert_eq!(restored.pack.version, 3);
        assert_eq!(restored.updated_at_ms, 50_000);
        assert_eq!(restored.imported_at_ms, before.imported_at_ms);
        assert_eq!(restored.enabled, before.enabled);
        assert_eq!(
            restored.display_name.as_deref(),
            before.display_name.as_deref()
        );
        assert_eq!(restored.source_url, before.source_url);
        assert_eq!(restored.source_kind, before.source_kind);
        assert_eq!(
            std::fs::read(crate::overrides::overrides_path(&dir)).unwrap(),
            override_before
        );
        let after_versions: Vec<u32> = list_official_subscription_archives(&dir, OFFICIAL_PACK_ID)
            .unwrap()
            .iter()
            .map(|a| a.version)
            .collect();
        assert!(after_versions.contains(&3));
        assert!(after_versions.len() <= 3);

        // 不存在版本、损坏归档、非官方 id 拒绝，当前订阅不变。
        assert_eq!(
            restore_official_subscription_archive(&dir, OFFICIAL_PACK_ID, 99, 60_000).unwrap_err(),
            "archive_not_found"
        );
        let corrupt_path = archive_version_path(&dir, OFFICIAL_PACK_ID, 9);
        std::fs::write(&corrupt_path, b"{bad").unwrap();
        assert_eq!(
            restore_official_subscription_archive(&dir, OFFICIAL_PACK_ID, 9, 60_000).unwrap_err(),
            "archive_corrupt"
        );
        // 损坏归档不出现在列表。
        assert!(!list_official_subscription_archives(&dir, OFFICIAL_PACK_ID)
            .unwrap()
            .iter()
            .any(|a| a.version == 9));
        assert_eq!(
            list_official_subscription_archives(&dir, "other.pack").unwrap_err(),
            "official_archive_not_allowed"
        );
        assert_eq!(
            restore_official_subscription_archive(&dir, "other.pack", 2, 60_000).unwrap_err(),
            "official_archive_not_allowed"
        );
        let current = scan_subscriptions(&dir).wrappers[0].clone();
        assert_eq!(current.pack.version, 3);
        assert_eq!(current.updated_at_ms, 50_000);

        // 同版本恢复为无操作，updated_at_ms 不变。
        let same =
            restore_official_subscription_archive(&dir, OFFICIAL_PACK_ID, 3, 70_000).unwrap();
        assert_eq!(same.pack.version, 3);
        assert_eq!(same.updated_at_ms, 50_000);
        let current_after_same = scan_subscriptions(&dir).wrappers[0].clone();
        assert_eq!(current_after_same.updated_at_ms, 50_000);
    }

    fn name_and_enable_fixture(dir: &std::path::Path) {
        std::fs::create_dir_all(dir).unwrap();
    }

    #[test]
    fn official_archive_failure_does_not_block_install_or_update() {
        reset_watched_state_for_tests();
        let dir = temp_dir("official-archive-fail");
        // 让 archive 目录位置被普通文件占住 → 归档写入必失败。
        std::fs::create_dir_all(subscriptions_dir(&dir)).unwrap();
        std::fs::write(
            subscriptions_dir(&dir).join(OFFICIAL_ARCHIVE_DIR),
            b"blocker",
        )
        .unwrap();
        let first = import_official(&dir, 2, OFFICIAL_FEED_URLS[2], false);
        assert_eq!(first.pack.version, 2);
        let second = import_official(&dir, 3, OFFICIAL_FEED_URLS[2], true);
        assert_eq!(second.pack.version, 3);
        assert!(list_official_subscription_archives(&dir, OFFICIAL_PACK_ID)
            .unwrap()
            .is_empty());
    }

    #[test]
    fn update_pack_archives_official_old_and_new_versions() {
        reset_watched_state_for_tests();
        let dir = temp_dir("official-update-archive");
        import_official(&dir, 2, OFFICIAL_FEED_URLS[2], false);
        // update_pack 直接严格前进（官方链使用）。
        let next = official_pack_json(3);
        update_pack(&dir, next.as_bytes(), 2000).unwrap();
        let versions: Vec<u32> = list_official_subscription_archives(&dir, OFFICIAL_PACK_ID)
            .unwrap()
            .iter()
            .map(|a| a.version)
            .collect();
        assert_eq!(versions, vec![3, 2]);
    }

    #[test]
    fn list_official_archives_matches_restore_official_source_guard() {
        reset_watched_state_for_tests();
        let dir = temp_dir("official-archive-guard");
        // 未安装官方订阅时返回空列表（避免首次加载噪音错误）。
        assert!(list_official_subscription_archives(&dir, OFFICIAL_PACK_ID)
            .unwrap()
            .is_empty());
        // 非白名单来源占用官方 ID 时，list 与 restore 一致返回 official_archive_not_allowed。
        let stale = official_pack_json(2);
        let (pack, pack_json, pack_sha256) = parse_pack_raw(stale.as_bytes()).unwrap();
        let wrapper = SubscriptionWrapper {
            storage_version: 1,
            enabled: true,
            imported_at_ms: 1000,
            updated_at_ms: 1000,
            source_kind: "link".to_string(),
            source_url: Some("https://example.com/old-official.json".to_string()),
            source_file_name: None,
            update_base_url: None,
            display_name: Some("Old Official".to_string()),
            pack,
            pack_json,
            pack_sha256,
        };
        let target = wrapper_path(&dir, OFFICIAL_PACK_ID);
        std::fs::create_dir_all(target.parent().unwrap()).unwrap();
        std::fs::write(&target, serialize_wrapper(&wrapper)).unwrap();
        assert_eq!(
            list_official_subscription_archives(&dir, OFFICIAL_PACK_ID).unwrap_err(),
            "official_archive_not_allowed"
        );
    }

    #[test]
    fn restore_official_archive_rejects_schema1_and_bad_min_engine_with_unsupported_schema() {
        reset_watched_state_for_tests();
        let dir = temp_dir("official-archive-unsupported");
        std::fs::create_dir_all(archive_pack_dir(&dir, OFFICIAL_PACK_ID)).unwrap();
        let cases = [
            (2, legacy_official_pack_json(2)),
            (3, official_pack_json_with_min_engine(3, 1)),
            (4, official_pack_json_with_min_engine(4, 3)),
        ];
        for (version, raw) in cases {
            std::fs::write(
                archive_version_path(&dir, OFFICIAL_PACK_ID, version),
                raw.as_bytes(),
            )
            .unwrap();
            assert_eq!(
                restore_official_subscription_archive(&dir, OFFICIAL_PACK_ID, version, 50_000)
                    .unwrap_err(),
                "unsupported_schema",
                "version={version}"
            );
        }
    }

    #[test]
    fn list_official_archives_skips_schema1() {
        reset_watched_state_for_tests();
        let dir = temp_dir("official-archive-list-v1");
        import_official(&dir, 2, OFFICIAL_FEED_URLS[2], false);
        let legacy = legacy_official_pack_json(9);
        std::fs::write(
            archive_version_path(&dir, OFFICIAL_PACK_ID, 9),
            legacy.as_bytes(),
        )
        .unwrap();
        let versions: Vec<u32> = list_official_subscription_archives(&dir, OFFICIAL_PACK_ID)
            .unwrap()
            .iter()
            .map(|a| a.version)
            .collect();
        assert_eq!(versions, vec![2]);
        assert!(archive_version_path(&dir, OFFICIAL_PACK_ID, 9).exists());
    }

    #[test]
    fn save_archive_pack_and_restore_v2_never_archive_schema1_current() {
        reset_watched_state_for_tests();
        let dir = temp_dir("official-archive-restore-v2");
        let legacy = legacy_official_pack_json(1);
        assert_eq!(
            import_pack(
                &dir,
                legacy.as_bytes(),
                "link",
                Some(OFFICIAL_FEED_URLS[2]),
                None,
                Some("Official"),
                1000,
                false,
            )
            .unwrap_err(),
            "unsupported_schema"
        );
        assert!(!archive_version_path(&dir, OFFICIAL_PACK_ID, 1).exists());
        assert!(!wrapper_path(&dir, OFFICIAL_PACK_ID).exists());

        let v2 = official_pack_json(2);
        let current = import_pack(
            &dir,
            v2.as_bytes(),
            "link",
            Some(OFFICIAL_FEED_URLS[2]),
            None,
            Some("Official"),
            1000,
            false,
        )
        .unwrap();
        assert_eq!(current.pack.schema, 2);

        let (v2_pack, _, _) = parse_pack_raw(v2.as_bytes()).unwrap();
        save_archive_pack(&dir, OFFICIAL_PACK_ID, 2, &v2, &v2_pack, None).unwrap();
        let restored =
            restore_official_subscription_archive(&dir, OFFICIAL_PACK_ID, 2, 50_000).unwrap();
        assert_eq!(restored.pack.schema, 2);
        assert_eq!(restored.pack.min_engine, 2);
        assert!(!archive_version_path(&dir, OFFICIAL_PACK_ID, 1).exists());
        assert!(archive_versions(&dir, OFFICIAL_PACK_ID)
            .iter()
            .all(|(_, path)| {
                parse_pack_raw(&std::fs::read(path).unwrap())
                    .map(|(pack, _, _)| pack.schema == 2 && pack.min_engine == 2)
                    .unwrap_or(false)
            }));
    }

    #[test]
    fn official_v2_compute_sets_snapshot() {
        let empty = Overrides::empty();
        let (watch0, notice0, ocr0, warnings0) = compute_sets(&[], &empty);
        assert_eq!(watch0.len(), 9);
        assert_eq!(notice0.len(), 8);
        assert_eq!(ocr0.len(), 2);
        assert!(warnings0.is_empty());

        let raw = include_bytes!("../../../rules-source/official-v2.json");
        let (pack, pack_json, pack_sha256) = parse_pack_raw(raw).unwrap();
        assert_eq!(pack.schema, 2);
        assert_eq!(pack.min_engine, 2);
        assert!(!pack.apps.is_empty());
        let wrapper = SubscriptionWrapper {
            storage_version: 1,
            enabled: true,
            imported_at_ms: 1,
            updated_at_ms: 1,
            source_kind: "link".to_string(),
            source_url: Some(OFFICIAL_FEED_URLS[2].to_string()),
            source_file_name: None,
            update_base_url: None,
            display_name: None,
            pack,
            pack_json,
            pack_sha256,
        };
        let (watch, notice, ocr, warnings) = compute_sets(&[wrapper], &empty);
        assert_eq!(watch.len(), 14);
        assert_eq!(notice.len(), 10);
        assert_eq!(ocr, ocr0);
        assert!(warnings.is_empty());
        let added_watch: Vec<String> = watch
            .iter()
            .filter(|pkg| !watch0.contains(pkg))
            .cloned()
            .collect();
        assert_eq!(
            added_watch,
            vec![
                "com.mybank.android.phone",
                "com.xunmeng.pinduoduo",
                "cn.gov.pbc.dcep",
                "com.unionpay",
                "com.ss.android.ugc."
            ]
        );
        let added_notice: Vec<String> = notice
            .iter()
            .filter(|pkg| !notice0.contains(pkg))
            .cloned()
            .collect();
        assert_eq!(added_notice, vec!["com.sankuai.", "com.ss.android.ugc."]);

        let app_count = |packages: &[String]| {
            let mut apps: Vec<&str> = packages
                .iter()
                .map(|pkg| catalog::app_key_for_pkg(pkg).unwrap())
                .collect();
            apps.sort_unstable();
            apps.dedup();
            apps.len()
        };
        assert_eq!(app_count(&watch0), 5);
        assert_eq!(app_count(&watch), 10);
    }

    fn wrapper_from_pack_json(pack_json: &str) -> SubscriptionWrapper {
        let (pack, canonical, pack_sha256) = parse_pack_raw(pack_json.as_bytes()).unwrap();
        SubscriptionWrapper {
            storage_version: 1,
            enabled: true,
            imported_at_ms: 1,
            updated_at_ms: 1,
            source_kind: "file".to_string(),
            source_url: None,
            source_file_name: Some("test.json".to_string()),
            update_base_url: None,
            display_name: None,
            pack,
            pack_json: canonical,
            pack_sha256,
        }
    }

    fn overflow_pack_json(pack_index: usize, mode: &str) -> String {
        let emit = if mode == "ocr" {
            r#"{"type":"expense","currency":"CNY","timeFallback":"reject","empty":true}"#
        } else {
            r#"{"type":"expense","empty":true}"#
        };
        let mut apps = Vec::new();
        let mut start = 0usize;
        while start < 100 {
            let take = (100 - start).min(20);
            let pkgs: Vec<String> = (0..take)
                .map(|offset| format!("\"com.example.ovf{}{:03}\"", pack_index, start + offset))
                .collect();
            let app_index = apps.len();
            let scene = format!("scene{app_index}");
            apps.push(format!(
                r#"{{"packageNames":[{}],"scenes":[{{"id":"{}","name":"S"}}],"rules":[{{"id":"r{}","mode":"{}","scene":"{}","when":{{}},"steps":[],"emit":{}}}]}}"#,
                pkgs.join(","),
                scene,
                app_index,
                mode,
                scene,
                emit
            ));
            start += take;
        }
        format!(
            r#"{{"schema":2,"id":"example.overflow.p{pack_index}","name":"Overflow","version":1,"minEngine":2,"apps":[{}]}}"#,
            apps.join(",")
        )
    }

    #[test]
    fn compute_sets_truncates_overflow_sets_with_stable_warnings() {
        let empty = Overrides::empty();
        for (mode, warning, pick) in [
            ("a11y", "watched_set_limit_exceeded", 0usize),
            ("notice", "notice_set_limit_exceeded", 1usize),
            ("ocr", "ocr_set_limit_exceeded", 2usize),
        ] {
            let wrappers: Vec<SubscriptionWrapper> = (0..6)
                .map(|index| wrapper_from_pack_json(&overflow_pack_json(index, mode)))
                .collect();
            let (watch, notice, ocr, warnings) = compute_sets(&wrappers, &empty);
            let sets = [&watch, &notice, &ocr];
            assert_eq!(sets[pick].len(), 512, "mode {mode}");
            assert_eq!(warnings, vec![warning.to_string()], "mode {mode}");
        }
    }

    #[test]
    fn compute_sets_filters_noncanonical_prefix_for_notice_and_ocr_modes() {
        let empty = Overrides::empty();
        let raw = sample_pack_json("p1.prefix", 1, "com.example.", "a11y", "p1.prefix");
        let wrapper = wrapper_from_pack_json(&raw);

        let (watch, notice, ocr, warnings) = compute_sets(std::slice::from_ref(&wrapper), &empty);
        assert!(watch.contains(&"com.example.".to_string()));
        assert!(!notice.contains(&"com.example.".to_string()));
        assert!(!ocr.contains(&"com.example.".to_string()));
        assert!(warnings.is_empty());

        let mut notice_wrapper = wrapper.clone();
        notice_wrapper.pack.apps[0].rules[0].mode = RuleMode::Notice;
        let (_, notice, _, _) = compute_sets(&[notice_wrapper], &empty);
        assert!(!notice.contains(&"com.example.".to_string()));

        let mut ocr_wrapper = wrapper;
        ocr_wrapper.pack.apps[0].rules[0].mode = RuleMode::Ocr;
        let (_, _, ocr, _) = compute_sets(&[ocr_wrapper], &empty);
        assert!(!ocr.contains(&"com.example.".to_string()));
    }
}
