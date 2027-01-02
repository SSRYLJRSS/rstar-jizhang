//! B2：`.rstar` v5 分域容器（ADR-0112 §1/§2）。
//!
//! - 单 ZIP：`ledger/db.sqlite`、`settings/prefs.json`、`rules/auto_overrides.ini`、
//!   `rules/subscriptions/<64hex>.json`、`photos/NNNNNNNN.bin`、末尾 `manifest.json`；
//! - 全 WinZip AES-256（口令 ≥8 字符）或全明文，禁止混合；
//! - manifest 为严格 JSON：全键必填、固定键序序列化、显式拒绝 Float/重复键/
//!   未知键/`u64 > i64::MAX`；`device_name`/`install_id` 是仅有的可空键；
//! - 仅支持 `embedded`（明细+头像）与 `external_sync`（仅明细键集哈希）两模式；
//! - 写包前在私有快照上物理删除 Excluded 并移出 Settings，Ledger/未知键留库；
//! - 本模块只做容器/configs 读写与验证，不接恢复按钮或改主库（选域恢复在后续步）。

use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::fs::{self, File};
use std::io::{BufReader, BufWriter, Read, Seek, Write};
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use rusqlite::{Connection, OpenFlags};
use sha2::{Digest, Sha256};
use zip::{ZipArchive, ZipWriter};

use crate::backup_package::{
    check_compression_ratio, ensure_safe_dir, ensure_sqlite_file, entry_mode, entry_sizes,
    find_entry, hash_bytes, hash_zip_entry, hex, path_str, publish_new_file, read_rule_entry,
    safe_photo_key, scratch_dir, subscription_file_name, sync_dir, validate_db_size,
    validate_password, validate_photos, validate_rule_inputs, write_bytes_entry, write_file_entry,
    write_new_file_synced, EntryMode, PhotoInput, RuleInput, ERR_COMPRESSION_RATIO,
    ERR_DB_TOO_LARGE, ERR_MANIFEST_TOO_LARGE, ERR_PACKAGE_OVERFLOW, ERR_PHOTO_TOO_LARGE,
    ERR_TOO_MANY_ENTRIES, ERR_TOO_MANY_PHOTOS, MAX_DB_BYTES, MAX_MANIFEST_BYTES,
    MAX_PACKAGE_ENTRIES, MAX_PHOTOS, MAX_PHOTO_BYTES, MAX_RULES_TOTAL_BYTES,
    MAX_RULE_OVERRIDE_BYTES, MAX_RULE_SUBSCRIPTIONS, MAX_RULE_SUB_BYTES, MIN_PASSWORD_CHARS,
    RULE_OVERRIDE_ENTRY, RULE_SUBSCRIPTIONS_PREFIX,
};
use crate::config_domain::{self, ConfigDomain, MAX_PREFS_BYTES};
use crate::migrate::SCHEMA_VERSION;
use crate::photo_package::{is_control_char, is_lower_hex_64, strict_json};
use crate::StorageError;

/// v5 manifest 的 `format` 固定值。
pub const V5_FORMAT: &str = "rstar-backup-v5";
/// v5 manifest 的 `format_version` 固定值。
pub const V5_FORMAT_VERSION: i64 = 5;
/// v5 照片清单版本固定值。
pub const V5_PHOTO_MANIFEST_VERSION: i64 = 1;
/// `ledger/db.sqlite` 条目名。
pub const V5_LEDGER_ENTRY: &str = "ledger/db.sqlite";
/// `settings/prefs.json` 条目名。
pub const V5_SETTINGS_ENTRY: &str = "settings/prefs.json";
/// v5 manifest 条目名（最后写入，按中央目录名定位）。
pub const V5_MANIFEST_ENTRY: &str = "manifest.json";
/// 照片条目名前缀。
pub const V5_PHOTO_PREFIX: &str = "photos/";

const MAX_APP_VERSION_BYTES: usize = 128;
const MAX_DEVICE_NAME_BYTES: usize = 256;
const MAX_INSTALL_ID_BYTES: usize = 128;
const MAX_PHOTO_KEY_BYTES: usize = 256;

const MANIFEST_KEYS: [&str; 18] = [
    "format",
    "format_version",
    "app_version",
    "device_name",
    "install_id",
    "schema_version",
    "created_ms",
    "encryption",
    "domains",
    "photos_mode",
    "photo_scope",
    "photo_manifest_version",
    "photo_key_set_sha256",
    "ledger",
    "settings",
    "rules",
    "photos",
    "ledger_summary",
];
const FILE_KEYS: [&str; 3] = ["path", "size", "sha256"];
const RULES_KEYS: [&str; 3] = ["override", "subscriptions", "total_bytes"];
const PHOTO_KEYS: [&str; 4] = ["path", "key", "size", "sha256"];
const SUMMARY_KEYS: [&str; 3] = ["book_count", "detail_count", "amount_sum_cents"];

fn v5_err(code: &str, detail: impl AsRef<str>) -> StorageError {
    StorageError::Invalid(format!("{code}: {}", detail.as_ref()))
}

fn invalid_manifest(detail: impl AsRef<str>) -> StorageError {
    v5_err("invalid_manifest", detail)
}

/// v5 照片模式（冻结线值 `embedded` / `external_sync`）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum V5PhotosMode {
    /// 本地整包：内嵌全部引用照片（明细 + 成员头像）。
    Embedded,
    /// 云端配对：照片在共享 `photos/`，包内照片数组为空。
    ExternalSync,
}

impl V5PhotosMode {
    /// manifest/线值字符串。
    pub fn as_str(self) -> &'static str {
        match self {
            V5PhotosMode::Embedded => "embedded",
            V5PhotosMode::ExternalSync => "external_sync",
        }
    }

    /// 对应照片范围。
    pub fn photo_scope(self) -> V5PhotoScope {
        match self {
            V5PhotosMode::Embedded => V5PhotoScope::DetailsAndAvatars,
            V5PhotosMode::ExternalSync => V5PhotoScope::DetailsOnly,
        }
    }

    fn parse(text: &str) -> Option<Self> {
        match text {
            "embedded" => Some(V5PhotosMode::Embedded),
            "external_sync" => Some(V5PhotosMode::ExternalSync),
            _ => None,
        }
    }
}

/// v5 照片范围（冻结线值 `details_and_avatars` / `details_only`）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum V5PhotoScope {
    /// 明细图片 + 成员头像。
    DetailsAndAvatars,
    /// 仅明细图片（共享云端照片）。
    DetailsOnly,
}

impl V5PhotoScope {
    /// manifest/线值字符串。
    pub fn as_str(self) -> &'static str {
        match self {
            V5PhotoScope::DetailsAndAvatars => "details_and_avatars",
            V5PhotoScope::DetailsOnly => "details_only",
        }
    }
}

/// v5 manifest `domains` 域名（规范序 Ledger, Settings, Rules, Photos）。
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum V5Domain {
    /// 账本域。
    Ledger,
    /// 设置域。
    Settings,
    /// 规则域。
    Rules,
    /// 照片域。
    Photos,
}

impl V5Domain {
    /// 规范序全四域（B2 写侧固定写四域）。
    pub const ALL: [V5Domain; 4] = [
        V5Domain::Ledger,
        V5Domain::Settings,
        V5Domain::Rules,
        V5Domain::Photos,
    ];

    /// manifest/线值字符串。
    pub fn as_str(self) -> &'static str {
        match self {
            V5Domain::Ledger => "ledger",
            V5Domain::Settings => "settings",
            V5Domain::Rules => "rules",
            V5Domain::Photos => "photos",
        }
    }

    fn parse(text: &str) -> Option<Self> {
        match text {
            "ledger" => Some(V5Domain::Ledger),
            "settings" => Some(V5Domain::Settings),
            "rules" => Some(V5Domain::Rules),
            "photos" => Some(V5Domain::Photos),
            _ => None,
        }
    }
}

/// manifest 中的一个文件条目（path 为固定受控路径）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct V5FileEntry {
    /// 受控 ZIP 条目名
    pub path: String,
    /// 字节数
    pub size: u64,
    /// SHA-256 小写十六进制
    pub sha256: String,
}

/// manifest 的规则段。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct V5Rules {
    /// 用户覆盖文件（`rules/auto_overrides.ini`）；不存在为 None
    pub override_file: Option<V5FileEntry>,
    /// 订阅 wrapper 条目（按路径升序）
    pub subscriptions: Vec<V5FileEntry>,
    /// override + 订阅字节合计
    pub total_bytes: u64,
}

/// manifest 中的一张内嵌照片。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct V5PhotoEntry {
    /// 受控条目名 `photos/NNNNNNNN.bin`
    pub path: String,
    /// 调用方逻辑照片键
    pub key: String,
    /// 字节数
    pub size: u64,
    /// SHA-256 小写十六进制
    pub sha256: String,
}

/// 账本汇总（`ledger_summary(conn)` 返回值）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LedgerSummary {
    /// `PRAGMA user_version`
    pub schema_version: i64,
    /// 未删账本数
    pub book_count: i64,
    /// 未删明细数
    pub detail_count: i64,
    /// 未删明细原始 `amount_cents` 合计（分，不换汇）
    pub amount_sum_cents: i64,
}

/// manifest `ledger_summary` 对象（只存三项计数，不重复存 schema）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct V5LedgerCounts {
    /// 未删账本数
    pub book_count: i64,
    /// 未删明细数
    pub detail_count: i64,
    /// 未删明细原始金额合计（分）
    pub amount_sum_cents: i64,
}

/// 已解析/已生成的 v5 manifest。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct V5Manifest {
    /// 是否 AES-256 加密（`encryption` = `"aes256"` / `"none"`）
    pub encrypted: bool,
    /// 创建时间（UTC 毫秒，≥0）
    pub created_ms: i64,
    /// App 版本（非空 ≤128 UTF-8 字节；未知回退 `"unknown"`）
    pub app_version: String,
    /// 设备名（可空；旧入口写 null，新入口写真实值）
    pub device_name: Option<String>,
    /// 安装标识（可空；旧入口写 null，新入口写真实值）
    pub install_id: Option<String>,
    /// 账本 schema 版本（唯一取 `PRAGMA user_version`）
    pub schema_version: i64,
    /// 域列表（规范序无重复子序列；必含 ledger/photos）
    pub domains: Vec<V5Domain>,
    /// 照片模式
    pub photos_mode: V5PhotosMode,
    /// 照片范围（与 photos_mode 绑定）
    pub photo_scope: V5PhotoScope,
    /// 照片清单版本（固定 1）
    pub photo_manifest_version: i64,
    /// 排序照片键各加 `\n` 的 SHA-256
    pub photo_key_set_sha256: String,
    /// 账本条目
    pub ledger: V5FileEntry,
    /// 设置条目（无 settings 域时为 None）
    pub settings: Option<V5FileEntry>,
    /// 规则段（无 rules 域时为 None）
    pub rules: Option<V5Rules>,
    /// 内嵌照片（external_sync 恒空）
    pub photos: Vec<V5PhotoEntry>,
    /// 账本汇总三计数
    pub ledger_summary: V5LedgerCounts,
}

/// 写包结果：输出路径与 manifest。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct V5WrittenPackage {
    /// 输出文件路径
    pub path: PathBuf,
    /// 已生成的 manifest
    pub manifest: V5Manifest,
}

/// 共享账本汇总：`schema_version` 取 `PRAGMA user_version`，只统计 `deleted=0`
/// 的账本/明细；金额按全账本全币种原始 `amount_cents` 逐行 `checked_add`（不换汇）。
///
/// 空库/空明细返回 0；溢出返回 `ledger_summary_overflow`。
pub fn ledger_summary(conn: &Connection) -> Result<LedgerSummary, StorageError> {
    let schema_version: i64 = conn.query_row("PRAGMA user_version", [], |row| row.get(0))?;
    let book_count: i64 =
        conn.query_row("SELECT COUNT(*) FROM books WHERE deleted = 0", [], |row| {
            row.get(0)
        })?;
    let detail_count: i64 = conn.query_row(
        "SELECT COUNT(*) FROM details WHERE deleted = 0",
        [],
        |row| row.get(0),
    )?;
    let mut stmt =
        conn.prepare("SELECT amount_cents FROM details WHERE deleted = 0 ORDER BY id")?;
    let mut rows = stmt.query([])?;
    let mut amount_sum_cents: i64 = 0;
    while let Some(row) = rows.next()? {
        let amount: i64 = row.get(0)?;
        amount_sum_cents = amount_sum_cents
            .checked_add(amount)
            .ok_or_else(|| v5_err("ledger_summary_overflow", "未删明细金额合计溢出 i64"))?;
    }
    Ok(LedgerSummary {
        schema_version,
        book_count,
        detail_count,
        amount_sum_cents,
    })
}

/// 照片键集摘要：对排序后的键逐个写入键字节与 `\n` 后取 SHA-256 小写 hex。
pub fn photo_key_set_sha256<'a, I>(keys: I) -> String
where
    I: IntoIterator<Item = &'a str>,
{
    let mut sorted: Vec<&str> = keys.into_iter().collect();
    sorted.sort_unstable();
    let mut hasher = Sha256::new();
    for key in sorted {
        hasher.update(key.as_bytes());
        hasher.update(b"\n");
    }
    hex(&hasher.finalize())
}

// ---------------------------------------------------------------------------
// 确定性 manifest JSON 写入 / 严格解析
// ---------------------------------------------------------------------------

fn write_json_int(out: &mut String, value: i64) {
    out.push_str(&value.to_string());
}

fn write_json_u64(out: &mut String, value: u64) {
    out.push_str(&value.to_string());
}

fn write_file_entry_json(out: &mut String, entry: &V5FileEntry) {
    out.push_str("{\"path\":");
    config_domain::write_json_string(out, &entry.path);
    out.push_str(",\"size\":");
    write_json_u64(out, entry.size);
    out.push_str(",\"sha256\":");
    config_domain::write_json_string(out, &entry.sha256);
    out.push('}');
}

/// 按固定键序确定性序列化 v5 manifest（紧凑无空白，深度固定 ≤4）。
pub fn manifest_to_text(manifest: &V5Manifest) -> String {
    let mut out = String::new();
    out.push_str("{\"format\":");
    config_domain::write_json_string(&mut out, V5_FORMAT);
    out.push_str(",\"format_version\":");
    write_json_int(&mut out, V5_FORMAT_VERSION);
    out.push_str(",\"app_version\":");
    config_domain::write_json_string(&mut out, &manifest.app_version);
    out.push_str(",\"device_name\":");
    match &manifest.device_name {
        Some(name) => config_domain::write_json_string(&mut out, name),
        None => out.push_str("null"),
    }
    out.push_str(",\"install_id\":");
    match &manifest.install_id {
        Some(id) => config_domain::write_json_string(&mut out, id),
        None => out.push_str("null"),
    }
    out.push_str(",\"schema_version\":");
    write_json_int(&mut out, manifest.schema_version);
    out.push_str(",\"created_ms\":");
    write_json_int(&mut out, manifest.created_ms);
    out.push_str(",\"encryption\":");
    config_domain::write_json_string(&mut out, if manifest.encrypted { "aes256" } else { "none" });
    out.push_str(",\"domains\":[");
    for (i, domain) in manifest.domains.iter().enumerate() {
        if i > 0 {
            out.push(',');
        }
        config_domain::write_json_string(&mut out, domain.as_str());
    }
    out.push_str("],\"photos_mode\":");
    config_domain::write_json_string(&mut out, manifest.photos_mode.as_str());
    out.push_str(",\"photo_scope\":");
    config_domain::write_json_string(&mut out, manifest.photo_scope.as_str());
    out.push_str(",\"photo_manifest_version\":");
    write_json_int(&mut out, manifest.photo_manifest_version);
    out.push_str(",\"photo_key_set_sha256\":");
    config_domain::write_json_string(&mut out, &manifest.photo_key_set_sha256);
    out.push_str(",\"ledger\":");
    write_file_entry_json(&mut out, &manifest.ledger);
    out.push_str(",\"settings\":");
    match &manifest.settings {
        Some(entry) => write_file_entry_json(&mut out, entry),
        None => out.push_str("null"),
    }
    out.push_str(",\"rules\":");
    match &manifest.rules {
        Some(rules) => {
            out.push_str("{\"override\":");
            match &rules.override_file {
                Some(entry) => write_file_entry_json(&mut out, entry),
                None => out.push_str("null"),
            }
            out.push_str(",\"subscriptions\":[");
            for (i, entry) in rules.subscriptions.iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                write_file_entry_json(&mut out, entry);
            }
            out.push_str("],\"total_bytes\":");
            write_json_u64(&mut out, rules.total_bytes);
            out.push('}');
        }
        None => out.push_str("null"),
    }
    out.push_str(",\"photos\":[");
    for (i, photo) in manifest.photos.iter().enumerate() {
        if i > 0 {
            out.push(',');
        }
        out.push_str("{\"path\":");
        config_domain::write_json_string(&mut out, &photo.path);
        out.push_str(",\"key\":");
        config_domain::write_json_string(&mut out, &photo.key);
        out.push_str(",\"size\":");
        write_json_u64(&mut out, photo.size);
        out.push_str(",\"sha256\":");
        config_domain::write_json_string(&mut out, &photo.sha256);
        out.push('}');
    }
    out.push_str("],\"ledger_summary\":{\"book_count\":");
    write_json_int(&mut out, manifest.ledger_summary.book_count);
    out.push_str(",\"detail_count\":");
    write_json_int(&mut out, manifest.ledger_summary.detail_count);
    out.push_str(",\"amount_sum_cents\":");
    write_json_int(&mut out, manifest.ledger_summary.amount_sum_cents);
    out.push_str("}}");
    out
}

fn contains_float(value: &strict_json::Value) -> bool {
    match value {
        strict_json::Value::Float(_) => true,
        strict_json::Value::Arr(items) => items.iter().any(contains_float),
        strict_json::Value::Obj(fields) => fields.iter().any(|(_, v)| contains_float(v)),
        _ => false,
    }
}

fn manifest_field<'a>(
    fields: &'a [(String, strict_json::Value)],
    key: &str,
) -> Option<&'a strict_json::Value> {
    fields
        .iter()
        .find(|(name, _)| name == key)
        .map(|(_, value)| value)
}

fn require_exact_keys(
    fields: &[(String, strict_json::Value)],
    what: &str,
    expected: &[&str],
) -> Result<(), StorageError> {
    if fields.len() != expected.len()
        || fields
            .iter()
            .any(|(key, _)| !expected.contains(&key.as_str()))
    {
        return Err(invalid_manifest(format!(
            "{what} 键集合非法（缺键或含未知键）"
        )));
    }
    Ok(())
}

fn require_str<'a>(value: &'a strict_json::Value, what: &str) -> Result<&'a str, StorageError> {
    match value {
        strict_json::Value::Str(text) => Ok(text),
        _ => Err(invalid_manifest(format!("{what} 类型非法"))),
    }
}

fn require_int(value: &strict_json::Value, what: &str) -> Result<i64, StorageError> {
    match value {
        strict_json::Value::Int(n) => Ok(*n),
        _ => Err(invalid_manifest(format!("{what} 类型非法"))),
    }
}

fn require_obj<'a>(
    value: &'a strict_json::Value,
    what: &str,
) -> Result<&'a [(String, strict_json::Value)], StorageError> {
    match value {
        strict_json::Value::Obj(fields) => Ok(fields),
        _ => Err(invalid_manifest(format!("{what} 类型非法"))),
    }
}

fn require_arr<'a>(
    value: &'a strict_json::Value,
    what: &str,
) -> Result<&'a [strict_json::Value], StorageError> {
    match value {
        strict_json::Value::Arr(items) => Ok(items),
        _ => Err(invalid_manifest(format!("{what} 类型非法"))),
    }
}

fn parse_file_entry(
    value: &strict_json::Value,
    what: &str,
    expected_path: &str,
    max_size: u64,
    too_large_code: &str,
    allow_zero: bool,
) -> Result<V5FileEntry, StorageError> {
    let fields = require_obj(value, what)?;
    require_exact_keys(fields, what, &FILE_KEYS)?;
    let path = require_str(
        manifest_field(fields, "path")
            .ok_or_else(|| invalid_manifest(format!("{what} 缺 path")))?,
        what,
    )?;
    if path != expected_path {
        return Err(invalid_manifest(format!("{what} path 非法")));
    }
    let size = require_int(
        manifest_field(fields, "size")
            .ok_or_else(|| invalid_manifest(format!("{what} 缺 size")))?,
        what,
    )?;
    if size < 0 || (!allow_zero && size == 0) {
        return Err(invalid_manifest(format!("{what} size 非法")));
    }
    let size = size as u64;
    if size > max_size {
        return Err(v5_err(too_large_code, format!("{what} 大小超限")));
    }
    let sha256 = require_str(
        manifest_field(fields, "sha256")
            .ok_or_else(|| invalid_manifest(format!("{what} 缺 sha256")))?,
        what,
    )?;
    if !is_lower_hex_64(sha256) {
        return Err(invalid_manifest(format!("{what} sha256 非法")));
    }
    Ok(V5FileEntry {
        path: path.to_string(),
        size,
        sha256: sha256.to_string(),
    })
}

/// 解析并严格校验 v5 manifest 文本。
///
/// 拒绝 Float/NaN/Infinity（解析失败或含 Float 值）、重复键/尾随垃圾/超深嵌套、
/// `u64 > i64::MAX`、未知键、缺失键与类型/范围/排序/路径/限额违例。
pub fn parse_v5_manifest(text: &str) -> Result<V5Manifest, StorageError> {
    if text.len() as u64 > MAX_MANIFEST_BYTES {
        return Err(v5_err(ERR_MANIFEST_TOO_LARGE, "manifest 大小超限"));
    }
    let value =
        strict_json::parse(text).ok_or_else(|| invalid_manifest("manifest 不是严格 JSON"))?;
    if contains_float(&value) {
        return Err(invalid_manifest("manifest 不允许浮点数值"));
    }
    let strict_json::Value::Obj(fields) = value else {
        return Err(invalid_manifest("manifest 顶层必须是对象"));
    };
    require_exact_keys(&fields, "manifest", &MANIFEST_KEYS)?;
    let field = |name: &str| -> Result<&strict_json::Value, StorageError> {
        manifest_field(&fields, name).ok_or_else(|| invalid_manifest("manifest 缺键"))
    };

    let format = require_str(field("format")?, "format")?;
    let format_version = require_int(field("format_version")?, "format_version")?;
    if format != V5_FORMAT || format_version != V5_FORMAT_VERSION {
        return Err(v5_err(
            "package_version_unsupported",
            "不支持的容器格式版本",
        ));
    }

    let domains_value = require_arr(field("domains")?, "domains")?;
    let mut domains: Vec<V5Domain> = Vec::with_capacity(domains_value.len());
    for entry in domains_value {
        let raw = require_str(entry, "domains 元素")?;
        let domain = V5Domain::parse(raw).ok_or_else(|| invalid_manifest("domains 含未知域"))?;
        if let Some(prev) = domains.last() {
            if domain <= *prev {
                return Err(invalid_manifest("domains 必须为规范序无重复子序列"));
            }
        }
        domains.push(domain);
    }
    if !domains.contains(&V5Domain::Ledger) || !domains.contains(&V5Domain::Photos) {
        return Err(invalid_manifest("domains 必含 ledger 与 photos"));
    }
    let has_settings_domain = domains.contains(&V5Domain::Settings);
    let has_rules_domain = domains.contains(&V5Domain::Rules);

    let app_version = require_str(field("app_version")?, "app_version")?;
    if app_version.is_empty() || app_version.len() > MAX_APP_VERSION_BYTES {
        return Err(invalid_manifest("app_version 非空且 ≤128 字节"));
    }
    let device_name = match field("device_name")? {
        strict_json::Value::Null => None,
        strict_json::Value::Str(name) => {
            if name.is_empty() {
                return Err(invalid_manifest("device_name 非空"));
            }
            if name.len() > MAX_DEVICE_NAME_BYTES {
                return Err(invalid_manifest("device_name 超长"));
            }
            Some(name.clone())
        }
        _ => return Err(invalid_manifest("device_name 类型非法")),
    };
    let install_id = match field("install_id")? {
        strict_json::Value::Null => None,
        strict_json::Value::Str(id) => {
            if id.is_empty() {
                return Err(invalid_manifest("install_id 非空"));
            }
            if id.len() > MAX_INSTALL_ID_BYTES {
                return Err(invalid_manifest("install_id 超长"));
            }
            Some(id.clone())
        }
        _ => return Err(invalid_manifest("install_id 类型非法")),
    };
    let schema_version = require_int(field("schema_version")?, "schema_version")?;
    if !(1..=i64::from(SCHEMA_VERSION)).contains(&schema_version) {
        return Err(invalid_manifest("schema_version 超出支持范围"));
    }
    let created_ms = require_int(field("created_ms")?, "created_ms")?;
    if created_ms < 0 {
        return Err(invalid_manifest("created_ms 不能为负"));
    }
    let encrypted = match require_str(field("encryption")?, "encryption")? {
        "aes256" => true,
        "none" => false,
        _ => return Err(invalid_manifest("encryption 非法")),
    };
    let photos_mode_raw = require_str(field("photos_mode")?, "photos_mode")?;
    let photos_mode =
        V5PhotosMode::parse(photos_mode_raw).ok_or_else(|| invalid_manifest("photos_mode 非法"))?;
    let photo_scope_raw = require_str(field("photo_scope")?, "photo_scope")?;
    if photo_scope_raw != photos_mode.photo_scope().as_str() {
        return Err(invalid_manifest("photo_scope 与 photos_mode 不匹配"));
    }
    let photo_scope = photos_mode.photo_scope();
    let photo_manifest_version =
        require_int(field("photo_manifest_version")?, "photo_manifest_version")?;
    if photo_manifest_version != V5_PHOTO_MANIFEST_VERSION {
        return Err(invalid_manifest("photo_manifest_version 非法"));
    }
    let manifest_key_set_sha = require_str(field("photo_key_set_sha256")?, "photo_key_set_sha256")?;
    if !is_lower_hex_64(manifest_key_set_sha) {
        return Err(invalid_manifest("photo_key_set_sha256 非法"));
    }
    let ledger = parse_file_entry(
        field("ledger")?,
        "ledger",
        V5_LEDGER_ENTRY,
        MAX_DB_BYTES,
        ERR_DB_TOO_LARGE,
        false,
    )?;
    let settings = match field("settings")? {
        strict_json::Value::Null => {
            if has_settings_domain {
                return Err(invalid_manifest("settings 域存在但 settings 为 null"));
            }
            None
        }
        value => {
            if !has_settings_domain {
                return Err(invalid_manifest("settings 非 null 但 domains 缺 settings"));
            }
            Some(parse_file_entry(
                value,
                "settings",
                V5_SETTINGS_ENTRY,
                MAX_PREFS_BYTES,
                "backup_settings_too_large",
                false,
            )?)
        }
    };
    let rules = match field("rules")? {
        strict_json::Value::Null => {
            if has_rules_domain {
                return Err(invalid_manifest("rules 域存在但 rules 为 null"));
            }
            None
        }
        value => {
            if !has_rules_domain {
                return Err(invalid_manifest("rules 非 null 但 domains 缺 rules"));
            }
            let fields = require_obj(value, "rules")?;
            require_exact_keys(fields, "rules", &RULES_KEYS)?;
            let override_value = manifest_field(fields, "override")
                .ok_or_else(|| invalid_manifest("rules 缺 override"))?;
            let override_file = match override_value {
                strict_json::Value::Null => None,
                value => Some(parse_file_entry(
                    value,
                    "rules.override",
                    RULE_OVERRIDE_ENTRY,
                    MAX_RULE_OVERRIDE_BYTES,
                    "rules_backup_too_large",
                    true,
                )?),
            };
            let subs_value = require_arr(
                manifest_field(fields, "subscriptions")
                    .ok_or_else(|| invalid_manifest("rules 缺 subscriptions"))?,
                "rules.subscriptions",
            )?;
            if subs_value.len() > MAX_RULE_SUBSCRIPTIONS {
                return Err(v5_err("rules_backup_too_many", "订阅数量超限"));
            }
            let mut subscriptions = Vec::with_capacity(subs_value.len());
            let mut prev_path: Option<String> = None;
            for entry in subs_value {
                let parsed = parse_rule_subscription_entry(entry)?;
                if let Some(prev) = &prev_path {
                    if parsed.path.as_str() <= prev.as_str() {
                        return Err(v5_err(
                            "rules_backup_entry_invalid",
                            "订阅条目未按路径升序或重复",
                        ));
                    }
                }
                prev_path = Some(parsed.path.clone());
                subscriptions.push(parsed);
            }
            let mut sum: u64 = override_file.as_ref().map(|e| e.size).unwrap_or(0);
            for sub in &subscriptions {
                sum = sum
                    .checked_add(sub.size)
                    .ok_or_else(|| v5_err("rules_backup_too_large", "规则体积溢出"))?;
            }
            if sum > MAX_RULES_TOTAL_BYTES {
                return Err(v5_err("rules_backup_too_large", "规则总体积超限"));
            }
            let total = require_int(
                manifest_field(fields, "total_bytes")
                    .ok_or_else(|| invalid_manifest("rules 缺 total_bytes"))?,
                "rules.total_bytes",
            )?;
            if total < 0 || total as u64 != sum {
                return Err(v5_err(
                    "rules_backup_entry_invalid",
                    "rules.total_bytes 与条目大小不符",
                ));
            }
            Some(V5Rules {
                override_file,
                subscriptions,
                total_bytes: sum,
            })
        }
    };
    let photos_value = require_arr(field("photos")?, "photos")?;
    let mut photos: Vec<V5PhotoEntry> = Vec::new();
    match photos_mode {
        V5PhotosMode::ExternalSync => {
            if !photos_value.is_empty() {
                return Err(invalid_manifest("external_sync 的 photos 必须为空数组"));
            }
        }
        V5PhotosMode::Embedded => {
            if photos_value.len() > MAX_PHOTOS {
                return Err(v5_err(ERR_TOO_MANY_PHOTOS, "照片数量超限"));
            }
            let mut prev_key: Option<String> = None;
            for (index, item) in photos_value.iter().enumerate() {
                let fields = require_obj(item, "photos 元素")?;
                require_exact_keys(fields, "photos 元素", &PHOTO_KEYS)?;
                let path = require_str(
                    manifest_field(fields, "path")
                        .ok_or_else(|| invalid_manifest("photo 缺 path"))?,
                    "photo.path",
                )?;
                let expected_path = format!("{V5_PHOTO_PREFIX}{index:08}.bin");
                if path != expected_path {
                    return Err(invalid_manifest("照片条目编号必须从 00000000 连续"));
                }
                let key = require_str(
                    manifest_field(fields, "key")
                        .ok_or_else(|| invalid_manifest("photo 缺 key"))?,
                    "photo.key",
                )?;
                if key.is_empty() || key.len() > MAX_PHOTO_KEY_BYTES || safe_photo_key(key).is_err()
                {
                    return Err(invalid_manifest("照片键非法"));
                }
                if let Some(prev) = &prev_key {
                    if key <= prev.as_str() {
                        return Err(invalid_manifest("照片条目未按 key 升序或重复"));
                    }
                }
                prev_key = Some(key.to_string());
                let size = require_int(
                    manifest_field(fields, "size")
                        .ok_or_else(|| invalid_manifest("photo 缺 size"))?,
                    "photo.size",
                )?;
                if size < 0 {
                    return Err(invalid_manifest("photo.size 非法"));
                }
                let size = size as u64;
                if size > MAX_PHOTO_BYTES {
                    return Err(v5_err(ERR_PHOTO_TOO_LARGE, "单张照片大小超限"));
                }
                let sha256 = require_str(
                    manifest_field(fields, "sha256")
                        .ok_or_else(|| invalid_manifest("photo 缺 sha256"))?,
                    "photo.sha256",
                )?;
                if !is_lower_hex_64(sha256) {
                    return Err(invalid_manifest("photo.sha256 非法"));
                }
                photos.push(V5PhotoEntry {
                    path: path.to_string(),
                    key: key.to_string(),
                    size,
                    sha256: sha256.to_string(),
                });
            }
            let computed = photo_key_set_sha256(photos.iter().map(|p| p.key.as_str()));
            if computed != manifest_key_set_sha {
                return Err(invalid_manifest("photo_key_set_sha256 与照片键集不符"));
            }
        }
    }
    let summary_fields = require_obj(field("ledger_summary")?, "ledger_summary")?;
    require_exact_keys(summary_fields, "ledger_summary", &SUMMARY_KEYS)?;
    let book_count = require_int(
        manifest_field(summary_fields, "book_count")
            .ok_or_else(|| invalid_manifest("ledger_summary 缺 book_count"))?,
        "ledger_summary.book_count",
    )?;
    let detail_count = require_int(
        manifest_field(summary_fields, "detail_count")
            .ok_or_else(|| invalid_manifest("ledger_summary 缺 detail_count"))?,
        "ledger_summary.detail_count",
    )?;
    if book_count < 0 || detail_count < 0 {
        return Err(invalid_manifest("ledger_summary 计数不能为负"));
    }
    let amount_sum_cents = require_int(
        manifest_field(summary_fields, "amount_sum_cents")
            .ok_or_else(|| invalid_manifest("ledger_summary 缺 amount_sum_cents"))?,
        "ledger_summary.amount_sum_cents",
    )?;

    // 条目数与包体积溢出校验。
    let rule_entry_count = rules
        .as_ref()
        .map(|r| usize::from(r.override_file.is_some()) + r.subscriptions.len())
        .unwrap_or(0);
    let file_entry_count = 1usize
        .checked_add(usize::from(settings.is_some()))
        .and_then(|n| n.checked_add(rule_entry_count))
        .and_then(|n| n.checked_add(photos.len()))
        .ok_or_else(|| v5_err(ERR_PACKAGE_OVERFLOW, "条目数溢出"))?;
    let total_entry_count = file_entry_count
        .checked_add(1)
        .ok_or_else(|| v5_err(ERR_PACKAGE_OVERFLOW, "条目数溢出"))?;
    if total_entry_count > MAX_PACKAGE_ENTRIES {
        return Err(v5_err(ERR_TOO_MANY_ENTRIES, "条目数量超限"));
    }
    let mut total_bytes = ledger.size;
    for size in settings
        .iter()
        .map(|e| e.size)
        .chain(rules.iter().flat_map(|r| {
            r.override_file
                .iter()
                .map(|e| e.size)
                .chain(r.subscriptions.iter().map(|e| e.size))
        }))
        .chain(photos.iter().map(|p| p.size))
    {
        total_bytes = total_bytes
            .checked_add(size)
            .ok_or_else(|| v5_err(ERR_PACKAGE_OVERFLOW, "包体积溢出"))?;
    }
    let _ = total_bytes;

    // 确保 manifest 内条目路径互不重复。
    let mut paths = HashSet::new();
    let mut add_path = |path: &str| -> Result<(), StorageError> {
        if !paths.insert(path.to_string()) {
            return Err(invalid_manifest("manifest 条目路径重复"));
        }
        Ok(())
    };
    add_path(&ledger.path)?;
    if let Some(settings) = &settings {
        add_path(&settings.path)?;
    }
    if let Some(rules) = &rules {
        if let Some(entry) = &rules.override_file {
            add_path(&entry.path)?;
        }
        for entry in &rules.subscriptions {
            add_path(&entry.path)?;
        }
    }
    for photo in &photos {
        add_path(&photo.path)?;
    }

    Ok(V5Manifest {
        encrypted,
        created_ms,
        app_version: app_version.to_string(),
        device_name,
        install_id,
        schema_version,
        domains,
        photos_mode,
        photo_scope,
        photo_manifest_version,
        photo_key_set_sha256: manifest_key_set_sha.to_string(),
        ledger,
        settings,
        rules,
        photos,
        ledger_summary: V5LedgerCounts {
            book_count,
            detail_count,
            amount_sum_cents,
        },
    })
}

fn parse_rule_subscription_entry(value: &strict_json::Value) -> Result<V5FileEntry, StorageError> {
    let fields = require_obj(value, "rules.subscriptions 元素")?;
    require_exact_keys(fields, "rules.subscriptions 元素", &FILE_KEYS)?;
    let path = require_str(
        manifest_field(fields, "path")
            .ok_or_else(|| v5_err("rules_backup_entry_invalid", "订阅缺 path"))?,
        "subscription.path",
    )?;
    if subscription_file_name(path).is_none() {
        return Err(v5_err(
            "rules_backup_entry_invalid",
            "订阅条目名非法（须为 rules/subscriptions/<64hex>.json）",
        ));
    }
    let size = require_int(
        manifest_field(fields, "size")
            .ok_or_else(|| v5_err("rules_backup_entry_invalid", "订阅缺 size"))?,
        "subscription.size",
    )?;
    if size < 0 {
        return Err(v5_err("rules_backup_entry_invalid", "订阅 size 非法"));
    }
    let size = size as u64;
    if size > MAX_RULE_SUB_BYTES {
        return Err(v5_err("rules_backup_too_large", "订阅大小超限"));
    }
    let sha256 = require_str(
        manifest_field(fields, "sha256")
            .ok_or_else(|| v5_err("rules_backup_entry_invalid", "订阅缺 sha256"))?,
        "subscription.sha256",
    )?;
    if !is_lower_hex_64(sha256) {
        return Err(v5_err("rules_backup_entry_invalid", "订阅哈希非法"));
    }
    Ok(V5FileEntry {
        path: path.to_string(),
        size,
        sha256: sha256.to_string(),
    })
}

// ---------------------------------------------------------------------------
// 写包
// ---------------------------------------------------------------------------

/// 写 v5 `.rstar` 包（固定写 ledger/settings/rules/photos 四域）。
///
/// `password=Some` 生成全 AES-256 包，`None` 生成全明文包；`app_version` 非空
/// 且 ≤128 UTF-8 字节；`external_sync` 忽略 `photos` 输入、照片数组为空、
/// `photo_key_set_sha256` 仅取明细引用键；`embedded` 必须覆盖账本全部明细与
/// 头像引用，缺一返回 `backup_photo_missing`。兼容入口保持 `device_name`/
/// `install_id` 写 null，新调用方使用 [`write_v5_package_with_identity`]。
#[allow(clippy::too_many_arguments)]
pub fn write_v5_package(
    source_db: &Path,
    photos: &[PhotoInput],
    rules: &RuleInput,
    out: &Path,
    password: Option<&str>,
    created_ms: i64,
    app_version: &str,
    photos_mode: V5PhotosMode,
) -> Result<V5WrittenPackage, StorageError> {
    write_v5_package_with_identity(
        source_db,
        photos,
        rules,
        out,
        password,
        created_ms,
        app_version,
        photos_mode,
        None,
        None,
    )
}

/// 写 v5 `.rstar` 包并写入可选设备身份。
///
/// `device_name`/`install_id` 为 `None` 时 manifest 写 null；为 `Some` 时必须
/// 非空且分别不超过 256/128 UTF-8 字节。其余约束同 [`write_v5_package`]。
#[allow(clippy::too_many_arguments)]
pub fn write_v5_package_with_identity(
    source_db: &Path,
    photos: &[PhotoInput],
    rules: &RuleInput,
    out: &Path,
    password: Option<&str>,
    created_ms: i64,
    app_version: &str,
    photos_mode: V5PhotosMode,
    device_name: Option<&str>,
    install_id: Option<&str>,
) -> Result<V5WrittenPackage, StorageError> {
    let (written, _diagnostics) = write_v5_package_inner(
        source_db,
        photos,
        rules,
        out,
        password,
        created_ms,
        app_version,
        photos_mode,
        device_name,
        install_id,
    )?;
    Ok(written)
}

/// 写包内部入口：返回仅在内存中的未登记键诊断（不落 manifest/日志/错误文案）。
#[allow(clippy::too_many_arguments)]
pub(crate) fn write_v5_package_inner(
    source_db: &Path,
    photos: &[PhotoInput],
    rules: &RuleInput,
    out: &Path,
    password: Option<&str>,
    created_ms: i64,
    app_version: &str,
    photos_mode: V5PhotosMode,
    device_name: Option<&str>,
    install_id: Option<&str>,
) -> Result<(V5WrittenPackage, Vec<String>), StorageError> {
    if created_ms < 0 {
        return Err(invalid_manifest("created_ms 不能为负"));
    }
    if app_version.is_empty() || app_version.len() > MAX_APP_VERSION_BYTES {
        return Err(invalid_manifest("app_version 非空且 ≤128 字节"));
    }
    if let Some(name) = device_name {
        if name.is_empty() {
            return Err(invalid_manifest("device_name 非空"));
        }
        if name.len() > MAX_DEVICE_NAME_BYTES {
            return Err(invalid_manifest("device_name 超长"));
        }
    }
    if let Some(id) = install_id {
        if id.is_empty() {
            return Err(invalid_manifest("install_id 非空"));
        }
        if id.len() > MAX_INSTALL_ID_BYTES {
            return Err(invalid_manifest("install_id 超长"));
        }
    }
    if let Some(password) = password {
        validate_password(password)?;
    }
    if fs::symlink_metadata(out).is_ok() {
        return Err(StorageError::Invalid("目标备份文件已存在".into()));
    }
    let photo_sizes = if photos_mode == V5PhotosMode::Embedded {
        let sizes = validate_photos(photos).map_err(|error| match error {
            StorageError::Io(ref io) if io.kind() == std::io::ErrorKind::NotFound => v5_err(
                "backup_photo_missing",
                "embedded 备份未包含账本引用的全部照片",
            ),
            other => other,
        })?;
        for photo in photos {
            safe_photo_key(&photo.key).map_err(|_| invalid_manifest("照片键非法"))?;
        }
        Some(sizes)
    } else {
        None
    };
    let validated_rules = validate_rule_inputs(rules)?;
    ensure_sqlite_file(source_db)?;

    let scratch = scratch_dir(out)?;
    let raw_copy = scratch.0.join("raw.db");
    let clean_copy = scratch.0.join("clean.db");
    {
        let src = Connection::open_with_flags(source_db, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
        src.execute("VACUUM INTO ?1", [path_str(&raw_copy)?])?;
    }

    let (settings_prefs, diagnostics, embedded_refs, external_keys) = {
        let conn = Connection::open(&raw_copy)?;
        let embedded_refs = if photos_mode == V5PhotosMode::Embedded {
            Some(crate::photo_sync::backup_photo_keys(&conn)?)
        } else {
            None
        };
        let external_keys = if photos_mode == V5PhotosMode::ExternalSync {
            Some(
                crate::photo_sync::referenced_keys(&conn)?
                    .into_keys()
                    .collect::<Vec<String>>(),
            )
        } else {
            None
        };
        let (prefs, diagnostics) = config_domain::capture_and_strip_v5_configs(&conn)?;
        conn.execute("VACUUM INTO ?1", [path_str(&clean_copy)?])?;
        (prefs, diagnostics, embedded_refs, external_keys)
    };

    let mut sorted_photos: Vec<(usize, &PhotoInput)> = Vec::new();
    let photo_key_set_sha256 = match photos_mode {
        V5PhotosMode::Embedded => {
            let refs = embedded_refs.ok_or_else(|| invalid_manifest("内部照片引用状态缺失"))?;
            let provided: BTreeSet<&str> = photos.iter().map(|p| p.key.as_str()).collect();
            for key in &refs {
                if !provided.contains(key.as_str()) {
                    return Err(v5_err(
                        "backup_photo_missing",
                        "embedded 备份未包含账本引用的全部照片",
                    ));
                }
            }
            sorted_photos = photos.iter().enumerate().collect();
            sorted_photos.sort_by(|a, b| a.1.key.cmp(&b.1.key));
            photo_key_set_sha256(sorted_photos.iter().map(|(_, p)| p.key.as_str()))
        }
        V5PhotosMode::ExternalSync => {
            let keys = external_keys.ok_or_else(|| invalid_manifest("内部照片引用状态缺失"))?;
            photo_key_set_sha256(keys.iter().map(String::as_str))
        }
    };

    let (db_size, summary) = {
        let conn = Connection::open(&clean_copy)?;
        let integrity: String = conn.query_row("PRAGMA integrity_check", [], |r| r.get(0))?;
        if !integrity.eq_ignore_ascii_case("ok") {
            return Err(StorageError::Invalid(format!(
                "便携副本完整性校验失败：{integrity}"
            )));
        }
        let summary = ledger_summary(&conn)?;
        if !(1..=i64::from(SCHEMA_VERSION)).contains(&summary.schema_version) {
            return Err(invalid_manifest("源库 schema_version 不受支持"));
        }
        let size = fs::symlink_metadata(&clean_copy)?.len();
        validate_db_size(size)?;
        (size, summary)
    };
    let prefs_bytes = config_domain::serialize_settings_prefs(&settings_prefs)?;
    let (settings_size, settings_sha256) = hash_bytes(&prefs_bytes);

    let rule_entry_count =
        usize::from(validated_rules.override_file.is_some()) + validated_rules.subscriptions.len();
    let total_entries = 2usize
        .checked_add(rule_entry_count)
        .and_then(|n| n.checked_add(sorted_photos.len()))
        .and_then(|n| n.checked_add(1))
        .ok_or_else(|| v5_err(ERR_PACKAGE_OVERFLOW, "条目数溢出"))?;
    if total_entries > MAX_PACKAGE_ENTRIES {
        return Err(v5_err(ERR_TOO_MANY_ENTRIES, "条目数量超限"));
    }

    let tmp_out = scratch.0.join("package.rstar");
    let manifest = {
        let file = File::create(&tmp_out)?;
        let mut writer = ZipWriter::new(BufWriter::new(file));
        let (ledger_size, ledger_sha256) = write_file_entry(
            &mut writer,
            V5_LEDGER_ENTRY,
            &clean_copy,
            password,
            db_size,
            MAX_DB_BYTES,
        )?;
        let written_settings_size =
            write_bytes_entry(&mut writer, V5_SETTINGS_ENTRY, &prefs_bytes, password)?;
        if written_settings_size != settings_size {
            return Err(StorageError::Invalid("设置文件大小异常".into()));
        }

        let mut rules_total_bytes = 0u64;
        let rule_override = match validated_rules.override_file {
            Some((entry, path, expected_size)) => {
                let (size, sha256) = write_file_entry(
                    &mut writer,
                    entry,
                    path,
                    password,
                    expected_size,
                    MAX_RULE_OVERRIDE_BYTES,
                )?;
                rules_total_bytes = rules_total_bytes
                    .checked_add(size)
                    .ok_or_else(|| v5_err("rules_backup_too_large", "规则体积溢出"))?;
                Some(V5FileEntry {
                    path: entry.to_string(),
                    size,
                    sha256,
                })
            }
            None => None,
        };
        let mut rule_subscriptions = Vec::with_capacity(validated_rules.subscriptions.len());
        for (entry, path, expected_size) in &validated_rules.subscriptions {
            let (size, sha256) = write_file_entry(
                &mut writer,
                entry,
                path,
                password,
                *expected_size,
                MAX_RULE_SUB_BYTES,
            )?;
            rules_total_bytes = rules_total_bytes
                .checked_add(size)
                .ok_or_else(|| v5_err("rules_backup_too_large", "规则体积溢出"))?;
            rule_subscriptions.push(V5FileEntry {
                path: entry.clone(),
                size,
                sha256,
            });
        }
        if rules_total_bytes > MAX_RULES_TOTAL_BYTES {
            return Err(v5_err("rules_backup_too_large", "规则总体积超限"));
        }

        let mut photo_entries = Vec::with_capacity(sorted_photos.len());
        if let Some(sizes) = &photo_sizes {
            for (index, (input_index, photo)) in sorted_photos.iter().enumerate() {
                let entry_name = format!("{V5_PHOTO_PREFIX}{index:08}.bin");
                let expected_size = sizes[*input_index];
                let (size, sha256) = write_file_entry(
                    &mut writer,
                    &entry_name,
                    &photo.path,
                    password,
                    expected_size,
                    MAX_PHOTO_BYTES,
                )?;
                photo_entries.push(V5PhotoEntry {
                    path: entry_name,
                    key: photo.key.clone(),
                    size,
                    sha256,
                });
            }
        }

        let manifest = V5Manifest {
            encrypted: password.is_some(),
            created_ms,
            app_version: app_version.to_string(),
            device_name: device_name.map(str::to_string),
            install_id: install_id.map(str::to_string),
            schema_version: summary.schema_version,
            domains: V5Domain::ALL.to_vec(),
            photos_mode,
            photo_scope: photos_mode.photo_scope(),
            photo_manifest_version: V5_PHOTO_MANIFEST_VERSION,
            photo_key_set_sha256,
            ledger: V5FileEntry {
                path: V5_LEDGER_ENTRY.to_string(),
                size: ledger_size,
                sha256: ledger_sha256,
            },
            settings: Some(V5FileEntry {
                path: V5_SETTINGS_ENTRY.to_string(),
                size: settings_size,
                sha256: settings_sha256,
            }),
            rules: Some(V5Rules {
                override_file: rule_override,
                subscriptions: rule_subscriptions,
                total_bytes: rules_total_bytes,
            }),
            photos: photo_entries,
            ledger_summary: V5LedgerCounts {
                book_count: summary.book_count,
                detail_count: summary.detail_count,
                amount_sum_cents: summary.amount_sum_cents,
            },
        };
        let manifest_text = manifest_to_text(&manifest);
        if manifest_text.len() as u64 > MAX_MANIFEST_BYTES {
            return Err(v5_err(ERR_MANIFEST_TOO_LARGE, "manifest 大小超限"));
        }
        let _ = write_bytes_entry(
            &mut writer,
            V5_MANIFEST_ENTRY,
            manifest_text.as_bytes(),
            password,
        )?;
        let mut buf = writer
            .finish()
            .map_err(|e| v5_err("invalid_zip", format!("ZIP 收尾失败: {e}")))?;
        buf.flush()?;
        buf.get_ref().sync_all()?;
        manifest
    };
    {
        let check = File::open(&tmp_out)?;
        let mut zip = ZipArchive::new(BufReader::new(check))
            .map_err(|e| v5_err("invalid_zip", format!("ZIP 自检失败: {e}")))?;
        for i in 0..zip.len() {
            let name = zip.name_for_index(i).unwrap_or_default().to_string();
            let (declared, compressed) = entry_sizes(&mut zip, i)?;
            check_compression_ratio(declared, compressed, &name)?;
        }
    }
    publish_new_file(&tmp_out, out)?;
    let parent = out
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    sync_dir(parent);
    Ok((
        V5WrittenPackage {
            path: out.to_path_buf(),
            manifest,
        },
        diagnostics.unknown_keys(),
    ))
}

// ---------------------------------------------------------------------------
// 包布局、验证与提取
// ---------------------------------------------------------------------------

fn valid_v5_photo_entry(name: &str) -> bool {
    crate::backup_package::valid_photo_entry(name)
}

fn validate_v5_entry_name(name: &str) -> Result<(), StorageError> {
    if name.is_empty() {
        return Err(v5_err("invalid_package_layout", "条目名为空"));
    }
    if name.starts_with('/')
        || name.contains('\\')
        || name.chars().any(is_control_char)
        || (name.len() >= 2 && name.as_bytes()[1] == b':')
    {
        return Err(v5_err("unsafe_path", format!("条目不安全：{name}")));
    }
    if name.ends_with('/') {
        return Err(v5_err(
            "invalid_package_layout",
            format!("不接受目录条目：{name}"),
        ));
    }
    if name
        .split('/')
        .any(|segment| segment.is_empty() || segment == "." || segment == "..")
    {
        return Err(v5_err("unsafe_path", format!("条目路径穿越：{name}")));
    }
    let allowed = name == V5_MANIFEST_ENTRY
        || name == V5_LEDGER_ENTRY
        || name == V5_SETTINGS_ENTRY
        || name == RULE_OVERRIDE_ENTRY
        || subscription_file_name(name).is_some()
        || valid_v5_photo_entry(name);
    if !allowed {
        return Err(v5_err(
            "invalid_package_layout",
            format!("不可识别的条目：{name}"),
        ));
    }
    Ok(())
}

fn v5_entry_mode<R: Read + Seek>(
    zip: &mut ZipArchive<R>,
    idx: usize,
) -> Result<EntryMode, StorageError> {
    entry_mode(zip, idx).map_err(|_| {
        v5_err(
            "unsupported_encryption",
            "条目加密方式不受支持（仅支持 AES-256 或全明文）",
        )
    })
}

fn v5_domain_limit(name: &str) -> u64 {
    if name == V5_LEDGER_ENTRY {
        MAX_DB_BYTES
    } else if name == V5_SETTINGS_ENTRY {
        MAX_PREFS_BYTES
    } else if name == RULE_OVERRIDE_ENTRY {
        MAX_RULE_OVERRIDE_BYTES
    } else if name.starts_with(RULE_SUBSCRIPTIONS_PREFIX) {
        MAX_RULE_SUB_BYTES
    } else if name.starts_with(V5_PHOTO_PREFIX) {
        MAX_PHOTO_BYTES
    } else {
        MAX_MANIFEST_BYTES
    }
}

fn v5_domain_limit_code(name: &str) -> &'static str {
    if name == V5_LEDGER_ENTRY {
        ERR_DB_TOO_LARGE
    } else if name == V5_SETTINGS_ENTRY {
        "backup_settings_too_large"
    } else if name.starts_with("rules/") {
        "rules_backup_too_large"
    } else if name.starts_with(V5_PHOTO_PREFIX) {
        ERR_PHOTO_TOO_LARGE
    } else {
        ERR_MANIFEST_TOO_LARGE
    }
}

fn password_bytes(password: Option<&str>, encrypted: bool) -> &[u8] {
    if encrypted {
        password.unwrap_or_default().as_bytes()
    } else {
        b""
    }
}

fn read_manifest_text_v5<R: Read + Seek>(
    zip: &mut ZipArchive<R>,
    idx: usize,
    pw: &[u8],
    expected_size: u64,
    encrypted: bool,
) -> Result<String, StorageError> {
    let mut entry = zip.by_index_decrypt(idx, pw).map_err(|_| {
        if encrypted {
            v5_err("wrong_password", "manifest 解密失败（口令错误或包损坏）")
        } else {
            v5_err("invalid_zip", "manifest 读取失败")
        }
    })?;
    let cap = expected_size.min(MAX_MANIFEST_BYTES);
    let mut out = Vec::new();
    let n = entry
        .by_ref()
        .take(cap + 1)
        .read_to_end(&mut out)
        .map_err(|_| {
            if encrypted {
                v5_err("wrong_password", "manifest 解密失败（口令错误或包损坏）")
            } else {
                v5_err("invalid_zip", "manifest 读取失败")
            }
        })?;
    if n as u64 > MAX_MANIFEST_BYTES {
        return Err(v5_err(ERR_MANIFEST_TOO_LARGE, "manifest 超限"));
    }
    if n as u64 != expected_size {
        return Err(v5_err(ERR_COMPRESSION_RATIO, "manifest 展开大小与声明不符"));
    }
    String::from_utf8(out).map_err(|_| invalid_manifest("manifest 不是 UTF-8"))
}

fn read_v5_entry_bytes<R: Read + Seek>(
    zip: &mut ZipArchive<R>,
    path: &str,
    pw: &[u8],
    expected_size: u64,
    expected_sha: &str,
    limit: u64,
    limit_code: &str,
    is_rule: bool,
) -> Result<Vec<u8>, StorageError> {
    let idx = find_entry(zip, path)
        .map_err(|_| v5_err("invalid_package_layout", format!("缺少条目：{path}")))?;
    let (declared, compressed) = entry_sizes(zip, idx)?;
    if declared > limit {
        return Err(v5_err(limit_code, format!("条目展开大小超限：{path}")));
    }
    check_compression_ratio(declared, compressed, path)?;
    if declared != expected_size {
        return Err(v5_err(
            ERR_COMPRESSION_RATIO,
            format!("条目展开大小与 manifest 不符：{path}"),
        ));
    }
    let mut entry = zip.by_index_decrypt(idx, pw).map_err(|_| {
        if is_rule {
            v5_err("rules_backup_corrupt", format!("规则条目解密失败：{path}"))
        } else {
            v5_err("checksum_mismatch", format!("条目解密失败：{path}"))
        }
    })?;
    let mut out = Vec::new();
    entry
        .by_ref()
        .take(limit.saturating_add(1))
        .read_to_end(&mut out)
        .map_err(|_| {
            if is_rule {
                v5_err("rules_backup_corrupt", format!("规则条目读取失败：{path}"))
            } else {
                v5_err("checksum_mismatch", format!("条目读取失败：{path}"))
            }
        })?;
    if out.len() as u64 > limit {
        return Err(v5_err(limit_code, format!("条目展开大小超限：{path}")));
    }
    if out.len() as u64 != expected_size {
        return Err(if is_rule {
            v5_err("rules_backup_corrupt", format!("规则条目大小不符：{path}"))
        } else {
            v5_err("checksum_mismatch", format!("条目大小不符：{path}"))
        });
    }
    let (_, sha) = hash_bytes(&out);
    if sha != expected_sha {
        return Err(if is_rule {
            v5_err("rules_backup_corrupt", format!("规则条目校验失败：{path}"))
        } else {
            v5_err("checksum_mismatch", format!("条目 SHA-256 不符：{path}"))
        });
    }
    Ok(out)
}

/// 验证 v5 包：布局/路径/重复/加密模式/限额/压缩比/严格 manifest/全部条目哈希，
/// 并解析 `settings/prefs.json` 语义（分类错误整包拒）。
pub fn verify_v5_package(path: &Path, password: Option<&str>) -> Result<V5Manifest, StorageError> {
    let file = File::open(path)?;
    let mut zip =
        ZipArchive::new(BufReader::new(file)).map_err(|_| v5_err("invalid_zip", "不是有效 ZIP"))?;
    if zip.len() > MAX_PACKAGE_ENTRIES {
        return Err(v5_err(ERR_TOO_MANY_ENTRIES, "条目数量超限"));
    }
    // `zip` 读取层用按名索引的表保存条目，同名重复项会被折叠；这里按中央目录
    // 原始记录数核对，确保重复条目返回稳定错误码而不被静默合并。
    if let Some(raw_entries) = raw_central_directory_entry_count(path) {
        if raw_entries > MAX_PACKAGE_ENTRIES {
            return Err(v5_err(ERR_TOO_MANY_ENTRIES, "条目数量超限"));
        }
        if raw_entries > zip.len() {
            return Err(v5_err("duplicate_entry", "ZIP 中央目录存在重复条目"));
        }
    }
    let mut names: Vec<String> = Vec::with_capacity(zip.len());
    let mut seen_names = HashSet::new();
    let mut manifest_idx: Option<usize> = None;
    for i in 0..zip.len() {
        let name = zip
            .name_for_index(i)
            .ok_or_else(|| v5_err("invalid_package_layout", "条目名缺失"))?
            .to_string();
        validate_v5_entry_name(&name)?;
        if !seen_names.insert(name.clone()) {
            return Err(v5_err("duplicate_entry", format!("ZIP 条目重复：{name}")));
        }
        if name == V5_MANIFEST_ENTRY {
            if manifest_idx.is_some() {
                return Err(v5_err("duplicate_entry", "manifest 条目重复"));
            }
            manifest_idx = Some(i);
        }
        names.push(name);
    }
    let manifest_idx =
        manifest_idx.ok_or_else(|| v5_err("invalid_package_layout", "缺少 manifest.json 条目"))?;
    let manifest_mode = v5_entry_mode(&mut zip, manifest_idx)?;
    let is_aes = manifest_mode == EntryMode::Aes256;
    let pw: &[u8] = if is_aes {
        let Some(password) = password else {
            return Err(v5_err("wrong_password", "该备份已加密，需要输入密码"));
        };
        if password.trim().is_empty() || password.chars().count() < MIN_PASSWORD_CHARS {
            return Err(v5_err("wrong_password", "备份口令长度不足或错误"));
        }
        password.as_bytes()
    } else {
        b""
    };
    let (manifest_declared, manifest_compressed) = entry_sizes(&mut zip, manifest_idx)?;
    if manifest_declared > MAX_MANIFEST_BYTES {
        return Err(v5_err(ERR_MANIFEST_TOO_LARGE, "manifest 大小超限"));
    }
    check_compression_ratio(manifest_declared, manifest_compressed, V5_MANIFEST_ENTRY)?;
    let manifest_text =
        read_manifest_text_v5(&mut zip, manifest_idx, pw, manifest_declared, is_aes)?;
    let manifest = parse_v5_manifest(&manifest_text)?;
    if manifest.encrypted != is_aes {
        return Err(v5_err(
            "encryption_mode_mismatch",
            "manifest 与条目加密状态不一致",
        ));
    }

    struct ExpectedEntry {
        size: u64,
        sha256: String,
        is_rule: bool,
    }
    let mut expected: HashMap<String, ExpectedEntry> = HashMap::new();
    let mut add_expected =
        |path: &str, size: u64, sha256: &str, is_rule: bool| -> Result<(), StorageError> {
            if expected
                .insert(
                    path.to_string(),
                    ExpectedEntry {
                        size,
                        sha256: sha256.to_string(),
                        is_rule,
                    },
                )
                .is_some()
            {
                return Err(invalid_manifest("manifest 条目路径重复"));
            }
            Ok(())
        };
    add_expected(
        &manifest.ledger.path,
        manifest.ledger.size,
        &manifest.ledger.sha256,
        false,
    )?;
    if let Some(settings) = &manifest.settings {
        add_expected(&settings.path, settings.size, &settings.sha256, false)?;
    }
    if let Some(rules) = &manifest.rules {
        if let Some(entry) = &rules.override_file {
            add_expected(&entry.path, entry.size, &entry.sha256, true)?;
        }
        for entry in &rules.subscriptions {
            add_expected(&entry.path, entry.size, &entry.sha256, true)?;
        }
    }
    for photo in &manifest.photos {
        add_expected(&photo.path, photo.size, &photo.sha256, false)?;
    }
    let expected_entry_count = expected
        .len()
        .checked_add(1)
        .ok_or_else(|| v5_err(ERR_PACKAGE_OVERFLOW, "条目数溢出"))?;
    if expected_entry_count > MAX_PACKAGE_ENTRIES {
        return Err(v5_err(ERR_TOO_MANY_ENTRIES, "条目数量超限"));
    }
    if zip.len() != expected_entry_count {
        let missing_rule = expected
            .keys()
            .any(|name| !seen_names.contains(name) && name.starts_with("rules/"));
        if missing_rule {
            return Err(v5_err(
                "rules_backup_corrupt",
                "manifest 声明的规则条目缺失",
            ));
        }
        return Err(v5_err(
            "invalid_package_layout",
            "ZIP 条目集合与 manifest 不一致",
        ));
    }
    let mut seen_paths = HashSet::new();
    for (i, name) in names.iter().enumerate() {
        if i == manifest_idx {
            continue;
        }
        let Some(entry) = expected.get(name) else {
            return Err(v5_err(
                "invalid_package_layout",
                format!("未知条目：{name}"),
            ));
        };
        if !seen_paths.insert(name.clone()) {
            return Err(v5_err("duplicate_entry", format!("ZIP 条目重复：{name}")));
        }
        if v5_entry_mode(&mut zip, i)? != manifest_mode {
            return Err(v5_err(
                "encryption_mode_mismatch",
                format!("同一包内加密状态不一致：{name}"),
            ));
        }
        let limit = v5_domain_limit(name);
        if entry.size > limit {
            return Err(v5_err(
                v5_domain_limit_code(name),
                format!("条目展开大小超限：{name}"),
            ));
        }
        let (declared_size, compressed_size) = entry_sizes(&mut zip, i)?;
        if declared_size > limit {
            return Err(v5_err(
                v5_domain_limit_code(name),
                format!("条目展开大小超限：{name}"),
            ));
        }
        check_compression_ratio(declared_size, compressed_size, name)?;
        if declared_size != entry.size {
            return Err(v5_err(
                ERR_COMPRESSION_RATIO,
                format!("条目展开大小与 manifest 不符：{name}"),
            ));
        }
        let (got_size, got_sha) = match hash_zip_entry(&mut zip, i, pw, entry.size) {
            Ok(value) => value,
            Err(_) if entry.is_rule => {
                return Err(v5_err(
                    "rules_backup_corrupt",
                    format!("规则条目校验失败：{name}"),
                ))
            }
            Err(_) => {
                return Err(v5_err(
                    "checksum_mismatch",
                    format!("条目读取/校验失败：{name}"),
                ))
            }
        };
        if got_size != entry.size || got_sha != entry.sha256 {
            if entry.is_rule {
                return Err(v5_err(
                    "rules_backup_corrupt",
                    format!("规则条目校验失败：{name}"),
                ));
            }
            return Err(v5_err(
                "checksum_mismatch",
                format!("条目大小或 SHA-256 不符：{name}"),
            ));
        }
    }
    if seen_paths.len() != expected.len() {
        let missing_rule = expected
            .keys()
            .any(|name| !seen_paths.contains(name) && name.starts_with("rules/"));
        if missing_rule {
            return Err(v5_err(
                "rules_backup_corrupt",
                "manifest 声明的规则条目缺失",
            ));
        }
        return Err(v5_err("invalid_package_layout", "manifest 声明的条目缺失"));
    }

    // 读侧 prefs 语义校验：未知键忽略；已登记 Ledger/Excluded 整包拒。
    if let Some(settings) = &manifest.settings {
        let bytes = read_v5_entry_bytes(
            &mut zip,
            &settings.path,
            pw,
            settings.size,
            &settings.sha256,
            MAX_PREFS_BYTES,
            "backup_settings_too_large",
            false,
        )?;
        let _ = config_domain::parse_settings_prefs_bytes(&bytes)?;
    }
    Ok(manifest)
}

/// 读取中央目录原始记录数（含被按名索引折叠的重复条目）；结构不识别时返回 `None`。
fn raw_central_directory_entry_count(path: &Path) -> Option<usize> {
    let mut file = File::open(path).ok()?;
    let len = file.metadata().ok()?.len();
    if len < 22 {
        return None;
    }
    let tail_len = len.min(22 + 65_535);
    file.seek(std::io::SeekFrom::End(-(tail_len as i64))).ok()?;
    let mut tail = vec![0u8; tail_len as usize];
    file.read_exact(&mut tail).ok()?;
    let eocd_rel = tail
        .windows(4)
        .rposition(|w| w == [0x50, 0x4b, 0x05, 0x06])?;
    let eocd = &tail[eocd_rel..];
    if eocd.len() < 22 {
        return None;
    }
    let total16 = u16::from_le_bytes([eocd[10], eocd[11]]) as u64;
    let cd_size32 = u32::from_le_bytes([eocd[12], eocd[13], eocd[14], eocd[15]]) as u64;
    let cd_off32 = u32::from_le_bytes([eocd[16], eocd[17], eocd[18], eocd[19]]) as u64;
    if total16 != 0xFFFF && cd_size32 != 0xFFFF_FFFF && cd_off32 != 0xFFFF_FFFF {
        return usize::try_from(total16).ok();
    }
    let eocd_pos = len - tail_len + eocd_rel as u64;
    if eocd_pos < 20 {
        return None;
    }
    let mut locator = [0u8; 20];
    file.seek(std::io::SeekFrom::Start(eocd_pos - 20)).ok()?;
    file.read_exact(&mut locator).ok()?;
    if locator[0..4] != [0x50, 0x4b, 0x06, 0x07] {
        return None;
    }
    let z64_off = u64::from_le_bytes(locator[8..16].try_into().ok()?);
    let mut z64 = [0u8; 56];
    file.seek(std::io::SeekFrom::Start(z64_off)).ok()?;
    file.read_exact(&mut z64).ok()?;
    if z64[0..4] != [0x50, 0x4b, 0x06, 0x06] {
        return None;
    }
    usize::try_from(u64::from_le_bytes(z64[32..40].try_into().ok()?)).ok()
}

/// 只读探测 v5 包是否 AES-256 加密（不验证内容）。
pub fn package_is_encrypted_v5(path: &Path) -> Result<bool, StorageError> {
    let file = File::open(path)?;
    let mut zip =
        ZipArchive::new(BufReader::new(file)).map_err(|_| v5_err("invalid_zip", "不是有效 ZIP"))?;
    let mut manifest_idx = None;
    for i in 0..zip.len() {
        let Some(name) = zip.name_for_index(i) else {
            continue;
        };
        if name == V5_MANIFEST_ENTRY {
            if manifest_idx.is_some() {
                return Err(v5_err("duplicate_entry", "manifest 条目重复"));
            }
            manifest_idx = Some(i);
        }
    }
    let idx =
        manifest_idx.ok_or_else(|| v5_err("invalid_package_layout", "缺少 manifest.json 条目"))?;
    Ok(v5_entry_mode(&mut zip, idx)? == EntryMode::Aes256)
}

/// 只读探测 `.rstar` 是否为 v5 包（区分旧 v1-v4）：
///
/// 先看是否带 v5 独有的 `ledger/db.sqlite`/`settings/prefs.json` 条目（条目名不加密），
/// 否则读取 `manifest.json` 前缀判断首字符是否为 JSON `{`（旧包首行是 `rstar-backup`）。
/// 打不开 ZIP 或加密 manifest 且无可用口令时返回 `false`，交给旧路径给出对应错误。
pub fn package_is_v5(path: &Path, password: Option<&str>) -> Result<bool, StorageError> {
    let file = File::open(path)?;
    let mut zip = match ZipArchive::new(BufReader::new(file)) {
        Ok(zip) => zip,
        Err(_) => return Ok(false),
    };
    let mut manifest_idx = None;
    for i in 0..zip.len() {
        let Some(name) = zip.name_for_index(i) else {
            continue;
        };
        if name == V5_LEDGER_ENTRY || name == V5_SETTINGS_ENTRY {
            return Ok(true);
        }
        if name == V5_MANIFEST_ENTRY {
            manifest_idx = Some(i);
        }
    }
    let Some(idx) = manifest_idx else {
        return Ok(false);
    };
    let mode = match v5_entry_mode(&mut zip, idx) {
        Ok(mode) => mode,
        Err(_) => return Ok(false),
    };
    let pw: &[u8] = if mode == EntryMode::Aes256 {
        match password {
            Some(password) if !password.trim().is_empty() => password.as_bytes(),
            _ => return Ok(false),
        }
    } else {
        b""
    };
    let mut reader = match zip.by_index_decrypt(idx, pw) {
        Ok(reader) => reader,
        Err(_) => return Ok(false),
    };
    let mut buf = [0u8; 32];
    let mut filled = 0usize;
    while filled < buf.len() {
        match reader.read(&mut buf[filled..]) {
            Ok(0) => break,
            Ok(n) => filled += n,
            Err(_) => return Ok(false),
        }
    }
    let start = buf[..filled]
        .iter()
        .position(|b| !b.is_ascii_whitespace())
        .unwrap_or(filled);
    Ok(buf.get(start) == Some(&b'{'))
}

/// 校验解出的账本快照与 manifest 一致（迁移前）：
/// `PRAGMA integrity_check`、`ledger_summary` 三计数与 `schema_version` 对齐，
/// 且快照内不含 Settings/Excluded 残留配置。
pub fn verify_v5_ledger_snapshot(
    db_path: &Path,
    manifest: &V5Manifest,
) -> Result<LedgerSummary, StorageError> {
    let conn = Connection::open_with_flags(db_path, OpenFlags::SQLITE_OPEN_READ_ONLY)
        .map_err(|_| invalid_manifest("账本快照无法只读打开"))?;
    let integrity: String = conn
        .query_row("PRAGMA integrity_check", [], |row| row.get(0))
        .map_err(|_| invalid_manifest("账本完整性查询失败"))?;
    if !integrity.eq_ignore_ascii_case("ok") {
        return Err(invalid_manifest("账本完整性校验失败"));
    }
    let summary = match ledger_summary(&conn) {
        Ok(summary) => summary,
        Err(StorageError::Invalid(message)) if message.starts_with("ledger_summary_overflow") => {
            return Err(StorageError::Invalid(message));
        }
        Err(_) => return Err(invalid_manifest("账本汇总读取失败")),
    };
    if summary.schema_version != manifest.schema_version
        || summary.book_count != manifest.ledger_summary.book_count
        || summary.detail_count != manifest.ledger_summary.detail_count
        || summary.amount_sum_cents != manifest.ledger_summary.amount_sum_cents
    {
        return Err(invalid_manifest(
            "ledger_summary 或 schema_version 与 manifest 不符",
        ));
    }
    let mut stmt = conn
        .prepare("SELECT key FROM configs")
        .map_err(|_| invalid_manifest("账本 configs 读取失败"))?;
    let rows = stmt
        .query_map([], |row| row.get::<_, String>(0))
        .map_err(|_| invalid_manifest("账本 configs 读取失败"))?;
    for row in rows {
        let key = row.map_err(|_| invalid_manifest("账本 configs 读取失败"))?;
        match config_domain::lookup_config_domain(&key) {
            Some(ConfigDomain::Settings) | Some(ConfigDomain::Excluded) => {
                return Err(invalid_manifest(
                    "账本快照含未清理的 Settings/Excluded 配置",
                ));
            }
            _ => {}
        }
    }
    Ok(summary)
}

fn temp_extract_path(parent: &Path, tag: &str) -> PathBuf {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    parent.join(format!(".rstar-v5-{tag}-{}-{nanos}", std::process::id()))
}

/// 提取账本 DB 到 `out_db`（复用已通过 [`verify_v5_package`] 的 manifest）。
pub fn extract_v5_database_verified(
    path: &Path,
    password: Option<&str>,
    out_db: &Path,
    manifest: &V5Manifest,
) -> Result<(), StorageError> {
    let file = File::open(path)?;
    let mut zip =
        ZipArchive::new(BufReader::new(file)).map_err(|_| v5_err("invalid_zip", "不是有效 ZIP"))?;
    let idx = find_entry(&zip, &manifest.ledger.path)
        .map_err(|_| v5_err("invalid_package_layout", "缺少账本条目"))?;
    let pw = password_bytes(password, manifest.encrypted);
    let parent = out_db.parent().unwrap_or_else(|| Path::new("."));
    fs::create_dir_all(parent)?;
    let tmp = temp_extract_path(parent, "db");
    let result = (|| -> Result<(), StorageError> {
        let mut out = BufWriter::new(
            fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .open(&tmp)
                .map_err(|_| v5_err("unsafe_path", "账本暂存目标已存在或不可创建"))?,
        );
        let mut hasher = Sha256::new();
        let mut written = 0u64;
        {
            let mut entry = zip
                .by_index_decrypt(idx, pw)
                .map_err(|_| v5_err("checksum_mismatch", "解密 DB 失败"))?;
            let mut buf = [0u8; 64 * 1024];
            loop {
                let n = entry.read(&mut buf)?;
                if n == 0 {
                    break;
                }
                written = written
                    .checked_add(n as u64)
                    .ok_or_else(|| v5_err(ERR_PACKAGE_OVERFLOW, "DB 大小溢出"))?;
                if written > manifest.ledger.size {
                    return Err(v5_err("checksum_mismatch", "DB 展开大小超过 manifest"));
                }
                if written > MAX_DB_BYTES {
                    return Err(v5_err(ERR_DB_TOO_LARGE, "DB 展开大小超限"));
                }
                hasher.update(&buf[..n]);
                out.write_all(&buf[..n])?;
            }
        }
        out.flush()?;
        out.get_ref().sync_all()?;
        drop(out);
        if written != manifest.ledger.size || hex(&hasher.finalize()) != manifest.ledger.sha256 {
            return Err(v5_err(
                "checksum_mismatch",
                "DB 校验失败（大小或 SHA-256 不符）",
            ));
        }
        if out_db.exists() {
            fs::remove_file(out_db)?;
        }
        fs::rename(&tmp, out_db)?;
        Ok(())
    })();
    if result.is_err() {
        let _ = fs::remove_file(&tmp);
    }
    result
}

/// 验证 v5 包并提取账本 DB，同时校验提取出的账本汇总/配置清理不变式。
pub fn extract_v5_database(
    path: &Path,
    password: Option<&str>,
    out_db: &Path,
) -> Result<V5Manifest, StorageError> {
    let manifest = verify_v5_package(path, password)?;
    extract_v5_database_verified(path, password, out_db, &manifest)?;
    let _ = verify_v5_ledger_snapshot(out_db, &manifest)?;
    Ok(manifest)
}

/// 读取并解析包内 `settings/prefs.json`（复用已验证 manifest；只返回已登记 Settings 键）。
pub fn read_v5_prefs_verified(
    path: &Path,
    password: Option<&str>,
    manifest: &V5Manifest,
) -> Result<BTreeMap<String, String>, StorageError> {
    let Some(settings) = &manifest.settings else {
        return Err(v5_err("invalid_settings", "包不含 settings 域"));
    };
    let file = File::open(path)?;
    let mut zip =
        ZipArchive::new(BufReader::new(file)).map_err(|_| v5_err("invalid_zip", "不是有效 ZIP"))?;
    let pw = password_bytes(password, manifest.encrypted);
    let bytes = read_v5_entry_bytes(
        &mut zip,
        &settings.path,
        pw,
        settings.size,
        &settings.sha256,
        MAX_PREFS_BYTES,
        "backup_settings_too_large",
        false,
    )?;
    config_domain::parse_settings_prefs_bytes(&bytes)
}

/// 验证 v5 包并读取 `settings/prefs.json`（返回 manifest 与已登记 Settings 键值）。
pub fn read_v5_prefs(
    path: &Path,
    password: Option<&str>,
) -> Result<(V5Manifest, BTreeMap<String, String>), StorageError> {
    let manifest = verify_v5_package(path, password)?;
    let prefs = read_v5_prefs_verified(path, password, &manifest)?;
    Ok((manifest, prefs))
}

/// 提取内嵌照片到 `out_dir`（按逻辑键相对路径落盘；external_sync 返回空）。
pub fn extract_v5_photos_verified(
    path: &Path,
    password: Option<&str>,
    out_dir: &Path,
    manifest: &V5Manifest,
) -> Result<Vec<V5PhotoEntry>, StorageError> {
    match fs::symlink_metadata(out_dir) {
        Ok(meta) => {
            if meta.file_type().is_symlink() || !meta.is_dir() {
                return Err(v5_err("unsafe_path", "照片暂存目录不是真实目录"));
            }
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            fs::create_dir_all(out_dir)?;
            match fs::symlink_metadata(out_dir) {
                Ok(meta) if !meta.file_type().is_symlink() && meta.is_dir() => {}
                _ => return Err(v5_err("unsafe_path", "照片暂存目录不是真实目录")),
            }
        }
        Err(e) => return Err(e.into()),
    }
    if manifest.photos_mode == V5PhotosMode::ExternalSync || manifest.photos.is_empty() {
        return Ok(Vec::new());
    }
    let file = File::open(path)?;
    let mut zip =
        ZipArchive::new(BufReader::new(file)).map_err(|_| v5_err("invalid_zip", "不是有效 ZIP"))?;
    let pw = password_bytes(password, manifest.encrypted);
    for photo in &manifest.photos {
        let rel = safe_photo_key(&photo.key).map_err(|_| invalid_manifest("照片键非法"))?;
        let idx = find_entry(&zip, &photo.path)
            .map_err(|_| v5_err("invalid_package_layout", "缺少照片条目"))?;
        ensure_real_photo_parents(out_dir, &rel)?;
        let dest = out_dir.join(rel);
        match fs::symlink_metadata(&dest) {
            Ok(_) => {
                return Err(v5_err(
                    "unsafe_path",
                    format!("照片暂存目标已存在或不是普通文件：{}", photo.path),
                ))
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => return Err(e.into()),
        }
        let result = (|| -> Result<(), StorageError> {
            let mut out = BufWriter::new(
                fs::OpenOptions::new()
                    .write(true)
                    .create_new(true)
                    .open(&dest)
                    .map_err(|_| v5_err("unsafe_path", "照片暂存目标不可创建"))?,
            );
            let mut hasher = Sha256::new();
            let mut written = 0u64;
            {
                let mut entry = zip
                    .by_index_decrypt(idx, pw)
                    .map_err(|_| v5_err("checksum_mismatch", "解密照片失败"))?;
                let mut buf = [0u8; 64 * 1024];
                loop {
                    let n = entry.read(&mut buf)?;
                    if n == 0 {
                        break;
                    }
                    written = written
                        .checked_add(n as u64)
                        .ok_or_else(|| v5_err(ERR_PACKAGE_OVERFLOW, "照片大小溢出"))?;
                    if written > photo.size || written > MAX_PHOTO_BYTES {
                        return Err(v5_err(ERR_PHOTO_TOO_LARGE, "照片展开大小超限"));
                    }
                    hasher.update(&buf[..n]);
                    out.write_all(&buf[..n])?;
                }
            }
            out.flush()?;
            out.get_ref().sync_all()?;
            drop(out);
            if written != photo.size || hex(&hasher.finalize()) != photo.sha256 {
                return Err(v5_err(
                    "checksum_mismatch",
                    "照片校验失败（大小或 SHA-256 不符）",
                ));
            }
            Ok(())
        })();
        if let Err(error) = result {
            let _ = fs::remove_file(&dest);
            return Err(error);
        }
    }
    Ok(manifest.photos.clone())
}

/// 逐段确保照片键的父目录都在 `root` 内且为真实目录（拒绝符号链接/junction/文件占位）。
fn ensure_real_photo_parents(root: &Path, rel: &Path) -> Result<(), StorageError> {
    let Some(parent) = rel.parent() else {
        return Ok(());
    };
    if parent.as_os_str().is_empty() {
        return Ok(());
    }
    let mut cur = root.to_path_buf();
    for component in parent.components() {
        let std::path::Component::Normal(part) = component else {
            return Err(v5_err("unsafe_path", "照片键路径非法"));
        };
        cur.push(part);
        match fs::symlink_metadata(&cur) {
            Ok(meta) if meta.file_type().is_symlink() || !meta.is_dir() => {
                return Err(v5_err("unsafe_path", "照片暂存父路径不是真实目录"));
            }
            Ok(_) => {}
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                fs::create_dir(&cur).map_err(|_| v5_err("unsafe_path", "无法创建照片暂存目录"))?;
                match fs::symlink_metadata(&cur) {
                    Ok(meta) if !meta.file_type().is_symlink() && meta.is_dir() => {}
                    _ => return Err(v5_err("unsafe_path", "照片暂存目录类型非法")),
                }
            }
            Err(e) => return Err(e.into()),
        }
    }
    Ok(())
}

/// 验证 v5 包并提取内嵌照片。
pub fn extract_v5_photos(
    path: &Path,
    password: Option<&str>,
    out_dir: &Path,
) -> Result<(V5Manifest, Vec<V5PhotoEntry>), StorageError> {
    let manifest = verify_v5_package(path, password)?;
    let photos = extract_v5_photos_verified(path, password, out_dir, &manifest)?;
    Ok((manifest, photos))
}

/// 提取受管规则到 `out_dir`（布局同旧包：`auto_overrides.ini` + `subscriptions/<64hex>.json`）。
pub fn extract_v5_rules_verified(
    path: &Path,
    password: Option<&str>,
    out_dir: &Path,
    manifest: &V5Manifest,
) -> Result<(), StorageError> {
    ensure_safe_dir(out_dir)?;
    let Some(rules) = &manifest.rules else {
        return Ok(());
    };
    let file = File::open(path)?;
    let mut zip =
        ZipArchive::new(BufReader::new(file)).map_err(|_| v5_err("invalid_zip", "不是有效 ZIP"))?;
    let pw = password_bytes(password, manifest.encrypted);
    if let Some(entry) = &rules.override_file {
        if entry.path != RULE_OVERRIDE_ENTRY {
            return Err(v5_err("rules_backup_entry_invalid", "覆盖条目名非法"));
        }
        let idx = find_entry(&zip, &entry.path)
            .map_err(|_| v5_err("rules_backup_corrupt", "缺少覆盖条目"))?;
        let bytes = read_rule_entry(&mut zip, idx, pw, entry.size, &entry.sha256)?;
        write_new_file_synced(&out_dir.join("auto_overrides.ini"), &bytes, "覆盖条目")?;
    }
    if !rules.subscriptions.is_empty() {
        let subs_dir = out_dir.join("subscriptions");
        ensure_safe_dir(&subs_dir)?;
        for entry in &rules.subscriptions {
            let Some(name) = subscription_file_name(&entry.path) else {
                return Err(v5_err("rules_backup_entry_invalid", "订阅条目名非法"));
            };
            let idx = find_entry(&zip, &entry.path)
                .map_err(|_| v5_err("rules_backup_corrupt", "缺少订阅条目"))?;
            let bytes = read_rule_entry(&mut zip, idx, pw, entry.size, &entry.sha256)?;
            write_new_file_synced(&subs_dir.join(name), &bytes, "订阅条目")?;
        }
        sync_dir(&subs_dir);
    }
    sync_dir(out_dir);
    Ok(())
}

/// 验证 v5 包并提取受管规则。
pub fn extract_v5_rules(
    path: &Path,
    password: Option<&str>,
    out_dir: &Path,
) -> Result<V5Manifest, StorageError> {
    let manifest = verify_v5_package(path, password)?;
    extract_v5_rules_verified(path, password, out_dir, &manifest)?;
    Ok(manifest)
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used, clippy::expect_used)]

    use super::*;
    use crate::backup_package::{verify_package, write_package, RuleInput, RuleSubscriptionInput};
    use crate::migrate;
    use std::sync::atomic::{AtomicU64, Ordering};
    use std::time::{SystemTime, UNIX_EPOCH};
    use zip::write::SimpleFileOptions;
    use zip::{AesMode, CompressionMethod};

    const PW: &str = "v5-test-password";
    const CREATED_MS: i64 = 1_764_000_000_000;
    const APP_VERSION: &str = "1.2.3+45";

    static DIR_COUNTER: AtomicU64 = AtomicU64::new(0);

    const SETTINGS_PREFS: &[(&str, &str)] = &[
        ("amount_font", "serif"),
        ("app_language", "zh"),
        ("custom_reminders", "[{\"id\":1,\"hour\":9}]"),
        ("theme_mode", "dark"),
        ("ui_report_preset", "trend"),
    ];
    const LEDGER_CONFIGS: &[(&str, &str)] = &[
        ("auto_book_id", "9"),
        ("auto_draft:42", "draft-body"),
        ("current_book_id", "1"),
        ("home_data_slots", "slots"),
        ("home_show_quick_entry", "1"),
        ("import_fp:1:abc", "1"),
        ("month_start_day", "15"),
        ("saved_filters_1", "filter"),
    ];
    const EXCLUDED_CONFIGS: &[(&str, &str)] = &[
        ("alipan_token_bundle", "SECRET-TOKEN-XYZ"),
        ("auto_claim:1", "1"),
        ("auto_confirmed:1", "1"),
        ("auto_draft_row:7", "row"),
        ("auto_event:old-v1", "v1"),
        ("auto_event:v2:evt", "v2"),
        ("auto_rp:v1:abc", "rp"),
        ("auto_xchan:pkg", "xchan"),
        ("backup_last_ms", "1"),
        ("cloud_plain_upload_ack", "1"),
        ("fx_last_sync_ms", "1"),
        ("holiday_cache", "x"),
        ("network_enabled", "1"),
        ("ocr_draft_book:1", "1"),
        ("photo_sync_last_ms", "1"),
    ];
    const UNKNOWN_CONFIGS: &[(&str, &str)] =
        &[("custom_future:1", "keep"), ("future_unknown", "keep-me")];

    const EMBEDDED_PHOTO_KEYS: [&str; 6] = [
        "book_1/a.jpg",
        "book_1/avatar.png",
        "book_1/avatar_deleted.png",
        "book_1/b.png",
        "book_1/deleted_only.jpg",
        "book_2/c.webp",
    ];
    const EXTERNAL_PHOTO_KEYS: [&str; 4] = [
        "book_1/a.jpg",
        "book_1/b.png",
        "book_1/deleted_only.jpg",
        "book_2/c.webp",
    ];

    fn temp_dir(tag: &str) -> PathBuf {
        let stamp = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let n = DIR_COUNTER.fetch_add(1, Ordering::SeqCst);
        let dir =
            std::env::temp_dir().join(format!("rstar-v5-{tag}-{}-{stamp}-{n}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn assert_code<T: std::fmt::Debug>(result: Result<T, StorageError>, code: &str) {
        let err = result.unwrap_err().to_string();
        assert!(err.contains(code), "expected `{code}`, got `{err}`");
    }

    fn reject_text(text: &str, expected: &str) {
        let err = parse_v5_manifest(text)
            .expect_err("mutated manifest should be rejected")
            .to_string();
        assert!(err.contains(expected), "expected `{expected}`, got `{err}`");
    }

    fn reject_manifest(manifest: &V5Manifest, expected: &str) {
        reject_text(&manifest_to_text(manifest), expected);
    }

    fn mutated(base: &str, old: &str, new: &str) -> String {
        assert!(base.contains(old), "fixture text lacks `{old}`");
        base.replacen(old, new, 1)
    }

    fn photo_bytes(key: &str) -> Vec<u8> {
        format!("photo-bytes:{key}:{}", key.len()).into_bytes()
    }

    struct Fixture {
        dir: PathBuf,
        db: PathBuf,
        photos: Vec<PhotoInput>,
        rules: RuleInput,
        override_bytes: Vec<u8>,
    }

    fn build_fixture(tag: &str) -> Fixture {
        let dir = temp_dir(tag);
        let db = dir.join("source.db");
        {
            let conn = Connection::open(&db).unwrap();
            migrate::migrate(&conn).unwrap();
            conn.execute_batch(
                "INSERT INTO currencies(id, code, name) VALUES (0, 'CNY', '人民币'), (1, 'USD', '美元');
                 INSERT INTO books(id, name, deleted) VALUES (1, '合成账本', 0), (2, '美元账本', 0), (3, '已删账本', 1);
                 INSERT INTO members(id, book_id, name, deleted, avatar_path) VALUES
                     (1, 1, '成员甲', 0, 'book_1/avatar.png'),
                     (2, 1, '成员乙', 1, 'book_1/avatar_deleted.png');
                 INSERT INTO details(id, book_id, detail_type, time_ms, amount_cents, currency_id, deleted, img_json) VALUES
                     (100, 1, 0, 1000, 12345, 0, 0, '{\"s\":[\"book_1/a.jpg\",\"book_1/b.png\"]}'),
                     (101, 2, 0, 2000, 5000, 1, 0, '{\"s\":[\"book_2/c.webp\"]}'),
                     (102, 1, 0, 3000, 777, 0, 1, '{\"s\":[\"book_1/deleted_only.jpg\"]}'),
                     (103, 1, 0, 4000, -200, 0, 0, NULL),
                     (104, 1, 0, 5000, 1000, 0, 0, NULL);",
            )
            .unwrap();
            for (key, value) in SETTINGS_PREFS
                .iter()
                .chain(LEDGER_CONFIGS.iter())
                .chain(EXCLUDED_CONFIGS.iter())
                .chain(UNKNOWN_CONFIGS.iter())
            {
                conn.execute(
                    "INSERT INTO configs(key, value) VALUES (?1, ?2)",
                    rusqlite::params![key, value],
                )
                .unwrap();
            }
            conn.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);")
                .unwrap();
        }
        let photos_dir = dir.join("photos_src");
        fs::create_dir_all(&photos_dir).unwrap();
        let mut photos = Vec::new();
        for key in EMBEDDED_PHOTO_KEYS {
            let path = photos_dir.join(key.replace('/', "_"));
            fs::write(&path, photo_bytes(key)).unwrap();
            photos.push(PhotoInput {
                key: key.to_string(),
                path,
            });
        }
        let override_bytes = b"[meta]\nschema = 1\n".to_vec();
        let override_path = dir.join("auto_overrides.ini");
        fs::write(&override_path, &override_bytes).unwrap();
        let subs_dir = dir.join("subs_src");
        fs::create_dir_all(&subs_dir).unwrap();
        let sub_b_name = format!("{}.json", "b".repeat(64));
        let sub_a_name = format!("{}.json", "a".repeat(64));
        let sub_b = subs_dir.join(&sub_b_name);
        let sub_a = subs_dir.join(&sub_a_name);
        fs::write(&sub_b, b"{\"rule\":\"b\"}").unwrap();
        fs::write(&sub_a, b"{\"rule\":\"a\"}").unwrap();
        let rules = RuleInput {
            override_path: Some(override_path),
            subscriptions: vec![
                RuleSubscriptionInput {
                    file_name: sub_b_name,
                    path: sub_b,
                },
                RuleSubscriptionInput {
                    file_name: sub_a_name,
                    path: sub_a,
                },
            ],
        };
        Fixture {
            dir,
            db,
            photos,
            rules,
            override_bytes,
        }
    }

    fn write_plain_embedded(fx: &Fixture, name: &str) -> (PathBuf, V5Manifest) {
        let out = fx.dir.join(name);
        let written = write_v5_package(
            &fx.db,
            &fx.photos,
            &fx.rules,
            &out,
            None,
            CREATED_MS,
            APP_VERSION,
            V5PhotosMode::Embedded,
        )
        .unwrap();
        (out, written.manifest)
    }

    fn config_keys(conn: &Connection) -> Vec<String> {
        let mut stmt = conn
            .prepare("SELECT key FROM configs ORDER BY key")
            .unwrap();
        let rows = stmt.query_map([], |r| r.get::<_, String>(0)).unwrap();
        rows.map(|r| r.unwrap()).collect()
    }

    fn expected_ledger_config_keys() -> Vec<String> {
        let mut keys: Vec<String> = LEDGER_CONFIGS
            .iter()
            .chain(UNKNOWN_CONFIGS.iter())
            .map(|(k, _)| (*k).to_string())
            .collect();
        keys.sort();
        keys
    }

    fn read_plain_entries(path: &Path) -> Vec<(String, Vec<u8>)> {
        let mut zip = ZipArchive::new(BufReader::new(File::open(path).unwrap())).unwrap();
        let mut out = Vec::new();
        for i in 0..zip.len() {
            let name = zip.name_for_index(i).unwrap().to_string();
            let mut entry = zip.by_index_decrypt(i, b"").unwrap();
            let mut bytes = Vec::new();
            entry.read_to_end(&mut bytes).unwrap();
            out.push((name, bytes));
        }
        out
    }

    fn write_plain_zip(path: &Path, entries: &[(String, Vec<u8>)]) {
        let mut zip = ZipWriter::new(BufWriter::new(File::create(path).unwrap()));
        let opts = SimpleFileOptions::default().compression_method(CompressionMethod::Deflated);
        for (name, bytes) in entries {
            zip.start_file(name.as_str(), opts).unwrap();
            zip.write_all(bytes).unwrap();
        }
        zip.finish().unwrap();
    }

    fn replace_bytes(haystack: &[u8], needle: &[u8], replacement: &[u8]) -> Vec<u8> {
        assert_eq!(needle.len(), replacement.len());
        let mut out = Vec::with_capacity(haystack.len());
        let mut i = 0usize;
        while i < haystack.len() {
            if i + needle.len() <= haystack.len() && &haystack[i..i + needle.len()] == needle {
                out.extend_from_slice(replacement);
                i += needle.len();
            } else {
                out.push(haystack[i]);
                i += 1;
            }
        }
        out
    }

    fn rewrite_settings_bytes(src: &Path, dest: &Path, new_prefs: &[u8]) {
        let mut entries = read_plain_entries(src);
        let manifest_idx = entries
            .iter()
            .position(|(name, _)| name == V5_MANIFEST_ENTRY)
            .unwrap();
        let manifest_text = String::from_utf8(entries.remove(manifest_idx).1).unwrap();
        let mut manifest = parse_v5_manifest(&manifest_text).unwrap();
        let (size, sha) = hash_bytes(new_prefs);
        manifest.settings = Some(V5FileEntry {
            path: V5_SETTINGS_ENTRY.to_string(),
            size,
            sha256: sha,
        });
        for (name, bytes) in &mut entries {
            if name == V5_SETTINGS_ENTRY {
                *bytes = new_prefs.to_vec();
            }
        }
        entries.push((
            V5_MANIFEST_ENTRY.to_string(),
            manifest_to_text(&manifest).into_bytes(),
        ));
        write_plain_zip(dest, &entries);
    }

    #[test]
    fn roundtrip_both_modes_and_encryptions() {
        let fx = build_fixture("roundtrip");
        let embedded_hash = photo_key_set_sha256(EMBEDDED_PHOTO_KEYS);
        let external_hash = photo_key_set_sha256(EXTERNAL_PHOTO_KEYS);
        let expected_prefs: BTreeMap<String, String> = SETTINGS_PREFS
            .iter()
            .map(|(k, v)| ((*k).to_string(), (*v).to_string()))
            .collect();
        for mode in [V5PhotosMode::Embedded, V5PhotosMode::ExternalSync] {
            for pw in [Some(PW), None] {
                let label = format!(
                    "{}-{}",
                    mode.as_str(),
                    if pw.is_some() { "aes" } else { "plain" }
                );
                let out = fx.dir.join(format!("{label}.rstar"));
                let written = write_v5_package(
                    &fx.db,
                    &fx.photos,
                    &fx.rules,
                    &out,
                    pw,
                    CREATED_MS,
                    APP_VERSION,
                    mode,
                )
                .unwrap();
                let manifest = &written.manifest;
                assert_eq!(manifest.encrypted, pw.is_some());
                assert_eq!(manifest.created_ms, CREATED_MS);
                assert_eq!(manifest.app_version, APP_VERSION);
                assert_eq!(manifest.device_name, None);
                assert_eq!(manifest.install_id, None);
                assert_eq!(manifest.schema_version, 13);
                assert_eq!(manifest.domains, V5Domain::ALL.to_vec());
                assert_eq!(manifest.photos_mode, mode);
                assert_eq!(manifest.photo_scope, mode.photo_scope());
                assert_eq!(manifest.photo_manifest_version, V5_PHOTO_MANIFEST_VERSION);
                assert_eq!(manifest.ledger.path, V5_LEDGER_ENTRY);
                assert_eq!(manifest.settings.as_ref().unwrap().path, V5_SETTINGS_ENTRY);
                assert_eq!(
                    manifest.ledger_summary,
                    V5LedgerCounts {
                        book_count: 2,
                        detail_count: 4,
                        amount_sum_cents: 18145,
                    }
                );
                let rules = manifest.rules.as_ref().unwrap();
                let override_meta = rules.override_file.as_ref().unwrap();
                assert_eq!(override_meta.path, RULE_OVERRIDE_ENTRY);
                assert_eq!(override_meta.size, fx.override_bytes.len() as u64);
                let sub_names: Vec<String> =
                    rules.subscriptions.iter().map(|e| e.path.clone()).collect();
                assert_eq!(
                    sub_names,
                    vec![
                        format!("{}{}.json", RULE_SUBSCRIPTIONS_PREFIX, "a".repeat(64)),
                        format!("{}{}.json", RULE_SUBSCRIPTIONS_PREFIX, "b".repeat(64)),
                    ],
                    "订阅按路径升序：{label}"
                );
                assert_eq!(
                    rules.total_bytes,
                    fx.override_bytes.len() as u64
                        + b"{\"rule\":\"a\"}".len() as u64
                        + b"{\"rule\":\"b\"}".len() as u64
                );
                match mode {
                    V5PhotosMode::Embedded => {
                        assert_eq!(manifest.photo_key_set_sha256, embedded_hash);
                        let keys: Vec<&str> =
                            manifest.photos.iter().map(|p| p.key.as_str()).collect();
                        assert_eq!(keys, EMBEDDED_PHOTO_KEYS.to_vec());
                        for (index, photo) in manifest.photos.iter().enumerate() {
                            assert_eq!(photo.path, format!("photos/{index:08}.bin"));
                            assert_eq!(photo.size, photo_bytes(&photo.key).len() as u64);
                            assert_eq!(photo.sha256, hash_bytes(&photo_bytes(&photo.key)).1);
                        }
                    }
                    V5PhotosMode::ExternalSync => {
                        assert_eq!(manifest.photo_key_set_sha256, external_hash);
                        assert!(manifest.photos.is_empty());
                    }
                }
                let text = manifest_to_text(manifest);
                assert!(text.starts_with(
                    "{\"format\":\"rstar-backup-v5\",\"format_version\":5,\"app_version\":\"1.2.3+45\",\"device_name\":null,\"install_id\":null,\"schema_version\":13,"
                ));
                assert!(text.ends_with(
                    ",\"ledger_summary\":{\"book_count\":2,\"detail_count\":4,\"amount_sum_cents\":18145}}"
                ));
                // 确定性：同输入再写一次 manifest 文本一致。
                let out2 = fx.dir.join(format!("{label}-again.rstar"));
                let written2 = write_v5_package(
                    &fx.db,
                    &fx.photos,
                    &fx.rules,
                    &out2,
                    pw,
                    CREATED_MS,
                    APP_VERSION,
                    mode,
                )
                .unwrap();
                assert_eq!(manifest_to_text(&written2.manifest), text);
                // 验包
                let verified = verify_v5_package(&out, pw).unwrap();
                assert_eq!(verified, *manifest);
                assert_eq!(manifest_to_text(&verified), text);
                assert_eq!(package_is_encrypted_v5(&out).unwrap(), pw.is_some());
                if pw.is_some() {
                    assert_code(verify_v5_package(&out, None), "wrong_password");
                    assert_code(
                        verify_v5_package(&out, Some("wrong-password")),
                        "wrong_password",
                    );
                } else {
                    assert_eq!(verify_v5_package(&out, Some(PW)).unwrap(), *manifest);
                }
                // prefs：仅 Settings
                let (prefs_manifest, prefs) = read_v5_prefs(&out, pw).unwrap();
                assert_eq!(prefs_manifest, *manifest);
                assert_eq!(prefs, expected_prefs);
                // 提取 DB 并检查分类清理
                let out_db = fx.dir.join(format!("{label}.db"));
                let extracted_manifest = extract_v5_database(&out, pw, &out_db).unwrap();
                assert_eq!(extracted_manifest, *manifest);
                let conn = Connection::open(&out_db).unwrap();
                assert_eq!(config_keys(&conn), expected_ledger_config_keys());
                let secret_count: i64 = conn
                    .query_row(
                        "SELECT COUNT(*) FROM configs WHERE value LIKE '%SECRET-TOKEN-XYZ%'",
                        [],
                        |r| r.get(0),
                    )
                    .unwrap();
                assert_eq!(secret_count, 0);
                let deleted_details: i64 = conn
                    .query_row("SELECT COUNT(*) FROM details WHERE deleted = 1", [], |r| {
                        r.get(0)
                    })
                    .unwrap();
                assert_eq!(deleted_details, 1);
                let deleted_img: String = conn
                    .query_row("SELECT img_json FROM details WHERE id = 102", [], |r| {
                        r.get(0)
                    })
                    .unwrap();
                assert_eq!(deleted_img, "{\"s\":[\"book_1/deleted_only.jpg\"]}");
                let deleted_books: i64 = conn
                    .query_row("SELECT COUNT(*) FROM books WHERE deleted = 1", [], |r| {
                        r.get(0)
                    })
                    .unwrap();
                assert_eq!(deleted_books, 1);
                assert_eq!(
                    verify_v5_ledger_snapshot(&out_db, manifest)
                        .unwrap()
                        .amount_sum_cents,
                    18145
                );
                drop(conn);
                // 提取照片
                let out_photos = fx.dir.join(format!("{label}-photos"));
                let (_, extracted_photos) = extract_v5_photos(&out, pw, &out_photos).unwrap();
                if mode == V5PhotosMode::Embedded {
                    assert_eq!(extracted_photos, manifest.photos);
                    for photo in &manifest.photos {
                        let path = out_photos.join(&photo.key);
                        assert_eq!(fs::read(&path).unwrap(), photo_bytes(&photo.key));
                    }
                } else {
                    assert!(extracted_photos.is_empty());
                    assert_eq!(fs::read_dir(&out_photos).unwrap().count(), 0);
                }
                // 提取规则
                let out_rules = fx.dir.join(format!("{label}-rules"));
                extract_v5_rules(&out, pw, &out_rules).unwrap();
                assert_eq!(
                    fs::read(out_rules.join("auto_overrides.ini")).unwrap(),
                    fx.override_bytes
                );
                let sub_a = out_rules
                    .join("subscriptions")
                    .join(format!("{}.json", "a".repeat(64)));
                let sub_b = out_rules
                    .join("subscriptions")
                    .join(format!("{}.json", "b".repeat(64)));
                assert_eq!(fs::read(sub_a).unwrap(), b"{\"rule\":\"a\"}");
                assert_eq!(fs::read(sub_b).unwrap(), b"{\"rule\":\"b\"}");
                // 旧 parser 拒 v5（AES/明文）
                assert!(
                    verify_package(&out, pw).is_err(),
                    "旧 parser 带同模式口令必须拒 v5：{label}"
                );
                assert!(
                    verify_package(&out, None).is_err(),
                    "旧 parser 无口令必须拒 v5：{label}"
                );
                assert!(
                    verify_package(&out, Some(PW)).is_err(),
                    "旧 parser 带口令必须拒 v5：{label}"
                );
            }
        }
    }

    #[test]
    fn ledger_summary_empty_soft_delete_multicurrency_and_overflow() {
        let conn = Connection::open_in_memory().unwrap();
        migrate::migrate(&conn).unwrap();
        assert_eq!(
            ledger_summary(&conn).unwrap(),
            LedgerSummary {
                schema_version: 13,
                book_count: 0,
                detail_count: 0,
                amount_sum_cents: 0,
            }
        );
        conn.execute_batch(
            "INSERT INTO currencies(id, code, name) VALUES (0, 'CNY', '人民币'), (1, 'USD', '美元');
             INSERT INTO books(id, name, deleted) VALUES (1, '账本一', 0), (2, '账本二', 0), (3, '已删', 1);
             INSERT INTO details(id, book_id, detail_type, time_ms, amount_cents, currency_id, deleted) VALUES
                 (1, 1, 0, 1000, 12345, 0, 0),
                 (2, 2, 0, 2000, 5000, 1, 0),
                 (3, 1, 0, 3000, 777, 0, 1),
                 (4, 1, 0, 4000, -200, 0, 0),
                 (5, 1, 0, 5000, 1000, 0, 0);",
        )
        .unwrap();
        assert_eq!(
            ledger_summary(&conn).unwrap(),
            LedgerSummary {
                schema_version: 13,
                book_count: 2,
                detail_count: 4,
                amount_sum_cents: 18145,
            }
        );

        let overflow = Connection::open_in_memory().unwrap();
        migrate::migrate(&overflow).unwrap();
        overflow
            .execute_batch(
                "INSERT INTO currencies(id, code, name) VALUES (0, 'CNY', '人民币');
                 INSERT INTO books(id, name) VALUES (1, '溢出账本');
                 INSERT INTO details(id, book_id, detail_type, time_ms, amount_cents) VALUES
                     (1, 1, 0, 1, 9223372036854775807),
                     (2, 1, 0, 2, 1);",
            )
            .unwrap();
        assert_code(ledger_summary(&overflow), "ledger_summary_overflow");
    }

    #[test]
    fn manifest_schema_rejects_unknown_missing_duplicate_float_u64_and_invalid_fields() {
        let fx = build_fixture("schema");
        let (_, manifest) = write_plain_embedded(&fx, "plain.rstar");
        let base = manifest_to_text(&manifest);

        // 顶层结构：未知键/缺键/重复键/Float/u64 越界/尾随/非对象
        reject_text(
            &mutated(
                &base,
                "\"format_version\":5",
                "\"format_version\":5,\"future\":1",
            ),
            "invalid_manifest",
        );
        reject_text(
            &mutated(&base, ",\"schema_version\":13", ""),
            "invalid_manifest",
        );
        reject_text(
            &mutated(
                &base,
                "\"schema_version\":13",
                "\"schema_version\":13,\"schema_version\":13",
            ),
            "invalid_manifest",
        );
        reject_text(
            &mutated(&base, "\"format_version\":5", "\"format_version\":5.0"),
            "invalid_manifest",
        );
        reject_text(
            &mutated(
                &base,
                "\"format_version\":5",
                "\"format_version\":9223372036854775808",
            ),
            "invalid_manifest",
        );
        reject_text(&format!("{base} trailing"), "invalid_manifest");
        reject_text("[]", "invalid_manifest");

        // format / version
        reject_text(
            &mutated(
                &base,
                "\"format\":\"rstar-backup-v5\"",
                "\"format\":\"rstar-backup-v4\"",
            ),
            "package_version_unsupported",
        );
        reject_text(
            &mutated(&base, "\"format_version\":5", "\"format_version\":4"),
            "package_version_unsupported",
        );

        // app_version / device_name / install_id
        reject_text(
            &mutated(
                &base,
                &format!("\"app_version\":\"{APP_VERSION}\""),
                "\"app_version\":\"\"",
            ),
            "invalid_manifest",
        );
        reject_text(
            &mutated(
                &base,
                &format!("\"app_version\":\"{APP_VERSION}\""),
                &format!("\"app_version\":\"{}\"", "v".repeat(129)),
            ),
            "invalid_manifest",
        );
        reject_text(
            &mutated(&base, "\"device_name\":null", "\"device_name\":7"),
            "invalid_manifest",
        );
        reject_text(
            &mutated(&base, "\"install_id\":null", "\"install_id\":[]"),
            "invalid_manifest",
        );
        reject_text(
            &mutated(
                &base,
                "\"device_name\":null",
                &format!("\"device_name\":\"{}\"", "d".repeat(257)),
            ),
            "invalid_manifest",
        );
        reject_text(
            &mutated(
                &base,
                "\"install_id\":null",
                &format!("\"install_id\":\"{}\"", "i".repeat(129)),
            ),
            "invalid_manifest",
        );

        // schema_version / created_ms / encryption
        reject_text(
            &mutated(&base, "\"schema_version\":13", "\"schema_version\":0"),
            "invalid_manifest",
        );
        reject_text(
            &mutated(&base, "\"schema_version\":13", "\"schema_version\":14"),
            "invalid_manifest",
        );
        reject_text(
            &mutated(
                &base,
                &format!("\"created_ms\":{CREATED_MS}"),
                "\"created_ms\":-1",
            ),
            "invalid_manifest",
        );
        reject_text(
            &mutated(
                &base,
                "\"encryption\":\"none\"",
                "\"encryption\":\"zipcrypto\"",
            ),
            "invalid_manifest",
        );

        // domains
        let domains = "\"domains\":[\"ledger\",\"settings\",\"rules\",\"photos\"]";
        for bad in [
            "[\"settings\",\"ledger\",\"rules\",\"photos\"]",
            "[\"ledger\",\"ledger\",\"rules\",\"photos\"]",
            "[\"settings\",\"rules\",\"photos\"]",
            "[\"ledger\",\"settings\",\"rules\"]",
            "[\"ledger\",\"settings\",\"rules\",\"photos\",\"extra\"]",
        ] {
            reject_text(
                &mutated(&base, domains, &format!("\"domains\":{bad}")),
                "invalid_manifest",
            );
        }

        // photos_mode / photo_scope / photo_manifest_version / key set hash
        reject_text(
            &mutated(
                &base,
                "\"photos_mode\":\"embedded\"",
                "\"photos_mode\":\"none\"",
            ),
            "invalid_manifest",
        );
        reject_text(
            &mutated(
                &base,
                "\"photo_scope\":\"details_and_avatars\"",
                "\"photo_scope\":\"details_only\"",
            ),
            "invalid_manifest",
        );
        reject_text(
            &mutated(
                &base,
                "\"photo_manifest_version\":1",
                "\"photo_manifest_version\":0",
            ),
            "invalid_manifest",
        );
        let key_set_field = format!(
            "\"photo_key_set_sha256\":\"{}\"",
            manifest.photo_key_set_sha256
        );
        reject_text(
            &mutated(
                &base,
                &key_set_field,
                &format!("\"photo_key_set_sha256\":\"{}\"", "0".repeat(64)),
            ),
            "invalid_manifest",
        );
        reject_text(
            &mutated(
                &base,
                &key_set_field,
                &format!(
                    "\"photo_key_set_sha256\":\"{}\"",
                    manifest.photo_key_set_sha256.to_uppercase()
                ),
            ),
            "invalid_manifest",
        );

        // ledger 条目
        reject_text(
            &mutated(
                &base,
                "\"ledger\":{\"path\":\"ledger/db.sqlite\"",
                "\"ledger\":{\"path\":\"ledger/x.sqlite\"",
            ),
            "invalid_manifest",
        );
        reject_text(
            &mutated(
                &base,
                "\"ledger\":{\"path\":\"ledger/db.sqlite\",\"size\"",
                "\"ledger\":{\"path\":\"ledger/db.sqlite\",\"extra\":1,\"size\"",
            ),
            "invalid_manifest",
        );
        let ledger_size = format!(
            "\"ledger\":{{\"path\":\"ledger/db.sqlite\",\"size\":{}",
            manifest.ledger.size
        );
        reject_text(
            &mutated(
                &base,
                &ledger_size,
                "\"ledger\":{\"path\":\"ledger/db.sqlite\",\"size\":0",
            ),
            "invalid_manifest",
        );
        reject_text(
            &mutated(
                &base,
                &ledger_size,
                &format!(
                    "\"ledger\":{{\"path\":\"ledger/db.sqlite\",\"size\":{}",
                    MAX_DB_BYTES + 1
                ),
            ),
            ERR_DB_TOO_LARGE,
        );
        reject_text(
            &mutated(
                &base,
                &ledger_size,
                "\"ledger\":{\"path\":\"ledger/db.sqlite\",\"size\":-1",
            ),
            "invalid_manifest",
        );

        // ledger_summary
        reject_text(
            &mutated(
                &base,
                "\"ledger_summary\":{\"book_count\":2",
                "\"ledger_summary\":{\"book_count\":-1",
            ),
            "invalid_manifest",
        );
        reject_text(
            &mutated(
                &base,
                "\"ledger_summary\":{\"book_count\":2",
                "\"ledger_summary\":{\"extra\":1,\"book_count\":2",
            ),
            "invalid_manifest",
        );

        // manifest 超过 8 MiB
        let oversized = " ".repeat((MAX_MANIFEST_BYTES as usize) + 1);
        assert_code(parse_v5_manifest(&oversized), ERR_MANIFEST_TOO_LARGE);

        // 结构克隆：域与条目对应、规则/照片排序限额、可空字段
        let mut m = manifest.clone();
        m.settings = None;
        reject_manifest(&m, "invalid_manifest");
        let mut m = manifest.clone();
        m.domains.retain(|d| *d != V5Domain::Settings);
        reject_manifest(&m, "invalid_manifest");
        let mut m = manifest.clone();
        m.rules = None;
        reject_manifest(&m, "invalid_manifest");
        let mut m = manifest.clone();
        m.domains.retain(|d| *d != V5Domain::Rules);
        reject_manifest(&m, "invalid_manifest");
        let mut m = manifest.clone();
        m.rules.as_mut().unwrap().total_bytes += 1;
        reject_manifest(&m, "rules_backup_entry_invalid");
        let mut m = manifest.clone();
        m.rules.as_mut().unwrap().subscriptions.swap(0, 1);
        reject_manifest(&m, "rules_backup_entry_invalid");
        let mut m = manifest.clone();
        m.rules.as_mut().unwrap().subscriptions[0].path =
            format!("{}{}.json", RULE_SUBSCRIPTIONS_PREFIX, "A".repeat(64));
        reject_manifest(&m, "rules_backup_entry_invalid");
        let mut m = manifest.clone();
        m.rules
            .as_mut()
            .unwrap()
            .override_file
            .as_mut()
            .unwrap()
            .path = "rules/other.ini".into();
        reject_manifest(&m, "invalid_manifest");
        let mut m = manifest.clone();
        m.photos.swap(0, 1);
        reject_manifest(&m, "invalid_manifest");
        let mut m = manifest.clone();
        m.photos[1].path = "photos/00000002.bin".into();
        reject_manifest(&m, "invalid_manifest");
        let mut m = manifest.clone();
        m.photos[0].key = "book_1/../evil.jpg".into();
        reject_manifest(&m, "invalid_manifest");
        let mut m = manifest.clone();
        m.photos[0].sha256 = m.photos[0].sha256.to_uppercase();
        reject_manifest(&m, "invalid_manifest");
        let mut m = manifest.clone();
        m.photos[0].size = MAX_PHOTO_BYTES + 1;
        reject_manifest(&m, "backup_photo_too_large");
        let mut m = manifest.clone();
        m.settings.as_mut().unwrap().size = MAX_PREFS_BYTES + 1;
        reject_manifest(&m, "backup_settings_too_large");
        let mut m = manifest.clone();
        m.photos_mode = V5PhotosMode::ExternalSync;
        m.photo_scope = V5PhotoScope::DetailsOnly;
        reject_manifest(&m, "invalid_manifest");

        // 正向：device_name/install_id 最大合法长度；无 settings/rules 域时显式 null
        let mut m = manifest.clone();
        m.device_name = Some("d".repeat(256));
        m.install_id = Some("i".repeat(128));
        let text = manifest_to_text(&m);
        assert_eq!(parse_v5_manifest(&text).unwrap(), m);
        let mut m = manifest.clone();
        m.domains = vec![V5Domain::Ledger, V5Domain::Photos];
        m.settings = None;
        m.rules = None;
        let parsed = parse_v5_manifest(&manifest_to_text(&m)).unwrap();
        assert_eq!(parsed.domains, vec![V5Domain::Ledger, V5Domain::Photos]);
        assert!(parsed.settings.is_none());
        assert!(parsed.rules.is_none());
    }

    #[test]
    fn embedded_missing_photo_limits_and_external_sync_ignores_photo_input() {
        let fx = build_fixture("missing");
        let scratch_leftovers = || -> Vec<String> {
            fs::read_dir(&fx.dir)
                .unwrap()
                .filter_map(|e| e.ok())
                .map(|e| e.file_name().to_string_lossy().to_string())
                .filter(|n| n.starts_with(".rstar-work-"))
                .collect()
        };
        // 缺头像引用键
        let missing_avatar: Vec<PhotoInput> = fx
            .photos
            .iter()
            .filter(|p| p.key != "book_1/avatar.png")
            .cloned()
            .collect();
        let out = fx.dir.join("missing-avatar.rstar");
        assert_code(
            write_v5_package(
                &fx.db,
                &missing_avatar,
                &fx.rules,
                &out,
                None,
                CREATED_MS,
                APP_VERSION,
                V5PhotosMode::Embedded,
            ),
            "backup_photo_missing",
        );
        assert!(!out.exists());
        assert!(scratch_leftovers().is_empty(), "失败写包须清理临时目录");

        // 缺明细引用键（软删明细的照片也在引用键集）
        let missing_detail: Vec<PhotoInput> = fx
            .photos
            .iter()
            .filter(|p| p.key != "book_1/deleted_only.jpg")
            .cloned()
            .collect();
        let out = fx.dir.join("missing-detail.rstar");
        assert_code(
            write_v5_package(
                &fx.db,
                &missing_detail,
                &fx.rules,
                &out,
                None,
                CREATED_MS,
                APP_VERSION,
                V5PhotosMode::Embedded,
            ),
            "backup_photo_missing",
        );
        assert!(!out.exists());

        // 键齐全但磁盘文件缺失
        let mut on_disk_missing = fx.photos.clone();
        for photo in &mut on_disk_missing {
            if photo.key == "book_1/a.jpg" {
                photo.path = fx.dir.join("no-such-photo.bin");
            }
        }
        let out = fx.dir.join("missing-file.rstar");
        assert_code(
            write_v5_package(
                &fx.db,
                &on_disk_missing,
                &fx.rules,
                &out,
                None,
                CREATED_MS,
                APP_VERSION,
                V5PhotosMode::Embedded,
            ),
            "backup_photo_missing",
        );
        assert!(!out.exists());

        // 照片数量 > 20,000
        let many: Vec<PhotoInput> = (0..=MAX_PHOTOS)
            .map(|i| PhotoInput {
                key: format!("book_1/p{i}.jpg"),
                path: fx.dir.join("nope.bin"),
            })
            .collect();
        let out = fx.dir.join("too-many.rstar");
        assert_code(
            write_v5_package(
                &fx.db,
                &many,
                &fx.rules,
                &out,
                None,
                CREATED_MS,
                APP_VERSION,
                V5PhotosMode::Embedded,
            ),
            ERR_TOO_MANY_PHOTOS,
        );
        assert!(!out.exists());

        // 单张照片 > 64 MiB（稀疏文件仅校验元数据）
        let huge_path = fx.dir.join("huge.bin");
        File::create(&huge_path)
            .unwrap()
            .set_len(MAX_PHOTO_BYTES + 1)
            .unwrap();
        let huge = vec![PhotoInput {
            key: "book_1/a.jpg".into(),
            path: huge_path,
        }];
        let out = fx.dir.join("huge.rstar");
        assert_code(
            write_v5_package(
                &fx.db,
                &huge,
                &fx.rules,
                &out,
                None,
                CREATED_MS,
                APP_VERSION,
                V5PhotosMode::Embedded,
            ),
            ERR_PHOTO_TOO_LARGE,
        );
        assert!(!out.exists());

        // 照片键路径穿越
        let bad_key_path = fx.dir.join("bad-key.bin");
        fs::write(&bad_key_path, b"x").unwrap();
        let bad_key = vec![PhotoInput {
            key: "book_1/../evil.jpg".into(),
            path: bad_key_path,
        }];
        let out = fx.dir.join("bad-key.rstar");
        let err = write_v5_package(
            &fx.db,
            &bad_key,
            &fx.rules,
            &out,
            None,
            CREATED_MS,
            APP_VERSION,
            V5PhotosMode::Embedded,
        )
        .unwrap_err()
        .to_string();
        assert!(err.contains("照片键非法"), "{err}");
        assert!(!out.exists());

        // external_sync：忽略 photos 输入（即使路径不存在）也能成功，photos 恒空
        let bogus = vec![PhotoInput {
            key: "book_1/a.jpg".into(),
            path: fx.dir.join("not-there.bin"),
        }];
        let out = fx.dir.join("external-ignores.rstar");
        let written = write_v5_package(
            &fx.db,
            &bogus,
            &fx.rules,
            &out,
            None,
            CREATED_MS,
            APP_VERSION,
            V5PhotosMode::ExternalSync,
        )
        .unwrap();
        assert!(written.manifest.photos.is_empty());
        assert_eq!(
            written.manifest.photo_key_set_sha256,
            photo_key_set_sha256(EXTERNAL_PHOTO_KEYS)
        );
        verify_v5_package(&out, None).unwrap();
        assert!(scratch_leftovers().is_empty());
    }

    #[test]
    fn compression_ratio_rejected_on_write_and_verify() {
        let dir = temp_dir("ratio");
        let db = dir.join("ratio.db");
        {
            let conn = Connection::open(&db).unwrap();
            migrate::migrate(&conn).unwrap();
            conn.execute_batch(
                "INSERT INTO currencies(id, code, name) VALUES (0, 'CNY', '人民币');
                 INSERT INTO books(id, name) VALUES (1, '压缩比账本');
                 INSERT INTO details(id, book_id, detail_type, time_ms, amount_cents, img_json) VALUES
                     (1, 1, 0, 1000, 100, '{\"s\":[\"book_1/zeros.bin\"]}');",
            )
            .unwrap();
            conn.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);")
                .unwrap();
        }
        let zeros = vec![0u8; 100_000];
        let photo_path = dir.join("zeros.bin");
        fs::write(&photo_path, &zeros).unwrap();
        let photo = PhotoInput {
            key: "book_1/zeros.bin".into(),
            path: photo_path,
        };
        let out = dir.join("ratio.rstar");
        assert_code(
            write_v5_package(
                &db,
                std::slice::from_ref(&photo),
                &RuleInput::empty(),
                &out,
                None,
                CREATED_MS,
                APP_VERSION,
                V5PhotosMode::Embedded,
            ),
            ERR_COMPRESSION_RATIO,
        );
        assert!(!out.exists());

        // 读侧：声明 100 KiB 全零照片的明文包，verify 必须拒绝高压缩比
        let ledger_bytes = b"SQLite format 3\0".to_vec();
        let (ledger_size, ledger_sha) = hash_bytes(&ledger_bytes);
        let (photo_size, photo_sha) = hash_bytes(&zeros);
        let manifest = V5Manifest {
            encrypted: false,
            created_ms: CREATED_MS,
            app_version: "unknown".into(),
            device_name: None,
            install_id: None,
            schema_version: 13,
            domains: vec![V5Domain::Ledger, V5Domain::Photos],
            photos_mode: V5PhotosMode::Embedded,
            photo_scope: V5PhotoScope::DetailsAndAvatars,
            photo_manifest_version: V5_PHOTO_MANIFEST_VERSION,
            photo_key_set_sha256: photo_key_set_sha256(["book_1/zeros.bin"]),
            ledger: V5FileEntry {
                path: V5_LEDGER_ENTRY.into(),
                size: ledger_size,
                sha256: ledger_sha,
            },
            settings: None,
            rules: None,
            photos: vec![V5PhotoEntry {
                path: "photos/00000000.bin".into(),
                key: "book_1/zeros.bin".into(),
                size: photo_size,
                sha256: photo_sha,
            }],
            ledger_summary: V5LedgerCounts {
                book_count: 1,
                detail_count: 1,
                amount_sum_cents: 100,
            },
        };
        let raw = dir.join("ratio-read.rstar");
        {
            let file = File::create(&raw).unwrap();
            let mut writer = ZipWriter::new(BufWriter::new(file));
            let opts = SimpleFileOptions::default().compression_method(CompressionMethod::Deflated);
            writer.start_file(V5_LEDGER_ENTRY, opts).unwrap();
            writer.write_all(&ledger_bytes).unwrap();
            writer.start_file("photos/00000000.bin", opts).unwrap();
            writer.write_all(&zeros).unwrap();
            writer.start_file(V5_MANIFEST_ENTRY, opts).unwrap();
            writer
                .write_all(manifest_to_text(&manifest).as_bytes())
                .unwrap();
            writer.finish().unwrap();
        }
        assert_code(verify_v5_package(&raw, None), ERR_COMPRESSION_RATIO);
    }

    #[test]
    fn verify_rejects_layout_path_duplicate_and_encryption_mismatch() {
        let fx = build_fixture("layout");
        let (valid, _) = write_plain_embedded(&fx, "valid.rstar");
        let base_entries = read_plain_entries(&valid);
        let write_case = |name: &str, entries: &[(String, Vec<u8>)]| -> PathBuf {
            let path = fx.dir.join(name);
            write_plain_zip(&path, entries);
            path
        };
        // 路径穿越/绝对/反斜杠/盘符/控制字符
        for (name, bad) in [
            ("traversal.rstar", "../evil.txt"),
            ("absolute.rstar", "/evil.txt"),
            ("backslash.rstar", "photos\\evil.bin"),
            ("drive.rstar", "C:evil.txt"),
            ("control.rstar", "photos/\u{0007}evil.bin"),
        ] {
            let mut entries = base_entries.clone();
            entries.push((bad.to_string(), b"x".to_vec()));
            let path = write_case(name, &entries);
            assert_code(verify_v5_package(&path, None), "unsafe_path");
        }
        // 目录条目/未知条目
        for (name, bad) in [
            ("dir.rstar", "photos/"),
            ("dir2.rstar", "rules/"),
            ("unknown.rstar", "evil.txt"),
        ] {
            let mut entries = base_entries.clone();
            entries.push((bad.to_string(), Vec::new()));
            let path = write_case(name, &entries);
            assert_code(verify_v5_package(&path, None), "invalid_package_layout");
        }
        // 重复条目
        let mut dup = base_entries.clone();
        let placeholder = "zzzzzzzzzzzzzzzz";
        assert_eq!(placeholder.len(), V5_LEDGER_ENTRY.len());
        dup.push((placeholder.to_string(), b"x".to_vec()));
        let path = write_case("duplicate.rstar", &dup);
        let raw = fs::read(&path).unwrap();
        let replaced = replace_bytes(&raw, placeholder.as_bytes(), V5_LEDGER_ENTRY.as_bytes());
        assert_ne!(raw, replaced);
        fs::write(&path, replaced).unwrap();
        assert_code(verify_v5_package(&path, None), "duplicate_entry");
        // 缺条目
        let missing_ledger: Vec<(String, Vec<u8>)> = base_entries
            .iter()
            .filter(|(name, _)| name != V5_LEDGER_ENTRY)
            .cloned()
            .collect();
        let path = write_case("missing-ledger.rstar", &missing_ledger);
        assert_code(verify_v5_package(&path, None), "invalid_package_layout");
        let missing_manifest: Vec<(String, Vec<u8>)> = base_entries
            .iter()
            .filter(|(name, _)| name != V5_MANIFEST_ENTRY)
            .cloned()
            .collect();
        let path = write_case("missing-manifest.rstar", &missing_manifest);
        assert_code(verify_v5_package(&path, None), "invalid_package_layout");
        // 混合加密：manifest 明文但 ledger AES-256
        let mixed = fx.dir.join("mixed.rstar");
        {
            let file = File::create(&mixed).unwrap();
            let mut writer = ZipWriter::new(BufWriter::new(file));
            for (name, bytes) in &base_entries {
                if name == V5_LEDGER_ENTRY {
                    let opts = SimpleFileOptions::default()
                        .compression_method(CompressionMethod::Deflated)
                        .with_aes_encryption(AesMode::Aes256, PW);
                    writer.start_file(name.as_str(), opts).unwrap();
                } else {
                    let opts = SimpleFileOptions::default()
                        .compression_method(CompressionMethod::Deflated);
                    writer.start_file(name.as_str(), opts).unwrap();
                }
                writer.write_all(bytes).unwrap();
            }
            writer.finish().unwrap();
        }
        assert_code(verify_v5_package(&mixed, None), "encryption_mode_mismatch");
        // 有效包本身仍通过
        verify_v5_package(&valid, None).unwrap();
    }

    #[test]
    fn prefs_in_package_unknown_ignored_and_known_non_settings_rejected() {
        let fx = build_fixture("prefs");
        let (valid, _) = write_plain_embedded(&fx, "valid.rstar");
        let case = |name: &str, prefs_json: &[u8]| -> PathBuf {
            let path = fx.dir.join(name);
            rewrite_settings_bytes(&valid, &path, prefs_json);
            path
        };
        let unknown_only = br#"{"format":"rstar-settings-v1","version":1,"prefs":{"theme_mode":"light","future_unknown":"x"}}"#;
        let path = case("unknown.rstar", unknown_only);
        let (_, prefs) = read_v5_prefs(&path, None).unwrap();
        assert_eq!(prefs.len(), 1);
        assert_eq!(prefs.get("theme_mode").map(String::as_str), Some("light"));

        for (name, key) in [
            ("ledger-key.rstar", "current_book_id"),
            ("ledger-prefix.rstar", "auto_draft:1"),
            ("excluded-key.rstar", "alipan_token_bundle"),
            ("excluded-prefix.rstar", "auto_event:old-v1"),
            ("ack.rstar", "cloud_plain_upload_ack"),
        ] {
            let bytes = format!(
                "{{\"format\":\"rstar-settings-v1\",\"version\":1,\"prefs\":{{\"{key}\":\"v\"}}}}"
            );
            let path = case(name, bytes.as_bytes());
            assert_code(verify_v5_package(&path, None), "settings_invalid_category");
            assert_code(read_v5_prefs(&path, None), "settings_invalid_category");
        }

        let invalids: [(&str, &[u8]); 8] = [
            (
                "float.rstar",
                br#"{"format":"rstar-settings-v1","version":1.0,"prefs":{}}"#,
            ),
            (
                "dup-key.rstar",
                br#"{"format":"rstar-settings-v1","version":1,"prefs":{"theme_mode":"dark","theme_mode":"light"}}"#,
            ),
            (
                "unknown-top.rstar",
                br#"{"format":"rstar-settings-v1","version":1,"prefs":{},"extra":1}"#,
            ),
            (
                "wrong-format.rstar",
                br#"{"format":"rstar-settings-v2","version":1,"prefs":{}}"#,
            ),
            (
                "wrong-version.rstar",
                br#"{"format":"rstar-settings-v1","version":2,"prefs":{}}"#,
            ),
            (
                "non-string.rstar",
                br#"{"format":"rstar-settings-v1","version":1,"prefs":{"theme_mode":1}}"#,
            ),
            (
                "prefs-array.rstar",
                br#"{"format":"rstar-settings-v1","version":1,"prefs":[]}"#,
            ),
            ("not-object.rstar", br#"[]"#),
        ];
        for (name, bytes) in invalids {
            let path = case(name, bytes);
            assert_code(verify_v5_package(&path, None), "invalid_settings");
        }
        verify_v5_package(&valid, None).unwrap();
    }

    #[test]
    fn old_v4_package_still_roundtrips_and_v5_rejects_it() {
        let fx = build_fixture("legacy");
        let old = fx.dir.join("legacy-v4.rstar");
        let written = write_package(&fx.db, &fx.photos, &fx.rules, &old, None, CREATED_MS).unwrap();
        assert_eq!(written.manifest.version, 4);
        let verified = verify_package(&old, None).unwrap();
        assert_eq!(verified.version, 4);
        assert_code(verify_v5_package(&old, None), "invalid_package_layout");
        assert_code(
            extract_v5_database(&old, None, &fx.dir.join("legacy.db")),
            "invalid_package_layout",
        );
    }

    #[test]
    fn ledger_snapshot_rejects_leftover_configs_and_summary_mismatch() {
        let fx = build_fixture("snapshot");
        let (out, manifest) = write_plain_embedded(&fx, "plain.rstar");
        let out_db = fx.dir.join("extracted.db");
        extract_v5_database(&out, None, &out_db).unwrap();
        verify_v5_ledger_snapshot(&out_db, &manifest).unwrap();
        let conn = Connection::open(&out_db).unwrap();
        conn.execute(
            "INSERT INTO configs(key, value) VALUES ('theme_mode', 'dark')",
            [],
        )
        .unwrap();
        assert_code(
            verify_v5_ledger_snapshot(&out_db, &manifest),
            "invalid_manifest",
        );
        conn.execute("DELETE FROM configs WHERE key = 'theme_mode'", [])
            .unwrap();
        conn.execute(
            "INSERT INTO configs(key, value) VALUES ('alipan_token_bundle', 'x')",
            [],
        )
        .unwrap();
        assert_code(
            verify_v5_ledger_snapshot(&out_db, &manifest),
            "invalid_manifest",
        );
        conn.execute("DELETE FROM configs WHERE key = 'alipan_token_bundle'", [])
            .unwrap();
        conn.execute("UPDATE details SET deleted = 1 WHERE id = 104", [])
            .unwrap();
        assert_code(
            verify_v5_ledger_snapshot(&out_db, &manifest),
            "invalid_manifest",
        );
    }

    #[test]
    fn empty_rules_and_external_sync_plain_write_null_override_and_extract_nothing() {
        let fx = build_fixture("empty-rules");
        let out = fx.dir.join("empty-rules.rstar");
        let written = write_v5_package(
            &fx.db,
            &[],
            &RuleInput::empty(),
            &out,
            None,
            CREATED_MS,
            APP_VERSION,
            V5PhotosMode::ExternalSync,
        )
        .unwrap();
        let rules = written.manifest.rules.as_ref().unwrap();
        assert!(rules.override_file.is_none());
        assert!(rules.subscriptions.is_empty());
        assert_eq!(rules.total_bytes, 0);
        let text = manifest_to_text(&written.manifest);
        assert!(
            text.contains("\"rules\":{\"override\":null,\"subscriptions\":[],\"total_bytes\":0}"),
            "{text}"
        );
        let verified = verify_v5_package(&out, None).unwrap();
        assert_eq!(verified, written.manifest);
        let rules_dir = fx.dir.join("rules-out");
        extract_v5_rules(&out, None, &rules_dir).unwrap();
        assert_eq!(fs::read_dir(&rules_dir).unwrap().count(), 0);
        assert_eq!(manifest_to_text(&parse_v5_manifest(&text).unwrap()), text);
    }

    #[cfg(windows)]
    fn try_symlink_dir_b5(target: &Path, link: &Path) -> bool {
        std::os::windows::fs::symlink_dir(target, link).is_ok()
    }

    #[cfg(not(windows))]
    fn try_symlink_dir_b5(target: &Path, link: &Path) -> bool {
        std::os::unix::fs::symlink(target, link).is_ok()
    }

    #[test]
    fn extract_v5_photos_rejects_preplaced_target_nonreal_parent_and_symlink() {
        let fx = build_fixture("extract-hardening");
        let (pkg, manifest) = write_plain_embedded(&fx, "plain-extract.rstar");

        // out_dir 本身不是真实目录
        let root = fx.dir.join("extract-out-file");
        fs::write(&root, b"not-dir").unwrap();
        assert_code(
            extract_v5_photos_verified(&pkg, None, &root, &manifest),
            "unsafe_path",
        );
        assert_eq!(fs::read(&root).unwrap(), b"not-dir");
        fs::remove_file(&root).unwrap();

        // 父目录被普通文件占位
        let root = fx.dir.join("extract-out-parent");
        fs::create_dir(&root).unwrap();
        fs::write(root.join("book_1"), b"file-blocker").unwrap();
        assert_code(
            extract_v5_photos_verified(&pkg, None, &root, &manifest),
            "unsafe_path",
        );
        assert_eq!(fs::read(root.join("book_1")).unwrap(), b"file-blocker");
        assert!(!root.join("book_1/a.jpg").exists());

        // 目标已存在：拒绝且不覆盖既有字节
        let root = fx.dir.join("extract-out-existing");
        fs::create_dir_all(root.join("book_1")).unwrap();
        fs::write(root.join("book_1/a.jpg"), b"pre-existing").unwrap();
        assert_code(
            extract_v5_photos_verified(&pkg, None, &root, &manifest),
            "unsafe_path",
        );
        assert_eq!(
            fs::read(root.join("book_1/a.jpg")).unwrap(),
            b"pre-existing"
        );

        // 父目录为符号链接（OS 允许时）：拒绝且不写出目录外
        let root = fx.dir.join("extract-out-symlink");
        fs::create_dir(&root).unwrap();
        let outside = fx.dir.join("extract-outside");
        fs::create_dir(&outside).unwrap();
        let link = root.join("book_1");
        if try_symlink_dir_b5(&outside, &link) {
            assert_code(
                extract_v5_photos_verified(&pkg, None, &root, &manifest),
                "unsafe_path",
            );
            assert!(!outside.join("a.jpg").exists());
            let _ = fs::remove_dir(&link);
            let _ = fs::remove_file(&link);
        }
        let _ = fs::remove_dir_all(&fx.dir);
    }

    #[test]
    fn identity_fields_write_real_values_and_reject_empty_or_overlong() {
        let fx = build_fixture("identity");
        let (_, base_manifest) = write_plain_embedded(&fx, "plain-identity-base.rstar");
        let base = manifest_to_text(&base_manifest);
        reject_text(
            &mutated(&base, "\"device_name\":null", "\"device_name\":\"\""),
            "invalid_manifest",
        );
        reject_text(
            &mutated(&base, "\"install_id\":null", "\"install_id\":\"\""),
            "invalid_manifest",
        );
        let mut too_long_name = base_manifest.clone();
        too_long_name.device_name = Some("d".repeat(257));
        reject_manifest(&too_long_name, "invalid_manifest");
        let mut too_long_id = base_manifest.clone();
        too_long_id.install_id = Some("i".repeat(129));
        reject_manifest(&too_long_id, "invalid_manifest");

        let out = fx.dir.join("identity-real.rstar");
        let written = write_v5_package_with_identity(
            &fx.db,
            &fx.photos,
            &fx.rules,
            &out,
            None,
            CREATED_MS,
            APP_VERSION,
            V5PhotosMode::Embedded,
            Some("Xiaomi-13-Pro"),
            Some("a1b2"),
        )
        .unwrap();
        assert_eq!(
            written.manifest.device_name.as_deref(),
            Some("Xiaomi-13-Pro")
        );
        assert_eq!(written.manifest.install_id.as_deref(), Some("a1b2"));
        let text = manifest_to_text(&written.manifest);
        assert!(text.contains("\"device_name\":\"Xiaomi-13-Pro\""));
        assert!(text.contains("\"install_id\":\"a1b2\""));
        let verified = verify_v5_package(&out, None).unwrap();
        assert_eq!(verified, written.manifest);
        let extracted_db = fx.dir.join("identity-real.db");
        let extracted = extract_v5_database(&out, None, &extracted_db).unwrap();
        assert_eq!(extracted, written.manifest);

        let long_name = "d".repeat(257);
        let long_id = "i".repeat(129);
        for (bad_name, bad_id) in [
            (Some(""), None),
            (Some(long_name.as_str()), None),
            (None, Some("")),
            (None, Some(long_id.as_str())),
        ] {
            let bad_out = fx.dir.join(format!(
                "identity-bad-{}-{}.rstar",
                bad_name.map(str::len).unwrap_or(0),
                bad_id.map(str::len).unwrap_or(0)
            ));
            assert_code(
                write_v5_package_with_identity(
                    &fx.db,
                    &fx.photos,
                    &fx.rules,
                    &bad_out,
                    None,
                    CREATED_MS,
                    APP_VERSION,
                    V5PhotosMode::Embedded,
                    bad_name,
                    bad_id,
                ),
                "invalid_manifest",
            );
            assert!(!bad_out.exists());
        }
        let _ = fs::remove_dir_all(&fx.dir);
    }
}
