//! `api_impl::auto` — 由 `api.rs` 薄转发调用；公开 DTO/签名见 [`crate::api`]。

use crate::api::*;
use rstar_core::detail_type;
use rstar_core::source;
use rstar_storage::repo::AccountRepo;
use rstar_storage::repo::BookRepo;
use rstar_storage::repo::CategoryRepo;
use rstar_storage::repo::ConfigRepo;
use rstar_storage::repo::DetailRepo;
use rstar_storage::timeutil::billing_month_start_ms;
use rstar_storage::timeutil::next_billing_month_start_ms;
use rstar_storage::StorageError;
use rusqlite::Connection;

/// 自动记账设置（含今日/本月/累计笔数；时间窗口由 `now_ms` + 时区偏移换算）。
pub(crate) fn auto_settings(
    now_ms: i64,
    utc_offset_ms: i64,
) -> Result<AutoSettingsDto, BridgeError> {
    with_conn(|conn| auto_settings_on(conn, now_ms, utc_offset_ms))
}

/// 连接级 [`auto_settings`]。
pub(crate) fn auto_settings_on(
    conn: &Connection,
    now_ms: i64,
    utc_offset_ms: i64,
) -> Result<AutoSettingsDto, StorageError> {
    let cfg = crate::auto::auto_config(conn)?;
    let repo = DetailRepo::new(conn);
    let (day_start, day_end) = today_window(now_ms, utc_offset_ms);
    let book = BookRepo::new(conn).get(cfg.book_id).ok();
    let target_book_deleted = book.as_ref().map(|b| b.deleted).unwrap_or(true);
    let target_book_name = book.as_ref().map(|b| b.name.clone()).unwrap_or_default();
    let month_start = book.as_ref().map(|b| b.month_start).unwrap_or(1).max(1) as u32;
    let month_a = billing_month_start_ms(now_ms, month_start);
    let month_b = next_billing_month_start_ms(now_ms, month_start);
    let src = i64::from(source::AUTO);
    Ok(AutoSettingsDto {
        enabled: cfg.enabled,
        notify: cfg.notify,
        book_id: cfg.book_id,
        default_account_id: cfg.default_account_id,
        disabled_apps: cfg.disabled_apps,
        today_count: repo.count_by_source_range(cfg.book_id, src, day_start, day_end)?,
        month_count: repo.count_by_source_range(cfg.book_id, src, month_a, month_b)?,
        total_count: repo.count_by_source_range(cfg.book_id, src, 0, i64::MAX)?,
        draft_mode: cfg.draft_mode,
        target_book_deleted,
        target_book_name,
    })
}

/// 自动记账设置（RP-02，显式本地窗口版）：今日/本月计数按 Dart 算好的窗口统计，
/// 自动“本月”与首页账单月完全一致。
pub(crate) fn auto_settings_window(
    day_start_ms: i64,
    day_end_ms: i64,
    month_start_ms: i64,
    month_end_ms: i64,
) -> Result<AutoSettingsDto, BridgeError> {
    with_conn(|conn| {
        auto_settings_window_on(conn, day_start_ms, day_end_ms, month_start_ms, month_end_ms)
    })
}

/// 连接级 [`auto_settings_window`]。
pub(crate) fn auto_settings_window_on(
    conn: &Connection,
    day_start_ms: i64,
    day_end_ms: i64,
    month_start_ms: i64,
    month_end_ms: i64,
) -> Result<AutoSettingsDto, StorageError> {
    if day_start_ms >= day_end_ms || month_start_ms >= month_end_ms {
        return Err(StorageError::Invalid("时间窗口必须左闭右开且非空".into()));
    }
    let cfg = crate::auto::auto_config(conn)?;
    let repo = DetailRepo::new(conn);
    let book = BookRepo::new(conn).get(cfg.book_id).ok();
    let target_book_deleted = book.as_ref().map(|b| b.deleted).unwrap_or(true);
    let target_book_name = book.as_ref().map(|b| b.name.clone()).unwrap_or_default();
    let src = i64::from(source::AUTO);
    Ok(AutoSettingsDto {
        enabled: cfg.enabled,
        notify: cfg.notify,
        book_id: cfg.book_id,
        default_account_id: cfg.default_account_id,
        disabled_apps: cfg.disabled_apps,
        today_count: repo.count_by_source_range(cfg.book_id, src, day_start_ms, day_end_ms)?,
        month_count: repo.count_by_source_range(cfg.book_id, src, month_start_ms, month_end_ms)?,
        total_count: repo.count_by_source_range(cfg.book_id, src, 0, i64::MAX)?,
        draft_mode: cfg.draft_mode,
        target_book_deleted,
        target_book_name,
    })
}

/// 保存自动记账设置（`book_id`/`default_account_id` 传 0 = 未设置）。
#[allow(clippy::too_many_arguments)]
pub(crate) fn set_auto_settings(
    enabled: bool,
    notify: bool,
    book_id: i64,
    default_account_id: i64,
    disabled_apps: Vec<String>,
    draft_mode: bool,
) -> Result<(), BridgeError> {
    with_conn(|conn| {
        set_auto_settings_on(
            conn,
            enabled,
            notify,
            book_id,
            default_account_id,
            &disabled_apps,
            draft_mode,
        )
    })
}

/// 连接级 [`set_auto_settings`]。
#[allow(clippy::too_many_arguments)]
pub(crate) fn set_auto_settings_on(
    conn: &Connection,
    enabled: bool,
    notify: bool,
    book_id: i64,
    default_account_id: i64,
    disabled_apps: &[String],
    draft_mode: bool,
) -> Result<(), StorageError> {
    // 校验：账本/账户必须真实存在（避免把自动账单写进不存在的账本）
    if book_id > 0 {
        BookRepo::new(conn).get(book_id)?;
    }
    if default_account_id > 0 {
        let target_book = if book_id > 0 {
            book_id
        } else {
            current_book_id(conn)
        };
        let exists = AccountRepo::new(conn)
            .list_by_book(target_book)?
            .iter()
            .any(|a| a.id == default_account_id);
        if !exists {
            return Err(StorageError::Invalid("默认账户不属于目标账本".into()));
        }
    }
    let tx = conn.unchecked_transaction()?;
    let repo = ConfigRepo::new(&tx);
    repo.set(
        crate::auto::CONFIG_AUTO_ENABLED,
        if enabled { "1" } else { "0" },
    )?;
    repo.set(
        crate::auto::CONFIG_AUTO_NOTIFY,
        if notify { "1" } else { "0" },
    )?;
    repo.set_i64(crate::auto::CONFIG_AUTO_BOOK, book_id.max(0))?;
    repo.set_i64(crate::auto::CONFIG_AUTO_ACCOUNT, default_account_id.max(0))?;
    // 去空白、去重；不在当前支持列表里的 key 静默丢弃（不落库、不报错）。
    // 旧版本残留或后来下线的应用 key 不应让整次设置保存失败——用户改其它开关时
    // 会莫名收到错误，且无从得知是历史配置在作怪。
    let mut keys: Vec<String> = Vec::new();
    for k in disabled_apps {
        let k = k.trim();
        if k.is_empty()
            || keys.iter().any(|x| x == k)
            || !crate::auto::AUTO_APPS.iter().any(|(key, _)| *key == k)
        {
            continue;
        }
        keys.push(k.to_string());
    }
    repo.set(crate::auto::CONFIG_AUTO_DISABLED_APPS, &keys.join(","))?;
    repo.set(
        crate::auto::CONFIG_AUTO_MODE,
        if draft_mode { "draft" } else { "save" },
    )?;
    tx.commit()?;
    Ok(())
}

/// 自动记账应用开关列表（内置应用；`enabled` 为开关当前值）。
pub(crate) fn auto_apps() -> Result<Vec<AutoAppDto>, BridgeError> {
    with_conn(auto_apps_on)
}

/// 连接级 [`auto_apps`]。
pub(crate) fn auto_apps_on(conn: &Connection) -> Result<Vec<AutoAppDto>, StorageError> {
    let cfg = crate::auto::auto_config(conn)?;
    Ok(crate::auto::AUTO_APPS
        .iter()
        .map(|(key, pkgs)| AutoAppDto {
            key: (*key).to_string(),
            pkgs: pkgs.iter().map(|p| (*p).to_string()).collect(),
            enabled: !cfg.disabled_apps.iter().any(|k| k == key),
        })
        .collect())
}

/// 单应用开关（写 `configs.auto_disabled_apps` 的反向集合）。
pub(crate) fn set_auto_app_enabled(key: String, enabled: bool) -> Result<(), BridgeError> {
    with_conn(|conn| set_auto_app_enabled_on(conn, &key, enabled))
}

/// 连接级 [`set_auto_app_enabled`]。
pub(crate) fn set_auto_app_enabled_on(
    conn: &Connection,
    key: &str,
    enabled: bool,
) -> Result<(), StorageError> {
    if !crate::auto::AUTO_APPS.iter().any(|(k, _)| *k == key) {
        return Err(StorageError::Invalid(format!("未知的自动记账应用: {key}")));
    }
    let cfg = crate::auto::auto_config(conn)?;
    let mut disabled: Vec<String> = cfg.disabled_apps.into_iter().filter(|k| k != key).collect();
    if !enabled {
        disabled.push(key.to_string());
    }
    ConfigRepo::new(conn).set(crate::auto::CONFIG_AUTO_DISABLED_APPS, &disabled.join(","))
}

/// 「已保存的自动记账明细」（按时间倒序，最多 `limit` 条；0/负 = 不限）。
pub(crate) fn list_auto_details(book_id: i64, limit: i64) -> Result<Vec<DetailDto>, BridgeError> {
    with_conn(|conn| list_auto_details_on(conn, book_id, limit))
}

/// 连接级 [`list_auto_details`]。
pub(crate) fn list_auto_details_on(
    conn: &Connection,
    book_id: i64,
    limit: i64,
) -> Result<Vec<DetailDto>, StorageError> {
    let details = DetailRepo::new(conn).list_by_source(book_id, i64::from(source::AUTO), limit)?;
    detail_dtos(conn, &details)
}

/// 列出待确认草稿（新→旧）。
pub(crate) fn auto_drafts() -> Result<Vec<AutoDraftDto>, BridgeError> {
    with_conn(|conn| {
        Ok(crate::auto::list_drafts(conn)?
            .into_iter()
            .map(|d| AutoDraftDto {
                id: d.id,
                pkg: d.pkg,
                kind: i64::from(d.kind),
                amount_cents: d.amount_cents,
                time_ms: d.time_ms,
                account_name: d.account_name,
                target_name: d.target_name,
                category_name: d.category_name,
                note: d.note,
                created_ms: d.created_ms,
            })
            .collect())
    })
}

/// 确认草稿入库（草稿箱「保存」；悬浮窗走 JNI 同名逻辑）。
///
/// `occurred_at_ms > 0` 透传 `Some(ms)`；`<= 0` 透传 `None`，由 Rust 保留草稿
/// 原 `time_ms > 0`，否则回退正数 `now_ms`。
#[allow(clippy::too_many_arguments)]
pub(crate) fn auto_confirm_draft(
    draft_id: i64,
    kind: i64,
    amount_cents: i64,
    category_id: i64,
    account_id: i64,
    target_account_id: i64,
    remark: String,
    occurred_at_ms: i64,
    now_ms: i64,
    lang_tag: String,
) -> Result<(), BridgeError> {
    with_conn(|conn| {
        let kind = i32::try_from(kind)
            .map_err(|_| StorageError::Invalid(format!("非法账单类型: {kind}")))?;
        let occurred_at = (occurred_at_ms > 0).then_some(occurred_at_ms);
        crate::auto::confirm_draft_on_at(
            conn,
            draft_id,
            kind,
            amount_cents,
            category_id,
            account_id,
            target_account_id,
            &remark,
            None,
            occurred_at,
            now_ms,
            rstar_core::i18n::Lang::from_tag(&lang_tag),
        )
        .map_err(crate::auto::ConfirmDraftError::into_storage_error)?;
        Ok(())
    })
}

/// 丢弃草稿（草稿箱「删除」）。
pub(crate) fn auto_discard_draft(draft_id: i64) -> Result<(), BridgeError> {
    with_conn(|conn| crate::auto::delete_draft(conn, draft_id))
}

// 已移除零调用 FRB 导出 `auto_panel_json`（ADR-0089 §5；JNI 内部 `auto::panel_json` 保留）

/// 预览悬浮窗（WP-23a2 验收用）：造一条合成草稿，返回草稿 id。
///
/// Dart 拿到 id 后经平台通道 `showPreviewPanel(id)` 让无障碍服务弹面板
/// （面板必须由服务实例绘制，见 RecordPanelHost）。
pub(crate) fn auto_preview_panel(now_ms: i64) -> Result<i64, BridgeError> {
    with_conn(|conn| {
        use crate::auto::{auto_config, save_draft, AutoDraft};
        let cfg = auto_config(conn)?;
        let c_repo = CategoryRepo::new(conn);
        let mut cat_name = String::new();
        if let Some(g) = c_repo
            .list_groups(cfg.book_id, detail_type::EXPENSE)?
            .into_iter()
            .next()
        {
            if let Some(c) = c_repo.list_categories_by_group(g.id)?.into_iter().next() {
                cat_name = c.name;
            }
        }
        let acc_name = AccountRepo::new(conn)
            .list_by_book(cfg.book_id)?
            .first()
            .map(|a| a.name.clone())
            .unwrap_or_default();
        let draft = AutoDraft {
            id: 0,
            pkg: "preview".into(),
            kind: 0,
            amount_cents: 585,
            time_ms: now_ms,
            account_name: acc_name,
            target_name: String::new(),
            category_name: cat_name,
            note: "自动记账悬浮窗预览".into(),
            created_ms: now_ms,
        };
        save_draft(conn, &draft)
    })
}
