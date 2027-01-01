//! `configs` 三分类唯一状态机与设置域 `settings/prefs.json`（ADR-0112 §2）。
//!
//! - 分类只按 `lookup_config_domain` 的 Excluded → Settings → Ledger 顺序判定；
//!   未登记键只在写包侧兜底留 Ledger（仅记录内存诊断），绝不进入设置域。
//! - 设置域只含无账本实体引用的白名单键；写侧移出账本快照，读侧严格 JSON
//!   校验并按 upsert（只覆盖备份中存在的设置键，保留本机其余键）恢复。
//! - 旧 v1-v4 备份只做 Excluded 剔除，不改旧包布局。

use std::collections::{BTreeMap, BTreeSet};

use rusqlite::Connection;

use crate::photo_package::strict_json;
use crate::StorageError;

/// 配置键的传输/恢复分类。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum ConfigDomain {
    /// 设置域：写入 `settings/prefs.json`，恢复时 upsert。
    Settings,
    /// 账本域：留在 `ledger/db.sqlite`，随账本迁移。
    Ledger,
    /// 排除域：永不入包（含旧包写入），恢复时保留本机值。
    Excluded,
}

impl ConfigDomain {
    /// 稳定字符串标签（仅用于诊断/测试，不是 manifest 的 domains 字段）。
    pub fn as_str(self) -> &'static str {
        match self {
            ConfigDomain::Settings => "settings",
            ConfigDomain::Ledger => "ledger",
            ConfigDomain::Excluded => "excluded",
        }
    }
}

/// 设置域精确白名单（Settings，65 键）。
pub const SETTINGS_CONFIG_EXACT_KEYS: &[&str] = &[
    // 外观/语言
    "theme_mode",
    "dynamic_theme",
    "theme_seed_color",
    "amount_color_swap",
    "amount_font",
    "font_scale_mode",
    "font_scale",
    "app_language",
    "detail_list_style",
    "hide_system_bills",
    "home_nav_order",
    "home_bottom_nav",
    // 首页/账户
    "home_show_budget",
    "home_recent_days",
    "home_recent_limit",
    "home_card_order",
    "home_quick_entries",
    "home_quick_customized",
    "home_quick_migrated_v2",
    "hide_amount",
    "account_collapsed_kinds",
    // 记账/自动记账
    "create_default_kind",
    "create_reset_amount",
    "create_common_remarks",
    "create_common_category_count",
    "copy_save_time",
    "auto_bookkeeping",
    "auto_notify",
    "auto_mode",
    "auto_disabled_apps",
    // 提醒
    "daily_reminder_hour",
    "daily_reminder_minute",
    "remind_repay",
    "remind_expiry",
    "remind_repay_hour",
    "remind_repay_minute",
    "remind_expiry_hour",
    "remind_expiry_minute",
    "custom_reminders",
    // 备份偏好
    "auto_backup",
    "auto_backup_interval_hours",
    "auto_backup_keep",
    "backup_retention_mode",
    "backup_retention_days",
    "backup_wifi_only",
    "backup_quick_sync",
    "backup_domains",
    "alipan_auto",
    "alipan_keep",
    "alipan_upload_mode",
    "cloud_include_bundle",
    // 报表精确 14 键（禁止开放前缀）
    "ui_report_preset",
    "ui_report_views",
    "ui_report_period_mode",
    "ui_report_summary_visible",
    "ui_report_budget_visible",
    "ui_report_expense_visible",
    "ui_report_trend_visible",
    "ui_report_compare_visible",
    "ui_report_daily_visible",
    "ui_report_income_visible",
    "ui_report_trend_metric",
    "ui_report_trend_chart",
    "ui_report_trend_months",
    "ui_report_breakdown_view",
];

/// 账本域精确键（Ledger，留在库内；后三休眠键显式登记）。
pub const LEDGER_CONFIG_EXACT_KEYS: &[&str] = &[
    "current_book_id",
    "auto_book_id",
    "auto_default_account",
    "create_default_account",
    "migrated_default_account_per_book",
    "fx_recent_currency_ids",
    "mc_v11_upgrade_notice",
    "mc_single_currency_notice",
    "cycle_holiday_skipped_hint",
    "book_covers",
    "category_styles",
    "month_start_day",
    "home_show_quick_entry",
    "home_data_slots",
];

/// 账本域键前缀（Ledger；`auto_draft:` 与 Excluded 的 `auto_draft_` 以冒号/下划线区分）。
pub const LEDGER_CONFIG_PREFIXES: &[&str] = &[
    "saved_filters_",
    "search_history_",
    "create_default_account_",
    "book_icon_",
    "import_fp:",
    "report_month_note:",
    "auto_draft:",
];

/// 云会话凭据键（Excluded 精确表的子集；保留供旧快照/恢复测试引用）。
#[cfg_attr(not(test), allow(dead_code))]
pub(crate) const CLOUD_CREDENTIAL_KEYS: &[&str] = &[
    "alipan_token_bundle",
    "alipan_access_token",
    "alipan_refresh_token",
    "alipan_expires_ms",
    "alipan_needs_reauth",
    "alipan_drive_id",
    "alipan_folder_id",
    "alipan_client_id",
    "alipan_client_secret",
    "alipan_auth_state",
    "alipan_code_verifier",
];

/// 排除域精确键（Excluded；永不入包，恢复时保留本机值）。
pub const EXCLUDED_CONFIG_EXACT_KEYS: &[&str] = &[
    "alipan_token_bundle",
    "alipan_access_token",
    "alipan_refresh_token",
    "alipan_expires_ms",
    "alipan_needs_reauth",
    "alipan_drive_id",
    "alipan_folder_id",
    "alipan_client_id",
    "alipan_client_secret",
    "alipan_auth_state",
    "alipan_code_verifier",
    "network_enabled",
    "fx_enabled",
    "fx_consent_version",
    "fx_source_order",
    "fx_self_host_url",
    "holiday_online_enabled",
    "cloud_plain_upload_ack",
];

/// 排除域键前缀（Excluded；`auto_event:` 覆盖旧 v1 与 v2 事件键）。
pub const EXCLUDED_CONFIG_PREFIXES: &[&str] = &[
    "alipan_last_",
    "backup_last_",
    "backup_db_",
    "backup_device_",
    "backup_install_",
    "photo_sync_",
    "cloud_last_",
    "fx_last_",
    "holiday_",
    "auto_draft_",
    "ocr_draft_",
    "auto_event:",
    "auto_confirmed:",
    "auto_claim:",
    "auto_xchan:",
    "auto_rp:v1:",
];

/// 配置键唯一分类查找：仅登记键返回 `Some`。
///
/// 匹配顺序固定为 Excluded 精确/前缀优先，其次 Settings 精确集，再 Ledger
/// 精确/前缀；未登记键返回 `None`（写包兜底留 Ledger，读 prefs 忽略）。
pub fn lookup_config_domain(key: &str) -> Option<ConfigDomain> {
    if EXCLUDED_CONFIG_EXACT_KEYS.contains(&key)
        || EXCLUDED_CONFIG_PREFIXES
            .iter()
            .any(|prefix| key.starts_with(prefix))
    {
        return Some(ConfigDomain::Excluded);
    }
    if SETTINGS_CONFIG_EXACT_KEYS.contains(&key) {
        return Some(ConfigDomain::Settings);
    }
    if LEDGER_CONFIG_EXACT_KEYS.contains(&key)
        || LEDGER_CONFIG_PREFIXES
            .iter()
            .any(|prefix| key.starts_with(prefix))
    {
        return Some(ConfigDomain::Ledger);
    }
    None
}

/// 已登记键的分类结果；未登记键按写侧兜底口径归 Ledger，绝不进入 Settings。
///
/// 调用方应先用 [`lookup_config_domain`] 判断是否登记；需要诊断未登记键的
/// 写包路径使用 `ConfigWriteDiagnostics` 记录仅内存诊断。
pub fn classify_config_key(key: &str) -> ConfigDomain {
    match lookup_config_domain(key) {
        Some(domain) => domain,
        None => ConfigDomain::Ledger,
    }
}

/// 写包侧的仅内存分类诊断：未登记键只留在内存/测试，不写 manifest/日志/错误文案。
#[derive(Debug, Default, PartialEq, Eq)]
pub(crate) struct ConfigWriteDiagnostics {
    unknown_keys: BTreeSet<String>,
}

impl ConfigWriteDiagnostics {
    /// 写侧分类：未登记键兜底 Ledger 并记入内存诊断。
    pub(crate) fn classify(&mut self, key: &str) -> ConfigDomain {
        match lookup_config_domain(key) {
            Some(domain) => domain,
            None => {
                self.unknown_keys.insert(key.to_string());
                ConfigDomain::Ledger
            }
        }
    }

    /// 本次写包遇到的未登记键（按字典序；仅供内存/测试）。
    pub(crate) fn unknown_keys(&self) -> Vec<String> {
        self.unknown_keys.iter().cloned().collect()
    }
}

/// `settings/prefs.json` 的格式标识。
pub const PREFS_FORMAT: &str = "rstar-settings-v1";
/// `settings/prefs.json` 的版本号。
pub const PREFS_VERSION: i64 = 1;
/// `settings/prefs.json` 最大字节数（1 MiB）。
pub const MAX_PREFS_BYTES: u64 = 1 << 20;

fn settings_err(code: &str, detail: impl AsRef<str>) -> StorageError {
    StorageError::Invalid(format!("{code}: {}", detail.as_ref()))
}

fn invalid_settings(detail: impl AsRef<str>) -> StorageError {
    settings_err("invalid_settings", detail)
}

fn invalid_category() -> StorageError {
    settings_err(
        "settings_invalid_category",
        "settings/prefs.json 包含非 Settings 分类的已登记键",
    )
}

/// 把字符串按 JSON 规则转义并追加到 `out`（UTF-8 原样、控制字符转义）。
pub(crate) fn write_json_string(out: &mut String, value: &str) {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    out.push('"');
    for ch in value.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\u{08}' => out.push_str("\\b"),
            '\u{0c}' => out.push_str("\\f"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 || c == '\u{7f}' => {
                let code = c as u32;
                out.push_str("\\u00");
                out.push(HEX[((code >> 4) & 0x0f) as usize] as char);
                out.push(HEX[(code & 0x0f) as usize] as char);
            }
            c => out.push(c),
        }
    }
    out.push('"');
}

fn contains_float(value: &strict_json::Value) -> bool {
    match value {
        strict_json::Value::Float(_) => true,
        strict_json::Value::Arr(items) => items.iter().any(contains_float),
        strict_json::Value::Obj(fields) => fields.iter().any(|(_, v)| contains_float(v)),
        _ => false,
    }
}

fn object_field<'a>(
    fields: &'a [(String, strict_json::Value)],
    key: &str,
) -> Option<&'a strict_json::Value> {
    fields
        .iter()
        .find(|(name, _)| name == key)
        .map(|(_, value)| value)
}

/// 解析并校验 `settings/prefs.json` 文本。
///
/// 顶层只接受 `{format, version, prefs}` 严格三键；`prefs` 值为字符串；
/// 已登记 Ledger/Excluded 键整包拒绝 `settings_invalid_category`；未登记键忽略。
pub fn parse_settings_prefs(text: &str) -> Result<BTreeMap<String, String>, StorageError> {
    if text.len() as u64 > MAX_PREFS_BYTES {
        return Err(settings_err(
            "backup_settings_too_large",
            "settings/prefs.json 超过 1 MiB",
        ));
    }
    let value =
        strict_json::parse(text).ok_or_else(|| invalid_settings("设置文件不是严格 JSON"))?;
    if contains_float(&value) {
        return Err(invalid_settings("设置文件不允许浮点数值"));
    }
    let strict_json::Value::Obj(fields) = value else {
        return Err(invalid_settings("设置文件顶层必须是对象"));
    };
    if fields.len() != 3
        || !fields
            .iter()
            .all(|(k, _)| matches!(k.as_str(), "format" | "version" | "prefs"))
    {
        return Err(invalid_settings(
            "设置文件顶层键必须恰为 format/version/prefs",
        ));
    }
    let format =
        object_field(&fields, "format").ok_or_else(|| invalid_settings("设置文件缺 format"))?;
    let version =
        object_field(&fields, "version").ok_or_else(|| invalid_settings("设置文件缺 version"))?;
    let prefs =
        object_field(&fields, "prefs").ok_or_else(|| invalid_settings("设置文件缺 prefs"))?;
    let strict_json::Value::Str(format) = format else {
        return Err(invalid_settings("设置文件 format 类型非法"));
    };
    if format != PREFS_FORMAT {
        return Err(invalid_settings("设置文件 format 非法"));
    }
    let strict_json::Value::Int(version) = version else {
        return Err(invalid_settings("设置文件 version 类型非法"));
    };
    if *version != PREFS_VERSION {
        return Err(invalid_settings("设置文件 version 不受支持"));
    }
    let strict_json::Value::Obj(prefs_fields) = prefs else {
        return Err(invalid_settings("设置文件 prefs 必须是对象"));
    };
    let mut out = BTreeMap::new();
    for (key, value) in prefs_fields {
        let strict_json::Value::Str(text) = value else {
            return Err(invalid_settings("设置文件 prefs 的值必须是字符串"));
        };
        match lookup_config_domain(key) {
            None => {}
            Some(ConfigDomain::Settings) => {
                out.insert(key.clone(), text.clone());
            }
            Some(ConfigDomain::Ledger) | Some(ConfigDomain::Excluded) => {
                return Err(invalid_category());
            }
        }
    }
    Ok(out)
}

/// 按 UTF-8 解析 `settings/prefs.json` 字节；超限 `backup_settings_too_large`。
pub fn parse_settings_prefs_bytes(bytes: &[u8]) -> Result<BTreeMap<String, String>, StorageError> {
    if bytes.len() as u64 > MAX_PREFS_BYTES {
        return Err(settings_err(
            "backup_settings_too_large",
            "settings/prefs.json 超过 1 MiB",
        ));
    }
    let text = std::str::from_utf8(bytes).map_err(|_| invalid_settings("设置文件不是 UTF-8"))?;
    parse_settings_prefs(text)
}

/// 确定性序列化 `settings/prefs.json`：固定顶层键序，`prefs` 键按字典序。
///
/// 只写已登记 Settings 键；已登记 Ledger/Excluded 键返回 `settings_invalid_category`，
/// 未登记键忽略。结果超过 1 MiB 返回 `backup_settings_too_large`。
pub fn serialize_settings_prefs(prefs: &BTreeMap<String, String>) -> Result<Vec<u8>, StorageError> {
    let mut out = String::new();
    out.push_str("{\"format\":");
    write_json_string(&mut out, PREFS_FORMAT);
    out.push_str(",\"version\":");
    out.push_str(&PREFS_VERSION.to_string());
    out.push_str(",\"prefs\":{");
    let mut first = true;
    for (key, value) in prefs {
        match lookup_config_domain(key) {
            None => continue,
            Some(ConfigDomain::Settings) => {}
            Some(ConfigDomain::Ledger) | Some(ConfigDomain::Excluded) => {
                return Err(invalid_category());
            }
        }
        if !first {
            out.push(',');
        }
        first = false;
        write_json_string(&mut out, key);
        out.push(':');
        write_json_string(&mut out, value);
    }
    out.push_str("}}");
    if out.len() as u64 > MAX_PREFS_BYTES {
        return Err(settings_err(
            "backup_settings_too_large",
            "settings/prefs.json 超过 1 MiB",
        ));
    }
    Ok(out.into_bytes())
}

/// 从连接读取全部已登记 Settings 键值（按字典序）。
pub fn capture_settings_prefs(conn: &Connection) -> Result<BTreeMap<String, String>, StorageError> {
    let mut stmt = conn.prepare("SELECT key, value FROM configs ORDER BY key")?;
    let rows = stmt.query_map([], |row| {
        Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
    })?;
    let mut out = BTreeMap::new();
    for row in rows {
        let (key, value) = row?;
        if lookup_config_domain(&key) == Some(ConfigDomain::Settings) {
            out.insert(key, value);
        }
    }
    Ok(out)
}

/// 在当前（可能已开启的）事务内 upsert 设置键。
///
/// 只覆盖传入的已登记 Settings 键值；本机其它设置键、Ledger/Excluded 与未知键
/// 原样保留。未登记键忽略；已登记 Ledger/Excluded 键返回 `settings_invalid_category`。
pub fn upsert_settings_on(
    conn: &Connection,
    prefs: &BTreeMap<String, String>,
) -> Result<(), StorageError> {
    for (key, value) in prefs {
        match lookup_config_domain(key) {
            Some(ConfigDomain::Settings) => {
                conn.execute(
                    "INSERT INTO configs(key, value) VALUES (?1, ?2)
                     ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                    rusqlite::params![key, value],
                )?;
            }
            Some(ConfigDomain::Ledger) | Some(ConfigDomain::Excluded) => {
                return Err(invalid_category());
            }
            None => {}
        }
    }
    Ok(())
}

/// 单 SQLite 事务 upsert 设置键（ADR-0112 §2/§3；失败整事务回滚）。
pub fn apply_settings_upsert(
    conn: &Connection,
    prefs: &BTreeMap<String, String>,
) -> Result<(), StorageError> {
    let tx = conn.unchecked_transaction()?;
    upsert_settings_on(conn, prefs)?;
    tx.commit()?;
    Ok(())
}

/// v5 写包快照的配置处理：捕获 Settings 以写入 `settings/prefs.json`，并物理删除
/// 快照中的 Excluded 与 Settings；Ledger 与未登记键留库（未登记键仅内存诊断）。
pub(crate) fn capture_and_strip_v5_configs(
    conn: &Connection,
) -> Result<(BTreeMap<String, String>, ConfigWriteDiagnostics), StorageError> {
    let tx = conn.unchecked_transaction()?;
    let rows: Vec<(String, String)> = {
        let mut stmt = conn.prepare("SELECT key, value FROM configs ORDER BY key")?;
        let mapped = stmt.query_map([], |row| {
            Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
        })?;
        let mut collected = Vec::new();
        for row in mapped {
            collected.push(row?);
        }
        collected
    };
    let mut settings = BTreeMap::new();
    let mut diagnostics = ConfigWriteDiagnostics::default();
    let mut delete_keys = Vec::new();
    for (key, value) in rows {
        match diagnostics.classify(&key) {
            ConfigDomain::Settings => {
                settings.insert(key.clone(), value);
                delete_keys.push(key);
            }
            ConfigDomain::Excluded => delete_keys.push(key),
            ConfigDomain::Ledger => {}
        }
    }
    for key in &delete_keys {
        conn.execute("DELETE FROM configs WHERE key = ?1", [key])?;
    }
    let remaining: Vec<String> = {
        let mut stmt = conn.prepare("SELECT key FROM configs ORDER BY key")?;
        let mapped = stmt.query_map([], |row| row.get::<_, String>(0))?;
        let mut collected = Vec::new();
        for row in mapped {
            collected.push(row?);
        }
        collected
    };
    for key in remaining {
        match lookup_config_domain(&key) {
            Some(ConfigDomain::Settings) | Some(ConfigDomain::Excluded) => {
                return Err(StorageError::Invalid(
                    "配置分类清理失败：账本快照仍有非账本配置残留".into(),
                ));
            }
            _ => {}
        }
    }
    tx.commit()?;
    Ok((settings, diagnostics))
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used, clippy::expect_used)]

    use super::*;
    use crate::repo::ConfigRepo;
    use crate::testutil::seeded_conn;
    use crate::StorageError;
    use std::path::{Path, PathBuf};

    fn assert_code<T: std::fmt::Debug>(result: Result<T, StorageError>, code: &str) {
        match result {
            Err(StorageError::Invalid(message)) => {
                assert!(
                    message.starts_with(code),
                    "expected code {code}, got: {message}"
                );
            }
            other => panic!("expected error {code}, got: {other:?}"),
        }
    }

    #[test]
    fn settings_whitelist_is_exact_with_14_ui_report_keys_and_custom_reminders() {
        assert_eq!(SETTINGS_CONFIG_EXACT_KEYS.len(), 65);
        let unique: BTreeSet<&str> = SETTINGS_CONFIG_EXACT_KEYS.iter().copied().collect();
        assert_eq!(unique.len(), SETTINGS_CONFIG_EXACT_KEYS.len());
        for key in SETTINGS_CONFIG_EXACT_KEYS {
            assert_eq!(
                lookup_config_domain(key),
                Some(ConfigDomain::Settings),
                "{key}"
            );
            assert_eq!(classify_config_key(key), ConfigDomain::Settings);
        }
        let report_keys: Vec<&str> = SETTINGS_CONFIG_EXACT_KEYS
            .iter()
            .copied()
            .filter(|key| key.starts_with("ui_report_"))
            .collect();
        assert_eq!(
            report_keys,
            vec![
                "ui_report_preset",
                "ui_report_views",
                "ui_report_period_mode",
                "ui_report_summary_visible",
                "ui_report_budget_visible",
                "ui_report_expense_visible",
                "ui_report_trend_visible",
                "ui_report_compare_visible",
                "ui_report_daily_visible",
                "ui_report_income_visible",
                "ui_report_trend_metric",
                "ui_report_trend_chart",
                "ui_report_trend_months",
                "ui_report_breakdown_view",
            ],
            "ui_report_* 只允许精确 14 键"
        );
        assert!(SETTINGS_CONFIG_EXACT_KEYS.contains(&"custom_reminders"));
        for unknown in [
            "ui_report_future",
            "ui_report_",
            "ui_report_preset_extra",
            "amount_font_future",
            "month_start",
            "future_setting_key",
        ] {
            assert_eq!(lookup_config_domain(unknown), None, "{unknown}");
            assert_eq!(classify_config_key(unknown), ConfigDomain::Ledger);
        }
    }

    #[test]
    fn ledger_lists_include_three_dormant_keys_and_prefix_boundaries() {
        assert_eq!(
            LEDGER_CONFIG_EXACT_KEYS,
            &[
                "current_book_id",
                "auto_book_id",
                "auto_default_account",
                "create_default_account",
                "migrated_default_account_per_book",
                "fx_recent_currency_ids",
                "mc_v11_upgrade_notice",
                "mc_single_currency_notice",
                "cycle_holiday_skipped_hint",
                "book_covers",
                "category_styles",
                "month_start_day",
                "home_show_quick_entry",
                "home_data_slots",
            ]
        );
        assert_eq!(
            LEDGER_CONFIG_PREFIXES,
            &[
                "saved_filters_",
                "search_history_",
                "create_default_account_",
                "book_icon_",
                "import_fp:",
                "report_month_note:",
                "auto_draft:",
            ]
        );
        for key in LEDGER_CONFIG_EXACT_KEYS {
            assert_eq!(
                lookup_config_domain(key),
                Some(ConfigDomain::Ledger),
                "{key}"
            );
            assert_eq!(classify_config_key(key), ConfigDomain::Ledger);
        }
        for key in [
            "month_start_day",
            "home_show_quick_entry",
            "home_data_slots",
        ] {
            assert!(
                LEDGER_CONFIG_EXACT_KEYS.contains(&key),
                "三休眠键显式登记：{key}"
            );
        }
        for prefix in LEDGER_CONFIG_PREFIXES {
            let sample = format!("{prefix}sample");
            assert_eq!(
                lookup_config_domain(&sample),
                Some(ConfigDomain::Ledger),
                "Ledger 前缀样本：{sample}"
            );
        }
        assert_eq!(
            lookup_config_domain("import_fp:1:abcdef"),
            Some(ConfigDomain::Ledger)
        );
        assert_eq!(
            lookup_config_domain("create_default_account_7"),
            Some(ConfigDomain::Ledger)
        );
        assert_eq!(
            lookup_config_domain("book_icon_3"),
            Some(ConfigDomain::Ledger)
        );
        assert_eq!(
            lookup_config_domain("report_month_note:2026-01"),
            Some(ConfigDomain::Ledger)
        );
    }

    #[test]
    fn auto_draft_boundary_and_excluded_runtime_prefixes() {
        assert_eq!("auto_draft:".len(), 11);
        for key in [
            "auto_draft:",
            "auto_draft:1",
            "auto_draft:book_7:12",
            "auto_draft:with_underscore",
        ] {
            assert_eq!(
                lookup_config_domain(key),
                Some(ConfigDomain::Ledger),
                "auto_draft: 边界属于 Ledger：{key}"
            );
        }
        for key in [
            "auto_draft_row:1",
            "auto_draft_book_deleted1",
            "auto_draft_expense",
            "auto_draft_extra",
        ] {
            assert_eq!(
                lookup_config_domain(key),
                Some(ConfigDomain::Excluded),
                "auto_draft_* 属于 Excluded：{key}"
            );
        }
        assert_eq!(
            EXCLUDED_CONFIG_EXACT_KEYS,
            &[
                "alipan_token_bundle",
                "alipan_access_token",
                "alipan_refresh_token",
                "alipan_expires_ms",
                "alipan_needs_reauth",
                "alipan_drive_id",
                "alipan_folder_id",
                "alipan_client_id",
                "alipan_client_secret",
                "alipan_auth_state",
                "alipan_code_verifier",
                "network_enabled",
                "fx_enabled",
                "fx_consent_version",
                "fx_source_order",
                "fx_self_host_url",
                "holiday_online_enabled",
                "cloud_plain_upload_ack",
            ]
        );
        assert_eq!(
            EXCLUDED_CONFIG_PREFIXES,
            &[
                "alipan_last_",
                "backup_last_",
                "backup_db_",
                "backup_device_",
                "backup_install_",
                "photo_sync_",
                "cloud_last_",
                "fx_last_",
                "holiday_",
                "auto_draft_",
                "ocr_draft_",
                "auto_event:",
                "auto_confirmed:",
                "auto_claim:",
                "auto_xchan:",
                "auto_rp:v1:",
            ]
        );
        for key in EXCLUDED_CONFIG_EXACT_KEYS {
            assert_eq!(
                lookup_config_domain(key),
                Some(ConfigDomain::Excluded),
                "{key}"
            );
            assert!(is_excluded_for_test(key));
        }
        for key in CLOUD_CREDENTIAL_KEYS {
            assert!(EXCLUDED_CONFIG_EXACT_KEYS.contains(key), "{key}");
        }
        for (prefix, sample) in [
            ("auto_event:", "auto_event:old-v1-event"),
            ("auto_event:", "auto_event:v2:event-123"),
            ("auto_confirmed:", "auto_confirmed:123"),
            ("auto_claim:", "auto_claim:123"),
            ("auto_xchan:", "auto_xchan:package"),
            ("auto_rp:v1:", "auto_rp:v1:abc"),
            ("ocr_draft_", "ocr_draft_currency:0"),
            ("ocr_draft_", "ocr_draft_book:1"),
            ("backup_db_", "backup_db_dirty_seq"),
            ("photo_sync_", "photo_sync_last_ms"),
        ] {
            assert!(EXCLUDED_CONFIG_PREFIXES.contains(&prefix));
            assert_eq!(
                lookup_config_domain(sample),
                Some(ConfigDomain::Excluded),
                "运行态前缀样本：{sample}"
            );
        }
        // 明确不排除的偏好/账本键。
        assert_eq!(
            lookup_config_domain("alipan_auto"),
            Some(ConfigDomain::Settings)
        );
        assert_eq!(
            lookup_config_domain("alipan_keep"),
            Some(ConfigDomain::Settings)
        );
        assert_eq!(
            lookup_config_domain("alipan_upload_mode"),
            Some(ConfigDomain::Settings)
        );
        assert_eq!(
            lookup_config_domain("cloud_include_bundle"),
            Some(ConfigDomain::Settings)
        );
        assert_eq!(
            lookup_config_domain("backup_wifi_only"),
            Some(ConfigDomain::Settings)
        );
        assert_eq!(
            lookup_config_domain("fx_recent_currency_ids"),
            Some(ConfigDomain::Ledger)
        );
        assert!(!is_excluded_for_test("fx_recent_currency_ids"));
        assert!(!is_excluded_for_test("alipan_auto"));
        // 跨前缀合成样本：每个 Excluded 前缀都命中 Excluded。
        for prefix in EXCLUDED_CONFIG_PREFIXES {
            let sample = format!("{prefix}runtime-sample");
            assert_eq!(
                lookup_config_domain(&sample),
                Some(ConfigDomain::Excluded),
                "Excluded 前缀样本：{sample}"
            );
        }
    }

    fn is_excluded_for_test(key: &str) -> bool {
        lookup_config_domain(key) == Some(ConfigDomain::Excluded)
    }

    #[test]
    fn write_diagnostics_record_unknown_keys_without_changing_ledger_fallback() {
        let mut diagnostics = ConfigWriteDiagnostics::default();
        assert_eq!(diagnostics.classify("theme_mode"), ConfigDomain::Settings);
        assert_eq!(
            diagnostics.classify("current_book_id"),
            ConfigDomain::Ledger
        );
        assert_eq!(
            diagnostics.classify("auto_event:v2:1"),
            ConfigDomain::Excluded
        );
        assert_eq!(
            diagnostics.classify("future_unknown_key"),
            ConfigDomain::Ledger
        );
        assert_eq!(
            diagnostics.unknown_keys(),
            vec!["future_unknown_key".to_string()]
        );
    }

    #[test]
    fn prefs_roundtrip_is_deterministic_sorted_and_escaped() {
        let mut prefs = BTreeMap::new();
        prefs.insert("ui_report_preset".to_string(), "trend".to_string());
        prefs.insert(
            "custom_reminders".to_string(),
            "[{\"note\":\"a\\\"b\\n\\t\\u001f中文\"}]".to_string(),
        );
        prefs.insert("theme_mode".to_string(), "dark".to_string());
        let bytes = serialize_settings_prefs(&prefs).unwrap();
        let text = String::from_utf8(bytes.clone()).unwrap();
        assert!(text.starts_with(
            "{\"format\":\"rstar-settings-v1\",\"version\":1,\"prefs\":{\"custom_reminders\":"
        ));
        let custom_pos = text.find("\"custom_reminders\"").unwrap();
        let theme_pos = text.find("\"theme_mode\"").unwrap();
        let report_pos = text.find("\"ui_report_preset\"").unwrap();
        assert!(
            custom_pos < theme_pos && theme_pos < report_pos,
            "prefs 键须字典序"
        );
        assert!(!text.contains('\u{1f}'), "控制字符须转义");
        assert!(!text.contains('\n'), "换行须转义");
        let parsed = parse_settings_prefs_bytes(&bytes).unwrap();
        assert_eq!(parsed, prefs);
        let mut reversed = BTreeMap::new();
        for (k, v) in prefs.iter().rev() {
            reversed.insert(k.clone(), v.clone());
        }
        assert_eq!(serialize_settings_prefs(&reversed).unwrap(), bytes);
    }

    #[test]
    fn prefs_parser_rejects_unknown_top_level_duplicate_type_version_and_float() {
        let valid =
            "{\"format\":\"rstar-settings-v1\",\"version\":1,\"prefs\":{\"theme_mode\":\"dark\"}}";
        assert!(parse_settings_prefs(valid).is_ok());
        let cases = [
            "{\"format\":\"rstar-settings-v1\",\"version\":1,\"prefs\":{},\"extra\":1}",
            "{\"format\":\"rstar-settings-v1\",\"version\":1}",
            "{\"format\":\"rstar-settings-v2\",\"version\":1,\"prefs\":{}}",
            "{\"format\":\"rstar-settings-v1\",\"version\":2,\"prefs\":{}}",
            "{\"format\":\"rstar-settings-v1\",\"version\":1.0,\"prefs\":{}}",
            "{\"format\":\"rstar-settings-v1\",\"version\":1,\"prefs\":{},\"prefs\":{}}",
            "{\"format\":\"rstar-settings-v1\",\"version\":1,\"prefs\":{\"theme_mode\":1}}",
            "{\"format\":\"rstar-settings-v1\",\"version\":1,\"prefs\":{\"theme_mode\":1.5}}",
            "{\"format\":\"rstar-settings-v1\",\"version\":1,\"prefs\":[]}",
            "{\"format\":\"rstar-settings-v1\",\"version\":1,\"prefs\":{\"theme_mode\":\"dark\"}} trailing",
            "",
        ];
        for raw in cases {
            assert_code(parse_settings_prefs(raw), "invalid_settings");
        }
        // 深度 >64 嵌套仍由 strict_json 拒绝（prefs 值类型错误先由外层拒绝）。
        let nested = format!(
            "{{\"format\":\"rstar-settings-v1\",\"version\":1,\"prefs\":{{\"future\":{}}}}}",
            "[".repeat(70) + &"]".repeat(70)
        );
        assert_code(parse_settings_prefs(&nested), "invalid_settings");
        assert_code(parse_settings_prefs_bytes(b"\xff\xfe"), "invalid_settings");
    }

    #[test]
    fn prefs_parser_rejects_known_ledger_and_excluded_but_ignores_unknown() {
        for (key, code) in [
            ("current_book_id", "settings_invalid_category"),
            ("saved_filters_1", "settings_invalid_category"),
            ("auto_draft:1", "settings_invalid_category"),
            ("alipan_token_bundle", "settings_invalid_category"),
            ("auto_event:old-v1", "settings_invalid_category"),
            ("cloud_plain_upload_ack", "settings_invalid_category"),
            ("auto_draft_row:1", "settings_invalid_category"),
        ] {
            let raw = format!(
                "{{\"format\":\"rstar-settings-v1\",\"version\":1,\"prefs\":{{\"{key}\":\"x\"}}}}"
            );
            assert_code(parse_settings_prefs(&raw), code);
        }
        let raw = "{\"format\":\"rstar-settings-v1\",\"version\":1,\"prefs\":{\
            \"future_setting\":\"ignored\",\"ui_report_preset\":\"trend\",\"unknown_n\":\"x\"}}";
        let parsed = parse_settings_prefs(raw).unwrap();
        assert_eq!(parsed.len(), 1);
        assert_eq!(
            parsed.get("ui_report_preset").map(String::as_str),
            Some("trend")
        );
        assert!(!parsed.contains_key("future_setting"));
        // 写侧序列化也只写已登记 Settings；已知 Ledger/Excluded 键拒绝。
        let mut map = BTreeMap::new();
        map.insert("future_setting".to_string(), "x".to_string());
        map.insert("ui_report_preset".to_string(), "trend".to_string());
        let bytes = serialize_settings_prefs(&map).unwrap();
        let text = String::from_utf8(bytes).unwrap();
        assert!(!text.contains("future_setting"));
        assert!(text.contains("ui_report_preset"));
        let mut bad = BTreeMap::new();
        bad.insert("network_enabled".to_string(), "1".to_string());
        assert_code(serialize_settings_prefs(&bad), "settings_invalid_category");
        // 1 MiB 限额。
        let mut huge = BTreeMap::new();
        huge.insert(
            "theme_mode".to_string(),
            "x".repeat((MAX_PREFS_BYTES as usize) + 1),
        );
        assert_code(serialize_settings_prefs(&huge), "backup_settings_too_large");
        let mut big_bytes =
            b"{\"format\":\"rstar-settings-v1\",\"version\":1,\"prefs\":{}}".to_vec();
        big_bytes.resize((MAX_PREFS_BYTES as usize) + 1, b' ');
        assert_code(
            parse_settings_prefs_bytes(&big_bytes),
            "backup_settings_too_large",
        );
    }

    #[test]
    fn settings_capture_upsert_preserves_local_keys_and_rolls_back_on_error() {
        let conn = seeded_conn();
        let repo = ConfigRepo::new(&conn);
        for (key, value) in [
            ("theme_mode", "dark"),
            ("custom_reminders", "local-reminders"),
            ("app_language", "zh"),
            ("current_book_id", "1"),
            ("auto_draft:1", "draft"),
            ("future_unknown", "keep"),
            ("alipan_token_bundle", "LOCAL_TOKEN"),
            ("auto_event:old-v1", "local-event"),
        ] {
            repo.set(key, value).unwrap();
        }
        let captured = capture_settings_prefs(&conn).unwrap();
        assert_eq!(
            captured.keys().map(String::as_str).collect::<Vec<_>>(),
            vec!["app_language", "custom_reminders", "theme_mode"]
        );
        let mut incoming = BTreeMap::new();
        incoming.insert("theme_mode".to_string(), "light".to_string());
        incoming.insert("ui_report_preset".to_string(), "trend".to_string());
        incoming.insert("future_unknown".to_string(), "ignored".to_string());
        let before = conn
            .query_row(
                "SELECT value FROM configs WHERE key = 'future_unknown'",
                [],
                |r| r.get::<_, String>(0),
            )
            .unwrap();
        apply_settings_upsert(&conn, &incoming).unwrap();
        assert_eq!(repo.get("theme_mode").unwrap().as_deref(), Some("light"));
        assert_eq!(
            repo.get("custom_reminders").unwrap().as_deref(),
            Some("local-reminders"),
            "备份缺失的 Settings 键保留本机值"
        );
        assert_eq!(repo.get("app_language").unwrap().as_deref(), Some("zh"));
        assert_eq!(
            repo.get("ui_report_preset").unwrap().as_deref(),
            Some("trend")
        );
        assert_eq!(repo.get("current_book_id").unwrap().as_deref(), Some("1"));
        assert_eq!(repo.get("auto_draft:1").unwrap().as_deref(), Some("draft"));
        assert_eq!(
            repo.get("future_unknown").unwrap().as_deref(),
            Some(before.as_str())
        );
        assert_eq!(
            repo.get("alipan_token_bundle").unwrap().as_deref(),
            Some("LOCAL_TOKEN")
        );
        assert_eq!(
            repo.get("auto_event:old-v1").unwrap().as_deref(),
            Some("local-event")
        );

        // app_language（Settings）按字典序在 saved_filters_1（Ledger）之前，
        // upsert 中途报错必须回滚已写设置。
        let mut failing = BTreeMap::new();
        failing.insert("app_language".to_string(), "en".to_string());
        failing.insert("saved_filters_1".to_string(), "x".to_string());
        assert_code(
            apply_settings_upsert(&conn, &failing),
            "settings_invalid_category",
        );
        assert_eq!(repo.get("app_language").unwrap().as_deref(), Some("zh"));

        // v5 快照配置切分：Settings 捕获并移出，Excluded 物理删除，Ledger/未知留库。
        let (settings, diagnostics) = capture_and_strip_v5_configs(&conn).unwrap();
        assert_eq!(
            settings.get("theme_mode").map(String::as_str),
            Some("light")
        );
        assert!(settings.contains_key("custom_reminders"));
        assert!(settings.contains_key("app_language"));
        assert!(settings.contains_key("ui_report_preset"));
        assert_eq!(
            diagnostics.unknown_keys(),
            vec!["future_unknown".to_string()]
        );
        for key in [
            "theme_mode",
            "custom_reminders",
            "app_language",
            "ui_report_preset",
            "alipan_token_bundle",
            "auto_event:old-v1",
        ] {
            assert_eq!(repo.get(key).unwrap(), None, "应已从快照移出/删除：{key}");
        }
        for (key, value) in [
            ("current_book_id", "1"),
            ("auto_draft:1", "draft"),
            ("future_unknown", before.as_str()),
        ] {
            assert_eq!(
                repo.get(key).unwrap().as_deref(),
                Some(value),
                "Ledger/未知键应留在账本快照：{key}"
            );
        }
    }

    // -----------------------------------------------------------------------
    // 扫描门禁：config API 实参 / 配置常量 / format! 模板（追踪被插值常量）
    // + config_domain 表；动态调用由运行时兜底与跨前缀合成样本覆盖。
    // -----------------------------------------------------------------------

    type ConstTable = BTreeMap<String, BTreeSet<String>>;
    type HelperBodies = BTreeMap<String, Vec<String>>;

    const CONFIG_METHODS: [&str; 6] = ["get", "set", "get_i64", "set_i64", "delete", "list_prefix"];

    #[derive(Debug, Clone, PartialEq, Eq)]
    enum ResolvedKey {
        Literal(String),
        Prefix(String),
        Dynamic,
    }

    fn collect_rs_files(dir: &Path, out: &mut Vec<PathBuf>) {
        let Ok(entries) = std::fs::read_dir(dir) else {
            return;
        };
        for entry in entries.flatten() {
            let path = entry.path();
            if path.is_dir() {
                let name = path.file_name().and_then(|n| n.to_str()).unwrap_or("");
                if name == "target" || name == "tests" {
                    continue;
                }
                collect_rs_files(&path, out);
            } else if path.extension().and_then(|e| e.to_str()) == Some("rs") {
                let name = path.file_name().and_then(|n| n.to_str()).unwrap_or("");
                if name.contains("test") || name == "frb_generated.rs" {
                    continue;
                }
                out.push(path);
            }
        }
    }

    /// 去掉生产源码中的内联测试模块/`#[cfg(test)]` 项与注释，保留字符串字面量。
    fn production_source(text: &str) -> String {
        let lines: Vec<&str> = text.lines().collect();
        // 顶部/尾部的 `#[cfg(test)] mod tests { ... }` 直接截断到文件尾。
        let mut cut_at = lines.len();
        for (idx, line) in lines.iter().enumerate() {
            if line.trim() != "#[cfg(test)]" {
                continue;
            }
            let mut next = idx + 1;
            while next < lines.len() && lines[next].trim().is_empty() {
                next += 1;
            }
            if next < lines.len() {
                let item = lines[next].trim_start();
                if item.starts_with("mod tests")
                    || item.starts_with("pub mod tests")
                    || item.starts_with("pub(crate) mod tests")
                {
                    cut_at = idx;
                    break;
                }
            }
        }
        let mut kept: Vec<String> = Vec::new();
        let mut idx = 0usize;
        while idx < cut_at {
            let line = lines[idx];
            if line.trim() == "#[cfg(test)]" {
                idx += 1;
                // 跳过紧随其后的 cfg(test) 项（use/mod/fn/块/thread_local!）。
                let mut brace_depth = 0i32;
                let mut seen_brace = false;
                let mut in_string = false;
                let mut escaped = false;
                let mut finished = false;
                while idx < cut_at && !finished {
                    let current = lines[idx];
                    let chars: Vec<char> = current.chars().collect();
                    let mut ci = 0usize;
                    while ci < chars.len() {
                        let ch = chars[ci];
                        if in_string {
                            if escaped {
                                escaped = false;
                            } else if ch == '\\' {
                                escaped = true;
                            } else if ch == '"' {
                                in_string = false;
                            }
                            ci += 1;
                            continue;
                        }
                        match ch {
                            '"' => in_string = true,
                            '\'' => {
                                // 字符字面量（'{' / '}' 等）不参与括号计数；生命周期跳过。
                                if ci + 1 < chars.len() && chars[ci + 1] == '\\' {
                                    ci += 2;
                                    while ci < chars.len() && chars[ci] != '\'' {
                                        ci += 1;
                                    }
                                } else if ci + 2 < chars.len() && chars[ci + 2] == '\'' {
                                    ci += 2;
                                }
                            }
                            '{' => {
                                brace_depth += 1;
                                seen_brace = true;
                            }
                            '}' => {
                                brace_depth -= 1;
                                if seen_brace && brace_depth == 0 {
                                    finished = true;
                                }
                            }
                            ';' if brace_depth == 0 && !seen_brace => {
                                finished = true;
                            }
                            _ => {}
                        }
                        ci += 1;
                    }
                    idx += 1;
                }
                continue;
            }
            kept.push(strip_line_comment(line));
            idx += 1;
        }
        // 统一折叠为非 ASCII 字节，使后续扫描器可安全混用字节/字符下标；
        // 配置键均为 ASCII，非 ASCII 文案不参与键判定。
        kept.join("\n")
            .chars()
            .map(|c| if c.is_ascii() { c } else { '?' })
            .collect()
    }

    fn strip_line_comment(line: &str) -> String {
        let chars: Vec<char> = line.chars().collect();
        let mut out = String::new();
        let mut in_string = false;
        let mut escaped = false;
        let mut ci = 0usize;
        while ci < chars.len() {
            let ch = chars[ci];
            if in_string {
                out.push(ch);
                if escaped {
                    escaped = false;
                } else if ch == '\\' {
                    escaped = true;
                } else if ch == '"' {
                    in_string = false;
                }
                ci += 1;
                continue;
            }
            if ch == '"' {
                in_string = true;
                out.push(ch);
                ci += 1;
                continue;
            }
            if ch == '/' && ci + 1 < chars.len() && chars[ci + 1] == '/' {
                break;
            }
            out.push(ch);
            ci += 1;
        }
        out
    }

    fn collect_consts(files: &[(String, String)]) -> ConstTable {
        let mut table: ConstTable = BTreeMap::new();
        for (_, source) in files {
            for line in source.lines() {
                let line = line.trim();
                let Some(const_pos) = line.find("const ") else {
                    continue;
                };
                let after = &line[const_pos + "const ".len()..];
                let Some(colon) = after.find(':') else {
                    continue;
                };
                let name = after[..colon].trim();
                if name.is_empty() || !name.chars().all(|c| c.is_ascii_alphanumeric() || c == '_') {
                    continue;
                }
                let rest = after[colon + 1..].trim_start();
                let Some(rest) = rest.strip_prefix("&str") else {
                    continue;
                };
                let Some(rest) = rest.trim_start().strip_prefix('=') else {
                    continue;
                };
                let rest = rest.trim_start();
                if let Some((value, _)) = parse_string_literal_at(rest, 0) {
                    table.entry(name.to_string()).or_default().insert(value);
                }
            }
        }
        table
    }

    fn parse_string_literal_at(text: &str, start: usize) -> Option<(String, usize)> {
        let chars: Vec<char> = text.chars().collect();
        if start >= chars.len() || chars[start] != '"' {
            return None;
        }
        let mut out = String::new();
        let mut i = start + 1;
        while i < chars.len() {
            let ch = chars[i];
            if ch == '"' {
                return Some((out, i + 1));
            }
            if ch == '\\' {
                i += 1;
                if i >= chars.len() {
                    return None;
                }
                match chars[i] {
                    '"' => out.push('"'),
                    '\\' => out.push('\\'),
                    'n' => out.push('\n'),
                    'r' => out.push('\r'),
                    't' => out.push('\t'),
                    '0' => out.push('\0'),
                    other => out.push(other),
                }
                i += 1;
                continue;
            }
            out.push(ch);
            i += 1;
        }
        None
    }

    fn find_matching(text: &str, open_idx: usize, open: char, close: char) -> Option<usize> {
        let chars: Vec<char> = text.chars().collect();
        if open_idx >= chars.len() || chars[open_idx] != open {
            return None;
        }
        let mut depth = 0i32;
        let mut in_string = false;
        let mut escaped = false;
        let mut i = open_idx;
        while i < chars.len() {
            let ch = chars[i];
            if in_string {
                if escaped {
                    escaped = false;
                } else if ch == '\\' {
                    escaped = true;
                } else if ch == '"' {
                    in_string = false;
                }
            } else if ch == '"' {
                in_string = true;
            } else if ch == '\'' {
                if i + 1 < chars.len() && chars[i + 1] == '\\' {
                    i += 2;
                    while i < chars.len() && chars[i] != '\'' {
                        i += 1;
                    }
                } else if i + 2 < chars.len() && chars[i + 2] == '\'' {
                    i += 2;
                }
            } else if ch == open {
                depth += 1;
            } else if ch == close {
                depth -= 1;
                if depth == 0 {
                    return Some(i);
                }
            }
            i += 1;
        }
        None
    }

    fn extract_functions(source: &str) -> Vec<(String, String, String)> {
        let chars: Vec<char> = source.chars().collect();
        let mut funcs = Vec::new();
        let mut i = 0usize;
        let mut in_string = false;
        let mut escaped = false;
        while i < chars.len() {
            let ch = chars[i];
            if in_string {
                if escaped {
                    escaped = false;
                } else if ch == '\\' {
                    escaped = true;
                } else if ch == '"' {
                    in_string = false;
                }
                i += 1;
                continue;
            }
            if ch == '"' {
                in_string = true;
                i += 1;
                continue;
            }
            if ch == 'f'
                && i + 3 < chars.len()
                && chars[i + 1] == 'n'
                && chars[i + 2] == ' '
                && (i == 0 || !chars[i - 1].is_ascii_alphanumeric())
            {
                let mut j = i + 3;
                let mut name = String::new();
                while j < chars.len() && (chars[j].is_ascii_alphanumeric() || chars[j] == '_') {
                    name.push(chars[j]);
                    j += 1;
                }
                if !name.is_empty() {
                    while j < chars.len() && chars[j] != '(' {
                        j += 1;
                    }
                    if j < chars.len() {
                        // 找到参数表后的函数体起始 `{`。
                        if let Some(close_params) = find_matching(source, j, '(', ')') {
                            let params: String = chars[j + 1..close_params].iter().collect();
                            let mut k = close_params + 1;
                            while k < chars.len() && chars[k] != '{' && chars[k] != ';' {
                                k += 1;
                            }
                            if k < chars.len() && chars[k] == '{' {
                                if let Some(body_end) = find_matching(source, k, '{', '}') {
                                    let mut body = String::new();
                                    for c in &chars[k + 1..body_end] {
                                        body.push(*c);
                                    }
                                    funcs.push((name, params, body));
                                    i = body_end + 1;
                                    continue;
                                }
                            }
                        }
                    }
                }
            }
            i += 1;
        }
        funcs
    }

    fn config_receivers_from_params(params: &str) -> Vec<String> {
        let mut out = Vec::new();
        for part in top_level_split(params, ',') {
            let Some(colon) = find_top_level_char(&part, ':') else {
                continue;
            };
            let name = part[..colon].trim().trim_start_matches("mut ").trim();
            let ty = &part[colon + 1..];
            if !name.is_empty()
                && name.chars().all(|c| c.is_ascii_alphanumeric() || c == '_')
                && ty.contains("ConfigRepo")
            {
                out.push(name.to_string());
            }
        }
        out
    }

    fn top_level_split(text: &str, sep: char) -> Vec<String> {
        let chars: Vec<char> = text.chars().collect();
        let mut out = Vec::new();
        let mut current = String::new();
        let mut depth = 0i32;
        let mut in_string = false;
        let mut escaped = false;
        for &ch in &chars {
            if in_string {
                current.push(ch);
                if escaped {
                    escaped = false;
                } else if ch == '\\' {
                    escaped = true;
                } else if ch == '"' {
                    in_string = false;
                }
                continue;
            }
            match ch {
                '"' => {
                    in_string = true;
                    current.push(ch);
                }
                '(' | '[' | '{' => {
                    depth += 1;
                    current.push(ch);
                }
                ')' | ']' | '}' => {
                    depth -= 1;
                    current.push(ch);
                }
                c if c == sep && depth == 0 => {
                    out.push(current.trim().to_string());
                    current.clear();
                }
                _ => current.push(ch),
            }
        }
        if !current.trim().is_empty() {
            out.push(current.trim().to_string());
        }
        out
    }

    fn parse_format_call(expr: &str) -> Option<(String, Vec<String>)> {
        let trimmed = expr.trim();
        let format_pos = trimmed.find("format!(")?;
        let chars: Vec<char> = trimmed.chars().collect();
        // find '(' after format!
        let mut open = None;
        for (idx, ch) in chars.iter().enumerate() {
            if *ch == '(' {
                open = Some(idx);
                break;
            }
        }
        let open = open?;
        let close = find_matching(trimmed, open, '(', ')')?;
        let inner: String = chars[open + 1..close].iter().collect();
        let args = top_level_split(&inner, ',');
        if args.is_empty() {
            return None;
        }
        let (template, _) = parse_string_literal_at(&args[0], 0)?;
        let _ = format_pos;
        Some((template, args[1..].to_vec()))
    }

    fn const_lookup(name: &str, consts: &ConstTable) -> Option<String> {
        let simple = name.rsplit("::").next().unwrap_or(name).trim();
        let values = consts.get(simple)?;
        if values.len() == 1 {
            values.iter().next().cloned()
        } else {
            None
        }
    }

    fn resolve_simple_arg(expr: &str, consts: &ConstTable) -> Option<String> {
        let trimmed = expr.trim().trim_start_matches('&').trim();
        if trimmed.starts_with('"') {
            let (value, consumed) = parse_string_literal_at(trimmed, 0)?;
            if consumed == trimmed.chars().count() {
                return Some(value);
            }
            return None;
        }
        if trimmed
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '_' || c == ':')
        {
            return const_lookup(trimmed, consts);
        }
        None
    }

    fn resolve_format_template(
        template: &str,
        extra_args: &[String],
        consts: &ConstTable,
    ) -> ResolvedKey {
        let chars: Vec<char> = template.chars().collect();
        let mut out = String::new();
        let mut dynamic = false;
        let mut positional = 0usize;
        let mut i = 0usize;
        while i < chars.len() {
            match chars[i] {
                '{' => {
                    if i + 1 < chars.len() && chars[i + 1] == '{' {
                        if !dynamic {
                            out.push('{');
                        }
                        i += 2;
                        continue;
                    }
                    let mut j = i + 1;
                    while j < chars.len() && chars[j] != '}' {
                        j += 1;
                    }
                    if j >= chars.len() {
                        return ResolvedKey::Dynamic;
                    }
                    let inner: String = chars[i + 1..j].iter().collect();
                    let name = inner.split(':').next().unwrap_or("").trim();
                    if !dynamic {
                        if name.is_empty() {
                            match extra_args
                                .get(positional)
                                .and_then(|arg| resolve_simple_arg(arg, consts))
                            {
                                Some(value) => out.push_str(&value),
                                None => dynamic = true,
                            }
                            positional += 1;
                        } else if name.chars().all(|c| c.is_ascii_alphanumeric() || c == '_') {
                            match const_lookup(name, consts) {
                                Some(value) => out.push_str(&value),
                                None => dynamic = true,
                            }
                        } else {
                            dynamic = true;
                        }
                    } else if name.is_empty() {
                        positional += 1;
                    }
                    i = j + 1;
                }
                '}' => {
                    if i + 1 < chars.len() && chars[i + 1] == '}' {
                        if !dynamic {
                            out.push('}');
                        }
                        i += 2;
                    } else {
                        i += 1;
                    }
                }
                ch => {
                    if !dynamic {
                        out.push(ch);
                    }
                    i += 1;
                }
            }
        }
        if dynamic {
            if out.is_empty() {
                ResolvedKey::Dynamic
            } else {
                ResolvedKey::Prefix(out)
            }
        } else {
            ResolvedKey::Literal(out)
        }
    }

    fn helper_resolved_keys(
        name: &str,
        consts: &ConstTable,
        helpers: &HelperBodies,
    ) -> Vec<ResolvedKey> {
        let simple = name.rsplit("::").next().unwrap_or(name).trim();
        let Some(bodies) = helpers.get(simple) else {
            return Vec::new();
        };
        let mut out = Vec::new();
        for body in bodies {
            let mut search = body.as_str();
            while let Some(pos) = search.find("format!(") {
                let sub = &search[pos..];
                if let Some((template, extra)) = parse_format_call(sub) {
                    let resolved = resolve_format_template(&template, &extra, consts);
                    if resolved != ResolvedKey::Dynamic {
                        out.push(resolved);
                    }
                    // 跳过本次 format! 的参数，继续找后续模板。
                    let chars: Vec<char> = sub.chars().collect();
                    let open = chars.iter().position(|c| *c == '(').unwrap_or(0);
                    let close = find_matching(sub, open, '(', ')').unwrap_or(chars.len());
                    let consumed: usize = chars[..=close.min(chars.len() - 1)]
                        .iter()
                        .map(|c| c.len_utf8())
                        .sum();
                    search = &search[pos + consumed.max(1)..];
                } else {
                    search = &search[pos + 1..];
                }
            }
        }
        out
    }

    fn resolve_key_expr(
        expr: &str,
        consts: &ConstTable,
        helpers: &HelperBodies,
        bindings: &BTreeMap<String, Vec<String>>,
        depth: usize,
    ) -> Vec<ResolvedKey> {
        if depth > 4 {
            return Vec::new();
        }
        let mut trimmed = expr.trim();
        while let Some(rest) = trimmed.strip_prefix('&') {
            trimmed = rest.trim();
        }
        if trimmed.is_empty() {
            return Vec::new();
        }
        if trimmed.starts_with('"') {
            if let Some((value, consumed)) = parse_string_literal_at(trimmed, 0) {
                if consumed == trimmed.chars().count() {
                    return vec![ResolvedKey::Literal(value)];
                }
            }
            return Vec::new();
        }
        if trimmed.starts_with("format!(") {
            if let Some((template, extra)) = parse_format_call(trimmed) {
                return vec![resolve_format_template(&template, &extra, consts)];
            }
            return Vec::new();
        }
        // 简单标识符/路径：常量或本地 let 绑定。
        if trimmed
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '_' || c == ':')
        {
            if let Some(value) = const_lookup(trimmed, consts) {
                return vec![ResolvedKey::Literal(value)];
            }
            let simple = trimmed.rsplit("::").next().unwrap_or(trimmed);
            if let Some(rhs_list) = bindings.get(simple) {
                let mut out = Vec::new();
                for rhs in rhs_list {
                    for item in resolve_key_expr(rhs, consts, helpers, bindings, depth + 1) {
                        if item != ResolvedKey::Dynamic && !out.contains(&item) {
                            out.push(item);
                        }
                    }
                }
                return out;
            }
            return Vec::new();
        }
        // 函数调用 helper(...) 或路径调用 crate::x::helper(...)。
        let call_pos = trimmed.find('(');
        if let Some(pos) = call_pos {
            let head = trimmed[..pos].trim();
            if head
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || c == '_' || c == ':')
            {
                return helper_resolved_keys(head, consts, helpers);
            }
        }
        Vec::new()
    }

    fn extract_let_bindings(
        body: &str,
        bindings: &mut BTreeMap<String, Vec<String>>,
        receivers: &mut BTreeSet<String>,
    ) {
        let mut search_pos = 0usize;
        while let Some(rel) = body[search_pos..].find("let ") {
            let let_pos = search_pos + rel;
            let after_let = let_pos + 4;
            let rest0 = &body[after_let..];
            let bytes = rest0.as_bytes();
            let mut off = 0usize;
            while off < bytes.len() && bytes[off].is_ascii_whitespace() {
                off += 1;
            }
            if rest0[off..].starts_with("mut ") {
                off += 4;
                while off < bytes.len() && bytes[off].is_ascii_whitespace() {
                    off += 1;
                }
            }
            // 跳过模式匹配绑定（Some/Ok/... 或元组/解构）。
            let name_start = off;
            while off < bytes.len() && (bytes[off].is_ascii_alphanumeric() || bytes[off] == b'_') {
                off += 1;
            }
            if off == name_start {
                search_pos = after_let;
                continue;
            }
            let name = &rest0[name_start..off];
            while off < bytes.len() && bytes[off].is_ascii_whitespace() {
                off += 1;
            }
            let after_name = &rest0[off..];
            // 只接受 `let x = ...` 或 `let x: T = ...`。
            let rhs_rel: Option<usize> = if after_name.starts_with('=') {
                Some(off + 1)
            } else if after_name.starts_with(':') {
                find_top_level_char(after_name, '=').map(|eq_pos| off + eq_pos + 1)
            } else {
                None
            };
            let Some(rhs_rel) = rhs_rel else {
                search_pos = after_let;
                continue;
            };
            let rhs_start_abs = after_let + rhs_rel;
            let rhs_src = &body[rhs_start_abs..];
            let mut current = String::new();
            let mut depth = 0i32;
            let mut in_string = false;
            let mut escaped = false;
            let mut consumed = 0usize;
            let mut saw_semi = false;
            for ch in rhs_src.chars() {
                if in_string {
                    current.push(ch);
                    if escaped {
                        escaped = false;
                    } else if ch == '\\' {
                        escaped = true;
                    } else if ch == '"' {
                        in_string = false;
                    }
                    consumed += ch.len_utf8();
                    continue;
                }
                match ch {
                    '"' => {
                        in_string = true;
                        current.push(ch);
                    }
                    '(' | '[' | '{' => {
                        depth += 1;
                        current.push(ch);
                    }
                    ')' | ']' | '}' => {
                        depth -= 1;
                        current.push(ch);
                    }
                    ';' if depth == 0 => {
                        consumed += ch.len_utf8();
                        saw_semi = true;
                        break;
                    }
                    _ => current.push(ch),
                }
                consumed += ch.len_utf8();
            }
            if name != "_" {
                let rhs = current.trim();
                bindings
                    .entry(name.to_string())
                    .or_default()
                    .push(rhs.to_string());
                if rhs.contains("ConfigRepo::new(") {
                    receivers.insert(name.to_string());
                }
            }
            if !saw_semi {
                break;
            }
            search_pos = (rhs_start_abs + consumed).min(body.len());
        }
    }

    fn find_top_level_char(text: &str, target: char) -> Option<usize> {
        let mut depth = 0i32;
        let mut in_string = false;
        let mut escaped = false;
        for (idx, ch) in text.char_indices() {
            if in_string {
                if escaped {
                    escaped = false;
                } else if ch == '\\' {
                    escaped = true;
                } else if ch == '"' {
                    in_string = false;
                }
                continue;
            }
            match ch {
                '"' => in_string = true,
                '(' | '[' | '{' => depth += 1,
                ')' | ']' | '}' => depth -= 1,
                c if c == target && depth == 0 => return Some(idx),
                _ => {}
            }
        }
        None
    }

    fn extract_call_first_arg(body: &str, open_paren_idx: usize) -> Option<String> {
        let close = find_matching(body, open_paren_idx, '(', ')')?;
        let chars: Vec<char> = body.chars().collect();
        let inner: String = chars[open_paren_idx + 1..close].iter().collect();
        top_level_split(&inner, ',').into_iter().next()
    }

    fn extract_call_arg(body: &str, open_paren_idx: usize, arg_index: usize) -> Option<String> {
        let close = find_matching(body, open_paren_idx, '(', ')')?;
        let chars: Vec<char> = body.chars().collect();
        let inner: String = chars[open_paren_idx + 1..close].iter().collect();
        top_level_split(&inner, ',').get(arg_index).cloned()
    }

    fn method_open_paren_after(body: &str, mut idx: usize) -> Option<(String, usize)> {
        let chars: Vec<char> = body.chars().collect();
        while idx < chars.len() && chars[idx].is_whitespace() {
            idx += 1;
        }
        if idx >= chars.len() || chars[idx] != '.' {
            return None;
        }
        idx += 1;
        while idx < chars.len() && chars[idx].is_whitespace() {
            idx += 1;
        }
        let mut name = String::new();
        while idx < chars.len() && (chars[idx].is_ascii_alphanumeric() || chars[idx] == '_') {
            name.push(chars[idx]);
            idx += 1;
        }
        while idx < chars.len() && chars[idx].is_whitespace() {
            idx += 1;
        }
        if idx < chars.len() && chars[idx] == '(' {
            Some((name, idx))
        } else {
            None
        }
    }

    fn collect_config_call_args(body: &str, receivers: &BTreeSet<String>) -> Vec<String> {
        let chars: Vec<char> = body.chars().collect();
        let mut args = Vec::new();
        // 1) 直接链式 `ConfigRepo::new(...).get(KEY)`。
        let marker = "ConfigRepo::new(";
        let mut cursor = 0usize;
        while let Some(rel) = body[cursor..].find(marker) {
            let marker_pos = cursor + rel;
            let open = marker_pos + marker.len() - 1;
            let Some(close) = find_matching(body, open, '(', ')') else {
                cursor = marker_pos + marker.len();
                continue;
            };
            let mut next = close + 1;
            while let Some((method, par_open)) = method_open_paren_after(body, next) {
                if CONFIG_METHODS.contains(&method.as_str()) {
                    if let Some(arg) = extract_call_first_arg(body, par_open) {
                        args.push(arg);
                    }
                } else {
                    break;
                }
                let Some(par_close) = find_matching(body, par_open, '(', ')') else {
                    break;
                };
                next = par_close + 1;
            }
            cursor = close + 1;
        }
        // 2) 绑定到 ConfigRepo 的局部接收者变量。
        for receiver in receivers {
            let needle = receiver.as_str();
            let mut cursor = 0usize;
            while let Some(rel) = body[cursor..].find(needle) {
                let pos = cursor + rel;
                let prev_ok = pos == 0
                    || !chars
                        .get(pos.saturating_sub(1))
                        .map(|c| c.is_ascii_alphanumeric() || *c == '_')
                        .unwrap_or(false);
                if prev_ok {
                    let after = pos + needle.chars().count();
                    if let Some((method, par_open)) = method_open_paren_after(body, after) {
                        if CONFIG_METHODS.contains(&method.as_str()) {
                            if let Some(arg) = extract_call_first_arg(body, par_open) {
                                args.push(arg);
                            }
                        }
                    }
                }
                cursor = pos + needle.len();
                if cursor >= body.len() {
                    break;
                }
            }
        }
        // 3) 连接级 get_config_on / set_config_on：key 是第 2 个实参。
        for name in ["get_config_on", "set_config_on"] {
            let mut cursor = 0usize;
            while let Some(rel) = body[cursor..].find(name) {
                let pos = cursor + rel;
                let line_start = body[..pos].rfind('\n').map(|i| i + 1).unwrap_or(0);
                let prefix = &body[line_start..pos];
                let after = pos + name.chars().count();
                if prefix.trim_end().ends_with("fn") {
                    cursor = after;
                    continue;
                }
                let rest = &body[after..];
                if let Some(open_rel) = rest.find('(') {
                    if rest[..open_rel].trim().is_empty() {
                        let open = after + open_rel;
                        if let Some(arg) = extract_call_arg(body, open, 1) {
                            args.push(arg);
                        }
                    }
                }
                cursor = after;
            }
        }
        args
    }

    fn scan_config_sources(files: &[(String, String)]) -> (BTreeSet<String>, Vec<String>) {
        let mut prepared: Vec<(String, String)> = Vec::new();
        for (name, text) in files {
            prepared.push((name.clone(), production_source(text)));
        }
        let consts = collect_consts(&prepared);
        let mut helpers: HelperBodies = BTreeMap::new();
        for (_, source) in &prepared {
            for (fname, _params, body) in extract_functions(source) {
                helpers.entry(fname).or_default().push(body);
            }
        }
        let mut violations = Vec::new();
        let mut scanned = BTreeSet::new();
        let mut dynamic_count = 0usize;

        // 配置常量：名字含 CONFIG 的 &str 常量必须登记。
        for (name, values) in &consts {
            if name.contains("CONFIG") {
                for value in values {
                    if lookup_config_domain(value).is_none() {
                        violations.push(format!("配置常量未登记：{name}={value}"));
                    }
                }
            }
        }
        for (file, source) in &prepared {
            for (_fname, params, body) in extract_functions(source) {
                let mut bindings: BTreeMap<String, Vec<String>> = BTreeMap::new();
                let mut receivers: BTreeSet<String> =
                    config_receivers_from_params(&params).into_iter().collect();
                extract_let_bindings(&body, &mut bindings, &mut receivers);
                for arg in collect_config_call_args(&body, &receivers) {
                    let resolved = resolve_key_expr(&arg, &consts, &helpers, &bindings, 0);
                    if resolved.is_empty() {
                        dynamic_count += 1;
                        continue;
                    }
                    for item in resolved {
                        match item {
                            ResolvedKey::Dynamic => dynamic_count += 1,
                            ResolvedKey::Literal(key) => {
                                if lookup_config_domain(&key).is_none() {
                                    violations.push(format!(
                                        "{file}: config API 未登记字面量/常量键 `{key}`（实参 `{}`）",
                                        arg.trim()
                                    ));
                                } else {
                                    scanned.insert(key);
                                }
                            }
                            ResolvedKey::Prefix(prefix) => {
                                if lookup_config_domain(&prefix).is_none() {
                                    violations.push(format!(
                                        "{file}: format! 前缀常量未登记 `{prefix}`（实参 `{}`）",
                                        arg.trim()
                                    ));
                                } else {
                                    scanned.insert(prefix);
                                }
                            }
                        }
                    }
                }
            }
        }
        if scanned.is_empty() {
            violations.push("扫描未发现任何 config API 键，扫描路径失效".into());
        }
        let _ = dynamic_count;
        (scanned, violations)
    }

    fn synthetic(pairs: &[(&str, &str)]) -> Vec<(String, String)> {
        pairs
            .iter()
            .map(|(name, text)| (name.to_string(), text.to_string()))
            .collect()
    }

    #[test]
    fn scan_gate_negative_samples_catch_unregistered_literal_const_and_prefix() {
        let base = "const DRAFT_PREFIX: &str = \"auto_draft:\";\n\
                    const CONFIG_THEME_MODE: &str = \"theme_mode\";\n\
                    fn helper(id: i64) -> String { format!(\"{DRAFT_PREFIX}{id}\") }\n\
                    fn ok(repo: &ConfigRepo<'_>, id: i64) {\n\
                        repo.set(CONFIG_THEME_MODE, \"dark\");\n\
                        let key = helper(id);\n\
                        repo.get(&key);\n\
                    }\n";
        let (scanned, violations) = scan_config_sources(&synthetic(&[("ok.rs", base)]));
        assert!(violations.is_empty(), "{violations:?}");
        assert!(scanned.contains("theme_mode"));
        assert!(scanned.contains("auto_draft:"));

        let literal = base.replace(
            "repo.set(CONFIG_THEME_MODE, \"dark\");",
            "repo.set(\"future_setting\", \"x\");",
        );
        let (_, violations) = scan_config_sources(&synthetic(&[("literal.rs", &literal)]));
        assert!(
            violations.iter().any(|v| v.contains("future_setting")),
            "{violations:?}"
        );

        let bad_const = base.replace(
            "const CONFIG_THEME_MODE: &str = \"theme_mode\";",
            "const CONFIG_THEME_MODE: &str = \"theme_mode\";\nconst CONFIG_NEW_FEATURE: &str = \"new_feature\";",
        );
        let (_, violations) = scan_config_sources(&synthetic(&[("const.rs", &bad_const)]));
        assert!(
            violations.iter().any(|v| v.contains("CONFIG_NEW_FEATURE")),
            "{violations:?}"
        );

        let new_prefix = base.replace(
            "const DRAFT_PREFIX: &str = \"auto_draft:\";",
            "const DRAFT_PREFIX: &str = \"auto_draft:\";\nconst NEW_PREFIX: &str = \"future_prefix:\";",
        );
        let new_prefix = new_prefix.replace(
            "format!(\"{DRAFT_PREFIX}{id}\")",
            "format!(\"{NEW_PREFIX}{id}\")",
        );
        let (_, violations) = scan_config_sources(&synthetic(&[("prefix.rs", &new_prefix)]));
        assert!(
            violations.iter().any(|v| v.contains("future_prefix:")),
            "{violations:?}"
        );

        let open_report = base.replace(
            "repo.set(CONFIG_THEME_MODE, \"dark\");",
            "repo.set(&format!(\"ui_report_{x}\"), \"v\");",
        );
        open_report_assert(&open_report);
    }

    fn open_report_assert(source: &str) {
        let (_, violations) = scan_config_sources(&synthetic(&[("report.rs", source)]));
        assert!(
            violations.iter().any(|v| v.contains("ui_report_")),
            "开放 ui_report_ 前缀必须被扫描门禁拒绝：{violations:?}"
        );
    }

    #[test]
    fn scan_gate_real_rust_config_api_constants_and_format_templates_pass() {
        let crates_dir = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../..")
            .join("crates");
        let mut paths = Vec::new();
        collect_rs_files(&crates_dir, &mut paths);
        assert!(!paths.is_empty(), "扫描路径失效");
        let mut files = Vec::new();
        for path in paths {
            if let Ok(text) = std::fs::read_to_string(&path) {
                files.push((path.display().to_string(), text));
            }
        }
        let (scanned, violations) = scan_config_sources(&files);
        assert!(
            violations.is_empty(),
            "config 扫描门禁失败：{violations:#?}"
        );
        for expected in [
            "auto_bookkeeping",
            "current_book_id",
            "theme_mode",
            "auto_draft:",
            "create_default_account_",
        ] {
            assert!(
                scanned.contains(expected),
                "扫描结果缺预期键 `{expected}`；已扫到 {} 项",
                scanned.len()
            );
        }
        for sample in [
            "auto_event:old-v1",
            "auto_event:v2:event",
            "auto_confirmed:1",
            "auto_claim:1",
            "auto_xchan:pkg",
            "auto_rp:v1:abc",
            "auto_draft_row:1",
            "cloud_plain_upload_ack",
            "ui_report_preset",
        ] {
            assert!(
                lookup_config_domain(sample).is_some(),
                "动态合成样本未登记：{sample}"
            );
        }
    }
}
