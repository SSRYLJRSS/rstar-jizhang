//! `api_impl::rules` — 由 `api.rs` 薄转发调用；公开 DTO/签名见 [`crate::api`]。

use crate::api::*;

pub(crate) fn current_rules_dir() -> Option<std::path::PathBuf> {
    let guard = DB_PATH.lock().unwrap_or_else(|poisoned| {
        eprintln!("[rstar] DB_PATH mutex poisoned，恢复路径（上一个持有者 panic）");
        poisoned.into_inner()
    });
    guard
        .as_ref()
        .and_then(|p| p.parent().map(|parent| parent.join("rules")))
}

pub(crate) fn require_rules_dir() -> Result<std::path::PathBuf, String> {
    current_rules_dir().ok_or_else(|| "rules_dir_unavailable".to_string())
}

/// 读取规则目录 + 覆盖 + 订阅生效视图（无订阅时仅内置）。
pub(crate) fn rule_catalog() -> RuleCatalogDto {
    let dir = current_rules_dir();
    crate::subscription::rule_catalog_at(dir.as_deref())
}

/// 统一把规则/订阅层错误包装为稳定 `RULE_ERR:` 前缀的 `BridgeError`（A13 / ADR-0089）。
pub(crate) fn rule_err(msg: String) -> BridgeError {
    let message = if msg.starts_with("RULE_ERR:") {
        msg
    } else {
        format!("RULE_ERR:{msg}")
    };
    BridgeError { message }
}

/// 清除规则/覆盖/订阅派生缓存，并在同一函数内重算 watch/notice/ocr 集合与快照。
pub(crate) fn invalidate_rule_caches() -> Result<RuleCatalogDto, BridgeError> {
    let dir = require_rules_dir().map_err(rule_err)?;
    crate::rules::clear_rules_cache();
    crate::overrides::clear_overrides_cache();
    crate::subscription::clear_subscription_caches();
    crate::subscription::refresh_watched(&dir, false).map_err(rule_err)?;
    Ok(crate::subscription::rule_catalog_at(Some(&dir)))
}

/// 重扫订阅 wrapper、重校验 v1、按启用状态重算三类集合并按内容变化升版写快照。
pub(crate) fn reload_subscriptions() -> Result<SubscriptionsReloadDto, BridgeError> {
    let dir = require_rules_dir().map_err(rule_err)?;
    crate::subscription::clear_subscription_caches();
    crate::overrides::clear_overrides_cache();
    let refresh = crate::subscription::refresh_watched(&dir, false).map_err(rule_err)?;
    Ok(SubscriptionsReloadDto {
        snapshot_version: refresh.version,
        pack_count: refresh.pack_count,
        watch: refresh.watch,
        notice: refresh.notice,
        ocr: refresh.ocr,
        warnings: refresh.warnings,
    })
}

/// 列出全部订阅（有效 + 损坏）。
pub(crate) fn rule_subscriptions() -> Result<Vec<RuleSubscriptionDto>, BridgeError> {
    let dir = require_rules_dir().map_err(rule_err)?;
    Ok(crate::subscription::subscription_dtos(&dir))
}

/// 导入订阅包（同 id 需 `force_update` 且 version 严格前进）。
pub(crate) fn import_rule_subscription(
    pack_bytes: Vec<u8>,
    display_name: Option<String>,
    source_kind: String,
    source_url: Option<String>,
    source_file_name: Option<String>,
    force_update: bool,
) -> Result<RuleSubscriptionDto, BridgeError> {
    let dir = require_rules_dir().map_err(rule_err)?;
    let now = wall_clock_ms();
    let wrapper = crate::subscription::import_pack(
        &dir,
        &pack_bytes,
        &source_kind,
        source_url.as_deref(),
        source_file_name.as_deref(),
        display_name.as_deref(),
        now,
        force_update,
    )
    .map_err(rule_err)?;
    crate::rules::clear_rules_cache();
    crate::overrides::clear_overrides_cache();
    crate::subscription::refresh_watched(&dir, false).map_err(rule_err)?;
    crate::subscription::subscription_dtos(&dir)
        .into_iter()
        .find(|d| d.id.as_deref() == Some(wrapper.pack.id.as_str()))
        .ok_or_else(|| rule_err("storage_error".to_string()))
}

/// 全量更新订阅包（version 必须严格前进）。
pub(crate) fn update_rule_subscription(
    pack_bytes: Vec<u8>,
) -> Result<RuleSubscriptionDto, BridgeError> {
    let dir = require_rules_dir().map_err(rule_err)?;
    let now = wall_clock_ms();
    let wrapper = crate::subscription::update_pack(&dir, &pack_bytes, now).map_err(rule_err)?;
    crate::rules::clear_rules_cache();
    crate::overrides::clear_overrides_cache();
    crate::subscription::refresh_watched(&dir, false).map_err(rule_err)?;
    crate::subscription::subscription_dtos(&dir)
        .into_iter()
        .find(|d| d.id.as_deref() == Some(wrapper.pack.id.as_str()))
        .ok_or_else(|| rule_err("storage_error".to_string()))
}

/// 重命名订阅（只写 displayName）。
pub(crate) fn rename_rule_subscription(
    id: String,
    display_name: String,
) -> Result<RuleSubscriptionDto, BridgeError> {
    let dir = require_rules_dir().map_err(rule_err)?;
    let wrapper =
        crate::subscription::rename_subscription(&dir, &id, &display_name).map_err(rule_err)?;
    crate::subscription::refresh_watched(&dir, false).map_err(rule_err)?;
    crate::subscription::subscription_dtos(&dir)
        .into_iter()
        .find(|d| d.id.as_deref() == Some(wrapper.pack.id.as_str()))
        .ok_or_else(|| rule_err("storage_error".to_string()))
}

/// 启用/停用订阅。
pub(crate) fn set_rule_subscription_enabled(
    id: String,
    enabled: bool,
) -> Result<RuleSubscriptionDto, BridgeError> {
    let dir = require_rules_dir().map_err(rule_err)?;
    let wrapper =
        crate::subscription::set_subscription_enabled(&dir, &id, enabled).map_err(rule_err)?;
    crate::subscription::refresh_watched(&dir, false).map_err(rule_err)?;
    crate::subscription::subscription_dtos(&dir)
        .into_iter()
        .find(|d| d.id.as_deref() == Some(wrapper.pack.id.as_str()))
        .ok_or_else(|| rule_err("storage_error".to_string()))
}

/// 删除订阅（只删 wrapper，不清覆盖文件）。
pub(crate) fn delete_rule_subscription(id: String) -> Result<(), BridgeError> {
    let dir = require_rules_dir().map_err(rule_err)?;
    crate::subscription::delete_subscription(&dir, &id).map_err(rule_err)?;
    crate::subscription::refresh_watched(&dir, false).map_err(rule_err)?;
    Ok(())
}

/// 删除损坏的订阅文件（按 `file_key` 64 位 hex）。
pub(crate) fn delete_rule_subscription_file(file_key: String) -> Result<(), BridgeError> {
    let dir = require_rules_dir().map_err(rule_err)?;
    crate::subscription::delete_subscription_file(&dir, &file_key).map_err(rule_err)?;
    crate::subscription::refresh_watched(&dir, false).map_err(rule_err)?;
    Ok(())
}
