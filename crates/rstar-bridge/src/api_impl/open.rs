//! `api_impl::open` — 由 `api.rs` 薄转发调用；公开 DTO/签名见 [`crate::api`]。

use crate::api::*;
use rstar_storage::open as open_db_file;
use rstar_storage::repo::{AccountRepo, ConfigRepo};
use rstar_storage::seed;
use rstar_storage::seed::DEFAULT_BOOK_ID;
use rstar_storage::StorageError;
use rusqlite::Connection;

pub(crate) fn preview_dto_from(
    p: &rstar_storage::legacy_v12::MigrationPreview,
) -> MigrationPreviewDto {
    MigrationPreviewDto {
        source_schema_version: p.source_schema_version,
        source_digest: p.source_digest.clone(),
        preview_digest: String::new(),
        confirm_token: String::new(),
        deleted_details: p
            .deleted_details
            .iter()
            .map(|d| DeletedDetailDto {
                id: d.id,
                book_name: d.book_name.clone(),
                time_ms: d.time_ms,
                detail_type: d.detail_type,
                amount_cents: d.amount_cents,
                currency_id: d.currency_id,
                currency_name: d.currency_name.clone(),
                currency_amount_cents: d.currency_amount_cents,
                account_name: d.account_name.clone(),
                target_account_name: d.target_account_name.clone(),
                group_name: d.group_name.clone(),
                category_name: d.category_name.clone(),
                remark: d.remark.clone(),
                share_summary: d.share_summary.clone(),
                reason_code: d.reason_code.clone(),
            })
            .collect(),
        deleted_live_count: p.deleted_live_count,
        deleted_recycle_count: p.deleted_recycle_count,
        remaining_details_count: p.remaining_details_count,
        remaining_amount_sum: p.remaining_amount_sum,
        source_details_count: p.source_details_count,
        source_amount_sum: p.source_amount_sum,
        tags_removed_count: p.tags_removed_count,
        shops_removed_count: p.shops_removed_count,
        tag_groups_removed_count: p.tag_groups_removed_count,
        shop_groups_removed_count: p.shop_groups_removed_count,
        detail_tags_removed_count: p.detail_tags_removed_count,
        details_with_shop_cleared_count: p.details_with_shop_cleared_count,
        budget_items_cleaned: p.budget_items_cleaned.clone(),
        saved_filters_cleaned_count: p.saved_filters_cleaned_count,
        templates_cleaned_count: p.templates_cleaned_count,
        auto_maps_removed_count: p.auto_maps_removed_count,
        loan_counterparties_normalized_count: p.loan_counterparties_normalized_count,
        loan_counterparties_cleared_count: p.loan_counterparties_cleared_count,
        single_default_normalized_count: p.single_default_normalized_count,
        combo_groups_split_cleared_count: p.combo_groups_split_cleared_count,
        deleted_with_photos_count: p.deleted_with_photos_count,
        combo_split_details: p
            .combo_split_details
            .iter()
            .map(|d| ComboSplitDetailDto {
                id: d.id,
                book_name: d.book_name.clone(),
                time_ms: d.time_ms,
                detail_type: d.detail_type,
                amount_cents: d.amount_cents,
                currency_id: d.currency_id,
                currency_name: d.currency_name.clone(),
                currency_amount_cents: d.currency_amount_cents,
                account_name: d.account_name.clone(),
                target_account_name: d.target_account_name.clone(),
                group_name: d.group_name.clone(),
                category_name: d.category_name.clone(),
                remark: d.remark.clone(),
                combo_group_id: d.combo_group_id,
                combo_name: d.combo_name.clone(),
                counterparty_member_id: d.counterparty_member_id,
                counterparty_member_name: d.counterparty_member_name.clone(),
                counterparty_member_deleted: d.counterparty_member_deleted,
            })
            .collect(),
        cleanup_items: p
            .cleanup_items
            .iter()
            .map(|i| MigrationCleanupItemDto {
                kind: i.kind.clone(),
                count: i.count,
                amount_cents: i.amount_cents,
                names: i.names.clone(),
            })
            .collect(),
        has_changes: p.has_changes,
        announcement_required: p.announcement_required,
    }
}

pub(crate) fn migration_err(code: &str, msg: &str) -> BridgeError {
    BridgeError {
        message: format!("MIGRATION_ERR:{code}: {msg}"),
    }
}

pub(crate) fn sidecar_path(db_path: &std::path::Path) -> std::path::PathBuf {
    rstar_storage::backup::migration_sidecar_path(db_path)
}

pub(crate) fn sidecar_to_json(sc: &PendingSidecar) -> String {
    use rstar_storage::legacy_v12::Json;
    Json::Obj(vec![
        ("version".into(), Json::Int(1)),
        (
            "original_schema_version".into(),
            Json::Int(i64::from(sc.expected.original_schema_version)),
        ),
        (
            "migrated_shape_version".into(),
            Json::Int(i64::from(sc.expected.migrated_shape_version)),
        ),
        (
            "source_snapshot_digest".into(),
            Json::Str(sc.expected.source_snapshot_digest.clone()),
        ),
        (
            "logical_state_digest".into(),
            Json::Str(sc.expected.logical_state_digest.clone()),
        ),
        (
            "expected_deleted_ids".into(),
            Json::Arr(
                sc.expected
                    .expected_deleted_ids
                    .iter()
                    .map(|v| Json::Int(*v))
                    .collect(),
            ),
        ),
        (
            "preview_digest".into(),
            Json::Str(sc.preview_digest.clone()),
        ),
        ("confirm_token".into(), Json::Str(sc.confirm_token.clone())),
    ])
    .to_json_string()
}

pub(crate) fn sidecar_from_json(text: &str) -> Option<PendingSidecar> {
    let j = rstar_storage::legacy_v12::parse_json(text)?;
    let ids = j.get("expected_deleted_ids")?.as_array()?;
    let mut expected_deleted_ids = Vec::with_capacity(ids.len());
    for v in ids {
        expected_deleted_ids.push(v.as_i64()?);
    }
    Some(PendingSidecar {
        expected: rstar_storage::migrate::MigrationExpectation {
            original_schema_version: i32::try_from(j.get("original_schema_version")?.as_i64()?)
                .ok()?,
            migrated_shape_version: i32::try_from(j.get("migrated_shape_version")?.as_i64()?)
                .ok()?,
            source_snapshot_digest: j.get("source_snapshot_digest")?.as_str()?.to_string(),
            logical_state_digest: j.get("logical_state_digest")?.as_str()?.to_string(),
            expected_deleted_ids,
        },
        preview_digest: j.get("preview_digest")?.as_str()?.to_string(),
        confirm_token: j.get("confirm_token")?.as_str()?.to_string(),
    })
}

pub(crate) fn read_sidecar(path: &std::path::Path) -> Option<PendingSidecar> {
    std::fs::read_to_string(path)
        .ok()
        .and_then(|t| sidecar_from_json(&t))
}

pub(crate) fn write_sidecar(
    path: &std::path::Path,
    sc: &PendingSidecar,
) -> Result<(), BridgeError> {
    let dir = path.parent().unwrap_or_else(|| std::path::Path::new("."));
    std::fs::create_dir_all(dir).map_err(|e| BridgeError {
        message: format!("创建迁移 sidecar 目录失败: {e}"),
    })?;
    let tmp = path.with_extension("json.tmp");
    std::fs::write(&tmp, sidecar_to_json(sc)).map_err(|e| BridgeError {
        message: format!("写入迁移 sidecar 失败: {e}"),
    })?;
    std::fs::rename(&tmp, path).map_err(|e| BridgeError {
        message: format!("替换迁移 sidecar 失败: {e}"),
    })?;
    Ok(())
}

pub(crate) fn live_migration_preview(
    db_path: &std::path::Path,
) -> Result<LiveMigrationPreview, BridgeError> {
    // Android 应用进程无法写 env temp_dir；预览快照与迁移沙箱放在数据库同目录工作区，
    // RAII 守卫在成功或任意失败路径都会递归清理。
    let workspace =
        crate::temp_workspace::TempWorkspace::create_for_db_path(db_path, "rstar-v12-preview")
            .map_err(|err| BridgeError::from(StorageError::Io(err)))?;
    let tmp = workspace.path();
    let result = (|| -> Result<LiveMigrationPreview, StorageError> {
        let (snap, digest) = rstar_storage::backup::create_preview_snapshot(db_path, tmp)?;
        let insp = rstar_storage::backup::inspect_legacy_snapshot(&snap, &tmp.join("sandbox"))?;
        let mut preview = insp.migration_preview.ok_or_else(|| {
            StorageError::Invalid("MIGRATION_ERR:not_pending: 数据库无需迁移".into())
        })?;
        preview.source_digest = digest.clone();
        let logical = insp.logical_state_digest.unwrap_or_default();
        let deleted = insp.expected_deleted_ids;
        let version = insp.original_schema_version;
        let target_bind = db_path.to_string_lossy().to_string();
        let preview_digest = rstar_storage::restore_bundle::preview_digest_for(
            "live_migration",
            &digest,
            version,
            &logical,
            &deleted,
        );
        let confirm_token = rstar_storage::restore_bundle::confirm_token_for(
            "live_migration",
            &digest,
            version,
            &logical,
            &deleted,
            "",
            &target_bind,
        );
        let expected = if version == 12 {
            rstar_storage::migrate::MigrationExpectation::new_v12_to_v13(digest, logical)
        } else {
            rstar_storage::migrate::MigrationExpectation::new(version, digest, logical, deleted)
        };
        Ok(LiveMigrationPreview {
            preview,
            expected,
            preview_digest,
            confirm_token,
        })
    })();
    drop(workspace);
    result.map_err(BridgeError::from)
}

pub(crate) fn migrate_live_db(
    db_path: &std::path::Path,
    lp: &LiveMigrationPreview,
    now_ms: i64,
) -> Result<(), BridgeError> {
    let dir = db_path.parent().ok_or_else(|| BridgeError {
        message: "主库路径缺少父目录".into(),
    })?;
    let safety = {
        let conn = Connection::open(db_path).map_err(BridgeError::from)?;
        if lp.expected.original_schema_version == 12 {
            rstar_storage::backup::create_v13_safety_copy(&conn, dir, now_ms)
                .map_err(BridgeError::from)?
        } else {
            rstar_storage::backup::create_v12_safety_copy(&conn, dir, now_ms)
                .map_err(BridgeError::from)?
        }
    };
    let result = (|| -> Result<(), StorageError> {
        let conn = rstar_storage::open_confirmed_migration(db_path)?;
        rstar_storage::migrate::migrate_candidate_with_expected(&conn, &lp.expected)?;
        rstar_storage::backup::validate_open_connection(&conn)?;
        Ok(())
    })();
    if let Err(e) = result {
        let _ = std::fs::remove_file(&safety);
        return Err(BridgeError::from(e));
    }
    Ok(())
}

/// 写门内公共复验（v12 静默升级与 1..=11 零变更静默升级共用，ADR-0086）。
///
/// 在已持有 `recovery_gate::enter("schema_v13")` 的前提下，依次检查：
/// 1) 无 pending db-swap journal；
/// 2) 无 `.rollback-incomplete` sidecar；
/// 3) 无 `rescue_blocked` 状态；
/// 4) 重新 `peek_version`，返回当前最新 schema 版本号。
pub(crate) fn recheck_schema_v13_guards(
    db_path: &std::path::Path,
    rules_dir: &std::path::Path,
) -> Result<i32, BridgeError> {
    if rstar_storage::backup::has_pending_db_swap_journal(db_path) {
        return Err(rescue_err(
            "corrupt_candidate",
            "检测到未完成的换库日志，已中止 v13 升级，请先完成恢复/救援",
        ));
    }
    if rstar_storage::restore_bundle::rollback_incomplete_marker_present(rules_dir) {
        return Err(rescue_err(
            "rollback_incomplete",
            "规则回滚不完整，已中止 v13 升级，请使用安全副本救援",
        ));
    }
    if crate::subscription::rescue_blocked() {
        return Err(rescue_err(
            "rules_rescue_blocked",
            "规则状态待救援，已中止 v13 升级，请先完成救援",
        ));
    }
    rstar_storage::peek_version(db_path).map_err(BridgeError::from)
}

/// 在已持有写门的前提下执行 v12 → v13 单事务结构升级并生成 safety copy。
pub(crate) fn run_v12_to_v13_upgrade_body(
    db_path: &std::path::Path,
    now_ms: i64,
) -> Result<(), BridgeError> {
    let dir = db_path.parent().ok_or_else(|| BridgeError {
        message: "主库路径缺少父目录".into(),
    })?;
    let safety = {
        let conn = Connection::open(db_path).map_err(BridgeError::from)?;
        rstar_storage::backup::create_v13_safety_copy(&conn, dir, now_ms)
            .map_err(BridgeError::from)?
    };
    let result = (|| -> Result<(), StorageError> {
        let conn = rstar_storage::open_confirmed_migration(db_path)?;
        conn.execute_batch("PRAGMA foreign_keys = OFF;")?;
        let tx_res = (|| -> Result<(), StorageError> {
            conn.execute_batch("BEGIN IMMEDIATE;")?;
            let inner = (|| -> Result<(), StorageError> {
                rstar_storage::migrate::migrate_v13_in_tx(&conn)?;
                rstar_storage::backup::validate_open_connection(&conn)?;
                Ok(())
            })();
            match inner {
                Ok(()) => {
                    if let Err(e) = conn.execute_batch("COMMIT;") {
                        let _ = conn.execute_batch("ROLLBACK;");
                        return Err(e.into());
                    }
                    Ok(())
                }
                Err(e) => {
                    let _ = conn.execute_batch("ROLLBACK;");
                    Err(e)
                }
            }
        })();
        let _ = conn.execute_batch("PRAGMA foreign_keys = ON;");
        tx_res
    })();
    if let Err(e) = result {
        let _ = std::fs::remove_file(&safety);
        return Err(BridgeError::from(e));
    }
    Ok(())
}

/// 进入写门、二次复验并静默执行 v12 → v13 升级，返回写门守卫供调用方持有至连接安装完成。
pub(crate) fn silent_upgrade_v12_to_v13_holding_guard(
    db_path: &std::path::Path,
    rules_dir: &std::path::Path,
    now_ms: i64,
) -> Result<(crate::recovery_gate::RecoveryGuard, bool), BridgeError> {
    let write_gate = crate::recovery_gate::enter("schema_v13")?;
    let version = recheck_schema_v13_guards(db_path, rules_dir)?;
    match version {
        13 => return Ok((write_gate, false)),
        12 => {}
        1..=11 => {
            return Err(migration_err(
                "pending",
                "数据库待确认迁移，已中止 v13 升级",
            ));
        }
        v if v > rstar_storage::migrate::SCHEMA_VERSION => {
            return Err(BridgeError {
                message: format!(
                    "MIGRATION_ERR:future_version: 数据库版本 {v} 高于当前支持的 {}",
                    rstar_storage::migrate::SCHEMA_VERSION
                ),
            });
        }
        v => {
            return Err(migration_err(
                "invalid_target",
                &format!("v13 升级仅接受版本 12，当前 {v}"),
            ));
        }
    }
    run_v12_to_v13_upgrade_body(db_path, now_ms)?;
    Ok((write_gate, true))
}

/// 进入写门、二次复验并静默执行 1..=11 零变更升级（或接续并发到达的 v12 升级）。
///
/// 返回写门守卫供 `open_db` 持有至连接安装与快照重建完成。
pub(crate) fn silent_upgrade_zero_change_holding_guard(
    db_path: &std::path::Path,
    rules_dir: &std::path::Path,
    now_ms: i64,
) -> Result<crate::recovery_gate::RecoveryGuard, BridgeError> {
    let write_gate = crate::recovery_gate::enter("schema_v13")?;
    let version = recheck_schema_v13_guards(db_path, rules_dir)?;
    match version {
        13 => {}
        12 => {
            run_v12_to_v13_upgrade_body(db_path, now_ms)?;
        }
        1..=11 => {
            let lp_now = live_migration_preview(db_path)?;
            if lp_now.preview.has_changes || lp_now.preview.announcement_required {
                return Err(migration_err(
                    "pending",
                    "数据库在迁移前发生变化，需用户确认后迁移",
                ));
            }
            migrate_live_db(db_path, &lp_now, now_ms)?;
        }
        v if v > rstar_storage::migrate::SCHEMA_VERSION => {
            return Err(BridgeError {
                message: format!(
                    "MIGRATION_ERR:future_version: 数据库版本 {v} 高于当前支持的 {}",
                    rstar_storage::migrate::SCHEMA_VERSION
                ),
            });
        }
        v => {
            return Err(migration_err(
                "invalid_target",
                &format!("零变更升级仅接受版本 1..=12，当前 {v}"),
            ));
        }
    }
    Ok(write_gate)
}

/// 供 `rescue` 模块在已持有写门的前提下释放全局连接与路径（A17）。
pub(crate) fn close_global_conn_for_rescue() {
    {
        let mut guard = CONN.lock().unwrap_or_else(|p| p.into_inner());
        *guard = None;
    }
    {
        let mut pg = DB_PATH.lock().unwrap_or_else(|p| p.into_inner());
        *pg = None;
    }
    *PENDING_MIGRATION.lock().unwrap_or_else(|p| p.into_inner()) = None;
}

/// 供 `rescue` 模块在换入并验证候选库后安装全局连接（A17）。
pub(crate) fn install_rescued_connection(
    path: std::path::PathBuf,
    conn: Connection,
) -> Result<AppInfo, BridgeError> {
    let _ = std::fs::remove_file(sidecar_path(&path));
    *PENDING_MIGRATION.lock().unwrap_or_else(|p| p.into_inner()) = None;
    seed_if_empty(&conn).map_err(|e| BridgeError {
        message: format!("建账种子写入失败: {e}"),
    })?;
    install_open_connection(path, conn)
}

/// 扫描数据库救援候选（A17 / ADR-0087；响应脱敏不含绝对路径）。
pub(crate) fn inspect_db_rescue(dir: String) -> Result<DbRescueInfoDto, BridgeError> {
    crate::rescue::inspect_db_rescue(dir)
}

/// 只读校验救援候选并签发确认令牌（A17 / ADR-0087）。
pub(crate) fn verify_rescue_candidate(
    dir: String,
    candidate_id: String,
) -> Result<RescueVerifyDto, BridgeError> {
    crate::rescue::verify_rescue_candidate(dir, candidate_id)
}

/// 在写门内原子提交数据库救援；失败自动还原损坏原现场（A17 / ADR-0087）。
pub(crate) fn commit_db_rescue(
    dir: String,
    candidate_id: String,
    confirm_token: String,
) -> Result<AppInfo, BridgeError> {
    crate::rescue::commit_db_rescue(dir, candidate_id, confirm_token)
}

/// 清理救援现场：仅在成功恢复确认后或显式二次放弃确认时允许（A17 / ADR-0087）。
pub(crate) fn discard_db_rescue_artifacts(
    dir: String,
    confirm_token: String,
) -> Result<(), BridgeError> {
    crate::rescue::discard_db_rescue_artifacts(dir, confirm_token)
}

pub(crate) fn rescue_err(code: &str, msg: &str) -> BridgeError {
    BridgeError {
        message: format!("RESCUE_ERR:{code}: {msg}"),
    }
}

/// 规范化来自 storage 层的救援错误：剥离 `StorageError::Invalid` 的「非法数据: 」
/// 展示前缀，保证 `BridgeError.message` 始终以稳定 `RESCUE_ERR:<code>:` 开头。
pub(crate) fn normalize_rescue_storage_error(e: StorageError) -> BridgeError {
    let raw = e.to_string();
    let stripped = raw.strip_prefix("非法数据: ").unwrap_or(&raw);
    if let Some(idx) = stripped.find("RESCUE_ERR:") {
        return BridgeError {
            message: stripped[idx..].to_string(),
        };
    }
    BridgeError::from(e)
}

pub(crate) fn pending_app_info(db_path: &std::path::Path) -> Result<AppInfo, BridgeError> {
    let conn = Connection::open_with_flags(db_path, rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY)
        .map_err(BridgeError::from)?;
    // 仅查询 v1~v10 稳定列，避免旧库缺少 v11+ 列（如 currency_audit）导致升级门崩溃。
    let saved_id = conn
        .query_row(
            "SELECT value FROM configs WHERE key = ?1",
            [CONFIG_CURRENT_BOOK],
            |r| r.get::<_, String>(0),
        )
        .ok()
        .and_then(|s| s.trim().parse::<i64>().ok());
    let read_book = |id: i64| {
        conn.query_row(
            "SELECT id, name, currency_id, month_start FROM books WHERE id = ?1 AND deleted = 0",
            [id],
            |r| {
                Ok((
                    r.get::<_, i64>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, i64>(2)?,
                    r.get::<_, i64>(3)?,
                ))
            },
        )
        .ok()
    };
    let book = saved_id
        .and_then(read_book)
        .or_else(|| {
            conn.query_row(
                "SELECT id, name, currency_id, month_start FROM books WHERE deleted = 0 ORDER BY sort, id LIMIT 1",
                [],
                |r| {
                    Ok((
                        r.get::<_, i64>(0)?,
                        r.get::<_, String>(1)?,
                        r.get::<_, i64>(2)?,
                        r.get::<_, i64>(3)?,
                    ))
                },
            )
            .ok()
        })
        .unwrap_or((DEFAULT_BOOK_ID, String::new(), 0, 1));
    Ok(AppInfo {
        book_id: book.0,
        book_name: book.1,
        currency_id: book.2,
        month_start: book.3.max(1),
        display_currency_code: "CNY".into(),
        display_currency_symbol: "¥".into(),
        display_currency_decimals: 2,
        currency_audit: 0,
        legacy_audit_read_only: false,
        pending_migration: true,
    })
}

pub(crate) fn install_open_connection(
    path: std::path::PathBuf,
    conn: Connection,
) -> Result<AppInfo, BridgeError> {
    seed::ensure_preset_currencies(&conn)?;
    // v1.91 存量待报销曾被旧口径扣进余额：首开按现行挂账口径幂等对账，
    // 只重算有待报销支出的账户且不动 opening_balance_cents。
    AccountRepo::reconcile_pending_reimburse_balances(&conn)?;
    // A15: 幂等迁移旧全局 create_default_account → create_default_account_<book_id>
    if let Err(e) = crate::auto::migrate_default_account_per_book(&conn) {
        log::warn!("A15 default account migration skipped: {e}");
    }
    {
        let mut path_guard = DB_PATH.lock().unwrap_or_else(|poisoned| {
            eprintln!("[rstar] DB_PATH mutex poisoned，恢复路径（上一个持有者 panic）");
            poisoned.into_inner()
        });
        *path_guard = Some(path);
    }
    let mut guard = CONN.lock().unwrap_or_else(|poisoned| {
        eprintln!("[rstar] CONN mutex poisoned，恢复连接（上一个持有者 panic）");
        poisoned.into_inner()
    });
    *guard = Some(conn);
    *PENDING_MIGRATION.lock().unwrap_or_else(|p| p.into_inner()) = None;
    let info = app_info_of(guard.as_ref().ok_or_else(|| BridgeError {
        message: "数据库未打开：请先调用 open_db".into(),
    })?)?;
    drop(guard);
    Ok(info)
}

/// 查询迁移预览（仅 pending；v13/非 pending 固定 `MIGRATION_ERR:not_pending:`）。
pub(crate) fn get_migration_preview(dir: String) -> Result<MigrationPreviewDto, BridgeError> {
    let db_path = std::path::Path::new(&dir).join("ledger.db");
    let version = rstar_storage::peek_version(&db_path).map_err(BridgeError::from)?;
    if !(1..=12).contains(&version) {
        return Err(migration_err("not_pending", "当前没有待确认的迁移"));
    }
    let lp = live_migration_preview(&db_path)?;
    let sc = PendingSidecar {
        expected: lp.expected.clone(),
        preview_digest: lp.preview_digest.clone(),
        confirm_token: lp.confirm_token.clone(),
    };
    let sp = sidecar_path(&db_path);
    if read_sidecar(&sp).as_ref() != Some(&sc) {
        write_sidecar(&sp, &sc)?;
    }
    let mut dto = preview_dto_from(&lp.preview);
    dto.preview_digest = lp.preview_digest;
    dto.confirm_token = lp.confirm_token;
    Ok(dto)
}

/// 确认并执行待确认迁移（服务端 token + 摘要绑定；失败回滚且删除本次 safety）。
pub(crate) fn confirm_migration(
    dir: String,
    confirm_token: String,
) -> Result<AppInfo, BridgeError> {
    let db_path = std::path::Path::new(&dir).join("ledger.db");
    let version = rstar_storage::peek_version(&db_path).map_err(BridgeError::from)?;
    if !(1..=12).contains(&version) {
        return Err(migration_err("not_pending", "当前没有待确认的迁移"));
    }
    let _gate = crate::recovery_gate::enter("migration_confirm")?;
    let lp = live_migration_preview(&db_path)?;
    let sp = sidecar_path(&db_path);
    let sidecar = read_sidecar(&sp);
    match sidecar {
        Some(sc) => {
            let state_changed =
                sc.expected != lp.expected || sc.preview_digest != lp.preview_digest;
            if state_changed {
                if confirm_token == sc.confirm_token {
                    return Err(BridgeError::from(StorageError::PreviewChanged));
                }
                return Err(migration_err(
                    "preview_changed",
                    "迁移预览已变化，请重新预览",
                ));
            }
            if confirm_token.trim().is_empty() || confirm_token != sc.confirm_token {
                return Err(migration_err(
                    "confirmation_required",
                    "缺少或无效的确认令牌",
                ));
            }
            if confirm_token != lp.confirm_token {
                return Err(BridgeError::from(StorageError::PreviewChanged));
            }
        }
        None => {
            if confirm_token.trim().is_empty() {
                return Err(migration_err(
                    "confirmation_required",
                    "缺少或无效的确认令牌",
                ));
            }
            if confirm_token != lp.confirm_token {
                return Err(migration_err(
                    "confirmation_required",
                    "缺少或无效的确认令牌",
                ));
            }
        }
    }
    migrate_live_db(&db_path, &lp, wall_clock_ms())?;
    let _ = std::fs::remove_file(&sp);
    let conn = open_db_file(&db_path).map_err(BridgeError::from)?;
    seed_if_empty(&conn).map_err(|e| BridgeError {
        message: format!("建账种子写入失败: {e}"),
    })?;
    install_open_connection(db_path, conn)
}

pub(crate) fn recover_restore_on_open(
    db_path: &std::path::Path,
    photo_root: &std::path::Path,
    rules_dir: &std::path::Path,
    marker_present_before: bool,
    rules_blocked_before: bool,
) -> Result<rstar_storage::restore_bundle::RecoveryOutcome, BridgeError> {
    let open_for_recovery = |p: &std::path::Path| -> Result<Connection, StorageError> {
        let version = rstar_storage::peek_version(p)?;
        if (1..=12).contains(&version) {
            // 只读校验旧库完整性与外键，不触发迁移确认前的任何写入。
            let flags = rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY
                | rusqlite::OpenFlags::SQLITE_OPEN_NO_MUTEX;
            let conn = Connection::open_with_flags(p, flags)?;
            rstar_storage::apply_pragmas(&conn, false)?;
            Ok(conn)
        } else {
            open_db_file(p)
        }
    };
    match rstar_storage::restore_bundle::recover_pending_restore_status(
        db_path,
        photo_root,
        Some(rules_dir),
        open_for_recovery,
    ) {
        Ok(outcome) => {
            let marker_now = outcome.rescue_blocked
                || marker_present_before
                || rstar_storage::restore_bundle::rollback_incomplete_marker_present(rules_dir);
            let rules_blocked_now = rules_blocked_before || crate::subscription::rescue_blocked();
            if marker_now || rules_blocked_now {
                crate::subscription::mark_rescue_blocked(rules_dir);
                let code = if marker_now {
                    "rollback_incomplete"
                } else {
                    "rules_rescue_blocked"
                };
                return Err(rescue_err(
                    code,
                    "规则回滚不完整，请使用安全副本救援并停止写入",
                ));
            }
            Ok(outcome)
        }
        Err(e) => {
            let raw = e.to_string();
            let stripped = raw.strip_prefix("非法数据: ").unwrap_or(&raw);
            let marker_related = marker_present_before
                || rstar_storage::restore_bundle::rollback_incomplete_marker_present(rules_dir)
                || stripped.contains("rollback_incomplete")
                || stripped.contains("rules_");
            let rules_blocked_now = rules_blocked_before || crate::subscription::rescue_blocked();
            if marker_related || rules_blocked_now {
                crate::subscription::mark_rescue_blocked(rules_dir);
                let _ = rstar_storage::restore_bundle::write_rollback_incomplete_marker(
                    rules_dir,
                    "open_db",
                    wall_clock_ms(),
                );
                let message = if let Some(idx) = stripped.find("RESCUE_ERR:") {
                    stripped[idx..].to_string()
                } else if let Some(idx) = stripped.find("rollback_incomplete") {
                    format!("RESCUE_ERR:{}", &stripped[idx..])
                } else if marker_related {
                    format!("RESCUE_ERR:rollback_incomplete: {stripped}")
                } else {
                    format!("RESCUE_ERR:rules_rescue_blocked: {stripped}")
                };
                return Err(BridgeError { message });
            }
            Err(e.into())
        }
    }
}

pub(crate) fn rebuild_snapshot_after_recovery(
    rules_dir: &std::path::Path,
    outcome: rstar_storage::restore_bundle::RulesRestoreOutcome,
) -> Result<(), BridgeError> {
    use rstar_storage::restore_bundle::RulesRestoreOutcome;
    if !matches!(
        outcome,
        RulesRestoreOutcome::Committed | RulesRestoreOutcome::RolledBack
    ) {
        return Ok(());
    }
    let marker_now = rstar_storage::restore_bundle::rollback_incomplete_marker_present(rules_dir);
    if marker_now || crate::subscription::rescue_blocked() {
        crate::subscription::mark_rescue_blocked(rules_dir);
        let code = if marker_now {
            "rollback_incomplete"
        } else {
            "rules_rescue_blocked"
        };
        return Err(rescue_err(
            code,
            "规则回滚不完整，请使用安全副本救援并停止写入",
        ));
    }
    if let Err(e) = crate::subscription::reload_subscriptions_locked(rules_dir) {
        crate::subscription::invalidate_for_recovery(rules_dir, "rebuild");
        return Err(BridgeError {
            message: format!("规则重建失败: {e}"),
        });
    }
    Ok(())
}

/// 打开（或创建）账本库：`dir/ledger.db` + 迁移 + 建账种子（幂等）+ 返回默认账本信息。
///
/// `dir` 传 Flutter 应用 files 目录（path_provider）；WP-11 固定打开默认账本 id=1
/// （多账本切换属 WP-13）。
pub(crate) fn open_db(dir: String) -> Result<AppInfo, BridgeError> {
    let _recovery = crate::recovery_gate::try_read()?;
    let dir_path = std::path::PathBuf::from(&dir);
    let rules_dir = dir_path.join("rules");
    // ADR-0082：启动时同步待救援标记（只置位；见标记则失效并移出旧快照，不扫描残 live）。
    crate::subscription::sync_marker_on_open_db(&rules_dir);
    let marker_present =
        rstar_storage::restore_bundle::rollback_incomplete_marker_present(&rules_dir);
    let rules_blocked = crate::subscription::rescue_blocked();
    let rescue_pending = marker_present || rules_blocked;
    let path = dir_path.join("ledger.db");
    let pending_now = PENDING_MIGRATION
        .lock()
        .unwrap_or_else(|p| p.into_inner())
        .is_some();
    // 快路径：同一路径且连接仍在 → 直接返回当前账本信息（仅非 pending、无待救援）。
    if !pending_now && !rescue_pending {
        let same_path = DB_PATH
            .lock()
            .unwrap_or_else(|poisoned| {
                eprintln!("[rstar] DB_PATH mutex poisoned，恢复路径（上一个持有者 panic）");
                poisoned.into_inner()
            })
            .as_ref()
            .is_some_and(|p| p == &path);
        if same_path {
            let has_conn = CONN
                .lock()
                .unwrap_or_else(|poisoned| {
                    eprintln!("[rstar] CONN mutex poisoned，恢复连接（上一个持有者 panic）");
                    poisoned.into_inner()
                })
                .is_some();
            if has_conn {
                return with_conn(|conn| {
                    seed::ensure_preset_currencies(conn)?;
                    app_info_of(conn)
                });
            }
        }
    }
    // 启动收敛必须先于 peek_version：换库空窗崩溃后主库可能暂时缺席或处于损坏态，
    // 先收敛再分派版本，避免误走 open_new 覆盖/报错。
    let swapped = rstar_storage::backup::recover_pending_db_swap(&path)
        .map_err(normalize_rescue_storage_error)?;
    let photo_root = dir_path.join("rstar-photos");
    let recovery = recover_restore_on_open(
        &path,
        &photo_root,
        &rules_dir,
        marker_present,
        rules_blocked,
    )?;
    let version = rstar_storage::peek_version(&path).map_err(BridgeError::from)?;
    match version {
        1..=11 => {
            let lp = live_migration_preview(&path)?;
            if !lp.preview.has_changes && !lp.preview.announcement_required {
                // 先释放入口读门再拿写门并二次复验（绝不自锁；写门持有至连接安装与快照重建完成）。
                drop(_recovery);
                let _write_gate =
                    silent_upgrade_zero_change_holding_guard(&path, &rules_dir, wall_clock_ms())?;
                let _ = std::fs::remove_file(sidecar_path(&path));
                *PENDING_MIGRATION.lock().unwrap_or_else(|p| p.into_inner()) = None;
                if swapped || recovery.recovered {
                    rstar_storage::photo_sync::bump_db_epoch(
                        &path,
                        "startup_recovery",
                        wall_clock_ms(),
                    )
                    .map_err(BridgeError::from)?;
                }
                let conn = open_db_file(&path).map_err(BridgeError::from)?;
                seed_if_empty(&conn).map_err(|e| BridgeError {
                    message: format!("建账种子写入失败: {e}"),
                })?;
                let info = install_open_connection(path, conn)?;
                rebuild_snapshot_after_recovery(&rules_dir, recovery.rules_outcome)?;
                return Ok(info);
            }
            if swapped || recovery.recovered {
                rstar_storage::photo_sync::bump_db_epoch(
                    &path,
                    "startup_recovery",
                    wall_clock_ms(),
                )
                .map_err(BridgeError::from)?;
            }
            let sc = PendingSidecar {
                expected: lp.expected,
                preview_digest: lp.preview_digest,
                confirm_token: lp.confirm_token,
            };
            write_sidecar(&sidecar_path(&path), &sc)?;
            // 关闭现有连接（若有）并进入 pending：业务 API 由 pending 闸门拒绝。
            {
                let mut guard = CONN.lock().unwrap_or_else(|poisoned| {
                    eprintln!("[rstar] CONN mutex poisoned，恢复连接（上一个持有者 panic）");
                    poisoned.into_inner()
                });
                *guard = None;
            }
            {
                let mut g = DB_PATH.lock().unwrap_or_else(|poisoned| {
                    eprintln!("[rstar] DB_PATH mutex poisoned，恢复路径（上一个持有者 panic）");
                    poisoned.into_inner()
                });
                *g = None;
            }
            let key = path.canonicalize().unwrap_or_else(|_| path.clone());
            *PENDING_MIGRATION.lock().unwrap_or_else(|p| p.into_inner()) = Some(key);
            // 规则快照重建仅读写 rules 目录，不依赖 v12 表；必须在 pending 路径一并执行，
            // 否则 confirm_migration 之后恢复日志已消失，快照重建会永久丢失。
            rebuild_snapshot_after_recovery(&rules_dir, recovery.rules_outcome)?;
            pending_app_info(&path)
        }
        v if v > rstar_storage::migrate::SCHEMA_VERSION => Err(BridgeError {
            message: format!(
                "MIGRATION_ERR:future_version: 数据库版本 {v} 高于当前支持的 {}",
                rstar_storage::migrate::SCHEMA_VERSION
            ),
        }),
        12 => {
            // 先显式释放入口读门，再获取写门并二次复验；写门持有至连接安装与快照重建完成。
            drop(_recovery);
            let (_write_gate, _upgraded) =
                silent_upgrade_v12_to_v13_holding_guard(&path, &rules_dir, wall_clock_ms())?;
            let _ = std::fs::remove_file(sidecar_path(&path));
            *PENDING_MIGRATION.lock().unwrap_or_else(|p| p.into_inner()) = None;
            if swapped || recovery.recovered {
                rstar_storage::photo_sync::bump_db_epoch(
                    &path,
                    "startup_recovery",
                    wall_clock_ms(),
                )
                .map_err(BridgeError::from)?;
            }
            let conn = open_db_file(&path).map_err(BridgeError::from)?;
            seed_if_empty(&conn).map_err(|e| BridgeError {
                message: format!("建账种子写入失败: {e}"),
            })?;
            let info = install_open_connection(path, conn)?;
            rebuild_snapshot_after_recovery(&rules_dir, recovery.rules_outcome)?;
            Ok(info)
        }
        13 => {
            // stale sidecar 清理。
            let _ = std::fs::remove_file(sidecar_path(&path));
            *PENDING_MIGRATION.lock().unwrap_or_else(|p| p.into_inner()) = None;
            if swapped || recovery.recovered {
                rstar_storage::photo_sync::bump_db_epoch(
                    &path,
                    "startup_recovery",
                    wall_clock_ms(),
                )
                .map_err(BridgeError::from)?;
            }
            let conn = open_db_file(&path).map_err(BridgeError::from)?;
            seed_if_empty(&conn).map_err(|e| BridgeError {
                message: format!("建账种子写入失败: {e}"),
            })?;
            let info = install_open_connection(path, conn)?;
            rebuild_snapshot_after_recovery(&rules_dir, recovery.rules_outcome)?;
            Ok(info)
        }
        _ => {
            if swapped || recovery.recovered {
                rstar_storage::photo_sync::bump_db_epoch(
                    &path,
                    "startup_recovery",
                    wall_clock_ms(),
                )
                .map_err(BridgeError::from)?;
            }
            let conn = rstar_storage::open_new(&path).map_err(BridgeError::from)?;
            seed_if_empty(&conn).map_err(|e| BridgeError {
                message: format!("建账种子写入失败: {e}"),
            })?;
            let info = install_open_connection(path, conn)?;
            rebuild_snapshot_after_recovery(&rules_dir, recovery.rules_outcome)?;
            Ok(info)
        }
    }
}

/// 只在**空库**写默认种子。
///
/// `seed_default_data` 的旧判据是“id=1 的账本是否存在”：导入/恢复后的库若
/// 来源没有 id=1（例如小星账本 7/9），下次启动会额外插入「日常账本」和默认
/// 分类/账户，破坏“整库替换”语义。这里改为按 books 是否为空判断。
pub(crate) fn seed_if_empty(conn: &Connection) -> Result<(), StorageError> {
    let books: i64 = conn.query_row("SELECT COUNT(*) FROM books", [], |r| r.get(0))?;
    if books == 0 {
        seed::seed_default_data(conn)?;
    }
    Ok(())
}

/// 读取「隐藏系统明细」开关（`1`/`true` 视为开；缺失/非法按关）。
pub(crate) fn hide_system_bills(conn: &Connection) -> bool {
    ConfigRepo::new(conn)
        .get(CONFIG_HIDE_SYSTEM_BILLS)
        .ok()
        .flatten()
        .is_some_and(|v| v == "1" || v.eq_ignore_ascii_case("true"))
}
