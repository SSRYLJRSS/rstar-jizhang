//! `api_impl::backup` — 由 `api.rs` 薄转发调用；公开 DTO/签名见 [`crate::api`]。

use super::core::with_writable_book_resolved_gate;
use crate::api::*;
use rstar_storage::open as open_db_file;
use rstar_storage::repo::AccountRepo;
use rstar_storage::seed;
use rstar_storage::timeutil::civil_from_days;
use rstar_storage::timeutil::DAY_MS;
use rstar_storage::StorageError;
use rusqlite::Connection;

pub(crate) fn backup_dto(info: rstar_storage::backup::BackupInfo) -> BackupFileDto {
    BackupFileDto {
        path: info.path.to_string_lossy().to_string(),
        name: info.name,
        size_bytes: info.size_bytes,
        created_ms: info.created_ms,
        detail_count: info.detail_count,
        amount_sum_cents: info.amount_sum_cents,
        schema_version: info.schema_version,
        valid: info.valid,
        legacy: info.legacy,
    }
}

/// 立即备份到 `dir`（`rstar-<时间戳>.db` + `.json` 清单）。
pub(crate) fn create_backup(
    dir: String,
    now_ms: i64,
    app_version: String,
) -> Result<BackupFileDto, BridgeError> {
    // 从读库到快照写入完成全程持读门：恢复写门期间被拒，反之亦然。
    let _recovery = crate::recovery_gate::try_read()?;
    let dir = std::path::PathBuf::from(dir);
    with_conn_locked(|conn| {
        let info = rstar_storage::backup::create_snapshot(conn, &dir, now_ms, &app_version)?;
        Ok(backup_dto(info))
    })
}

/// 列出 `dir` 内的备份（新→旧）。
pub(crate) fn list_backups(dir: String) -> Result<Vec<BackupFileDto>, BridgeError> {
    let dir = std::path::PathBuf::from(dir);
    with_conn(|_| {
        Ok(rstar_storage::backup::list_snapshots(&dir)?
            .into_iter()
            .map(backup_dto)
            .collect())
    })
}

/// 换库前预写 db-epoch：最多 3 次短退避；全失败则本次不开始恢复。
///
/// 预写在换库之前，所以不存在「库已换、epoch 没更新」的窗口；预写成功后
/// 提交失败（回滚旧库）只会让下一轮同步多做一次 rebase/只上传，方向安全。
pub(crate) fn bump_db_epoch_before_restore(
    db_path: &std::path::Path,
    reason: &str,
    now_ms: i64,
) -> Result<i64, BridgeError> {
    let mut last = String::new();
    for attempt in 0..3 {
        match rstar_storage::photo_sync::bump_db_epoch(db_path, reason, now_ms) {
            Ok(epoch) => return Ok(epoch),
            Err(e) => {
                last = e.to_string();
                if attempt < 2 {
                    std::thread::sleep(std::time::Duration::from_millis(50));
                }
            }
        }
    }
    Err(BridgeError {
        message: format!("无法更新同步纪元，本次未恢复：{last}"),
    })
}

pub(crate) fn inspect_db_candidate(
    roots: &[std::path::PathBuf],
    path: &std::path::Path,
    target: Option<(&str, &str, i64, i64)>,
) -> Result<DbRestoreInspect, BridgeError> {
    let canonical =
        rstar_storage::backup::ensure_inside_roots(roots, path).map_err(BridgeError::from)?;
    let source_digest =
        rstar_storage::backup::file_sha256(&canonical).map_err(BridgeError::from)?;
    // 临时沙箱不能依赖 env temp_dir（Android 不可写），放数据库同目录工作区并随守卫清理。
    let workspace =
        crate::temp_workspace::TempWorkspace::create_for_db_path(&canonical, "rstar-db-preview")
            .map_err(|err| BridgeError::from(StorageError::Io(err)))?;
    let tmp = workspace.path();
    let insp = rstar_storage::backup::inspect_legacy_snapshot(&canonical, &tmp.join("sandbox"));
    drop(workspace);
    let insp = insp.map_err(BridgeError::from)?;
    let (target_fp, target_digest, target_detail_count, target_book_count) = match target {
        Some((fp, d, c, b)) => (fp.to_string(), d.to_string(), c, b),
        None => (String::new(), String::new(), 0, 0),
    };
    let version = insp.original_schema_version;
    let (migration_required, preview, preview_digest, token, expected) =
        if version < rstar_storage::migrate::SCHEMA_VERSION {
            let mut preview = insp.migration_preview.clone().ok_or_else(|| BridgeError {
                message: "MIGRATION_ERR:not_pending: 无法生成迁移预览".into(),
            })?;
            preview.source_digest = source_digest.clone();
            let logical = insp.logical_state_digest.clone().unwrap_or_default();
            let deleted = insp.expected_deleted_ids.clone();
            let preview_digest = rstar_storage::restore_bundle::preview_digest_for(
                "restore_backup",
                &source_digest,
                version,
                &logical,
                &deleted,
            );
            let token = rstar_storage::restore_bundle::confirm_token_for(
                "restore_backup",
                &source_digest,
                version,
                &logical,
                &deleted,
                &target_fp,
                &target_digest,
            );
            let expected = if version == 12 {
                rstar_storage::migrate::MigrationExpectation::new_v12_to_v13(
                    source_digest.clone(),
                    logical,
                )
            } else {
                rstar_storage::migrate::MigrationExpectation::new(
                    version,
                    source_digest.clone(),
                    logical,
                    deleted,
                )
            };
            let mut preview_dto = preview_dto_from(&preview);
            preview_dto.preview_digest = preview_digest.clone();
            preview_dto.confirm_token = token.clone();
            (
                true,
                Some(preview_dto),
                preview_digest,
                Some(token),
                Some(expected),
            )
        } else {
            let preview_digest = rstar_storage::restore_bundle::preview_digest_for(
                "restore_backup",
                &source_digest,
                version,
                "",
                &[],
            );
            (false, None, preview_digest, None, None)
        };
    Ok(DbRestoreInspect {
        dto: BackupRestorePreviewDto {
            migration_required,
            schema_version: i64::from(version),
            source_digest,
            target_digest,
            preview_digest,
            confirm_token: token,
            migration_preview: preview,
            detail_count: insp.detail_count,
            amount_sum_cents: insp.amount_sum_cents,
            book_count: insp.book_count,
            current_book_id: insp.current_book_id,
            target_detail_count,
            target_book_count,
        },
        expected,
    })
}

/// 预检旧 `.db` 备份（独立沙箱；不修改原备份，不提前迁移候选）。
pub(crate) fn inspect_restore_backup(
    dirs: Vec<String>,
    path: String,
) -> Result<BackupRestorePreviewDto, BridgeError> {
    let roots: Vec<std::path::PathBuf> = dirs
        .into_iter()
        .filter(|d| !d.trim().is_empty())
        .map(std::path::PathBuf::from)
        .collect();
    if roots.is_empty() {
        return Err(BridgeError {
            message: "未提供备份目录".into(),
        });
    }
    let target = with_conn(|conn| {
        let (fp, d) = rstar_storage::restore_bundle::target_digests(conn)?;
        let detail_count: i64 =
            conn.query_row("SELECT COUNT(*) FROM details WHERE deleted = 0", [], |r| {
                r.get(0)
            })?;
        let book_count: i64 = conn.query_row("SELECT COUNT(*) FROM books", [], |r| r.get(0))?;
        Ok((fp, d, detail_count, book_count))
    })?;
    let insp = inspect_db_candidate(
        &roots,
        std::path::Path::new(&path),
        Some((&target.0, &target.1, target.2, target.3)),
    )?;
    Ok(insp.dto)
}

/// 恢复备份：确认 → 安全副本 → 候选迁移/校验 → 原子替换 → 重开复验。
pub(crate) fn restore_backup(
    dirs: Vec<String>,
    path: String,
    now_ms: i64,
    confirm_token: Option<String>,
) -> Result<AppInfo, BridgeError> {
    let roots: Vec<std::path::PathBuf> = dirs
        .into_iter()
        .filter(|d| !d.trim().is_empty())
        .map(std::path::PathBuf::from)
        .collect();
    if roots.is_empty() {
        return Err(BridgeError {
            message: "未提供备份目录".into(),
        });
    }
    if PENDING_MIGRATION
        .lock()
        .unwrap_or_else(|p| p.into_inner())
        .is_some()
    {
        return Err(migration_err("pending", "数据库待确认迁移"));
    }
    // 候选路径/文件校验先于本机连接与迁移产物：不存在/越界/损坏直接失败。
    {
        let cand = rstar_storage::backup::ensure_inside_roots(&roots, std::path::Path::new(&path))
            .map_err(BridgeError::from)?;
        rstar_storage::backup::validate_snapshot(&cand).map_err(BridgeError::from)?;
    }
    let gate = crate::recovery_gate::enter("db_restore")?;
    let safety_dir = roots[0].clone();
    let db_path = {
        let g = DB_PATH.lock().unwrap_or_else(|poisoned| {
            eprintln!("[rstar] DB_PATH mutex poisoned，恢复路径（上一个持有者 panic）");
            poisoned.into_inner()
        });
        g.clone()
            .ok_or_else(|| StorageError::Invalid("数据库未打开".into()))?
    };
    let version = rstar_storage::peek_version(&db_path).map_err(BridgeError::from)?;
    if (1..=12).contains(&version) {
        return Err(migration_err("pending", "主库待确认迁移"));
    }
    // 计算当前 source/preview/target 摘要与 token（写锁内，无 DML）。
    let insp = {
        let guard = CONN.lock().unwrap_or_else(|poisoned| {
            eprintln!("[rstar] CONN mutex poisoned，恢复连接（上一个持有者 panic）");
            poisoned.into_inner()
        });
        let conn = guard.as_ref().ok_or_else(|| BridgeError {
            message: "数据库未打开：请先调用 open_db".into(),
        })?;
        let (fp, d) =
            rstar_storage::restore_bundle::target_digests(conn).map_err(BridgeError::from)?;
        let detail_count: i64 = conn
            .query_row("SELECT COUNT(*) FROM details WHERE deleted = 0", [], |r| {
                r.get(0)
            })
            .map_err(BridgeError::from)?;
        let book_count: i64 = conn
            .query_row("SELECT COUNT(*) FROM books", [], |r| r.get(0))
            .map_err(BridgeError::from)?;
        inspect_db_candidate(
            &roots,
            std::path::Path::new(&path),
            Some((&fp, &d, detail_count, book_count)),
        )?
    };
    if insp.dto.migration_required {
        let expected_token = insp.dto.confirm_token.as_deref().unwrap_or("");
        match confirm_token.as_deref() {
            None => {
                return Err(migration_err(
                    "confirmation_required",
                    "旧备份恢复需要迁移确认令牌",
                ));
            }
            Some(t) if t.trim().is_empty() => {
                return Err(migration_err(
                    "confirmation_required",
                    "旧备份恢复需要迁移确认令牌",
                ));
            }
            Some(t) if t != expected_token => {
                if t.starts_with("restore_backup:") {
                    return Err(BridgeError::from(StorageError::PreviewChanged));
                }
                return Err(migration_err(
                    "confirmation_required",
                    "确认令牌无效或已过期",
                ));
            }
            Some(_) => {}
        }
    }
    let candidate = match rstar_storage::backup::prepare_confirmed_candidate(
        &roots,
        std::path::Path::new(&path),
        &db_path,
    ) {
        Ok(c) => c,
        Err(e) => return Err(BridgeError::from(e)),
    };
    // 1) 先为原始目标创建 safety（原子 .tmp → 校验 → rename）。
    let safety = {
        let guard = CONN.lock().unwrap_or_else(|poisoned| {
            eprintln!("[rstar] CONN mutex poisoned，恢复连接（上一个持有者 panic）");
            poisoned.into_inner()
        });
        let conn = guard.as_ref().ok_or_else(|| BridgeError {
            message: "数据库未打开：请先调用 open_db".into(),
        })?;
        match rstar_storage::backup::create_safety_copy(conn, &safety_dir, now_ms) {
            Ok(p) => p,
            Err(e) => {
                let _ = std::fs::remove_file(&candidate.work);
                return Err(BridgeError::from(e));
            }
        }
    };
    // 2) 候选迁移（失败回滚候选原版本并删除本次 safety/临时文件）。
    let migrate_result = (|| -> Result<(), StorageError> {
        if let Some(expected) = insp.expected.as_ref() {
            let conn = Connection::open(&candidate.work)?;
            rstar_storage::apply_pragmas(&conn, false)?;
            rstar_storage::migrate::migrate_candidate_with_expected(&conn, expected)?;
            rstar_storage::backup::validate_open_connection(&conn)?;
            drop(conn);
            for suffix in ["-wal", "-shm", "-journal"] {
                let _ = std::fs::remove_file(format!("{}{suffix}", candidate.work.display()));
            }
        } else {
            let conn = Connection::open(&candidate.work)?;
            let v = rstar_storage::migrate::current_version(&conn)?;
            if v != rstar_storage::migrate::SCHEMA_VERSION {
                return Err(StorageError::Invalid(format!(
                    "MIGRATION_ERR:invalid_target: 候选未处于 v{}",
                    rstar_storage::migrate::SCHEMA_VERSION
                )));
            }
            rstar_storage::backup::validate_open_connection(&conn)?;
        }
        Ok(())
    })();
    if let Err(e) = migrate_result {
        let _ = std::fs::remove_file(&safety);
        let _ = std::fs::remove_file(&candidate.work);
        for suffix in ["-wal", "-shm", "-journal"] {
            let _ = std::fs::remove_file(format!("{}{suffix}", candidate.work.display()));
        }
        return Err(match e {
            StorageError::PreviewChanged => BridgeError::from(StorageError::PreviewChanged),
            other => BridgeError::from(other),
        });
    }
    // 3) 迁移/校验通过后、实际换库前写同步 epoch。
    bump_db_epoch_before_restore(&db_path, "db_restore", now_ms)?;
    let result = {
        let mut guard = CONN.lock().unwrap_or_else(|poisoned| {
            eprintln!("[rstar] CONN mutex poisoned，恢复连接（上一个持有者 panic）");
            poisoned.into_inner()
        });
        rstar_storage::backup::restore_prepared_with_safety(
            &mut guard,
            &db_path,
            &candidate.work,
            &safety,
            open_db_file,
        )
    };
    if let Err(e) = result {
        return Err(BridgeError::from(e));
    }
    drop(gate);
    with_conn(|conn| {
        seed::ensure_preset_currencies(conn)?;
        // 恢复旧备份后按现行口径幂等对账存量待报销余额（无待报销零写入）。
        AccountRepo::reconcile_pending_reimburse_balances(conn)?;
        app_info_of(conn)
    })
}

pub(crate) fn rstar_paths(
) -> Result<(std::path::PathBuf, std::path::PathBuf, std::path::PathBuf), BridgeError> {
    let db_path = {
        let g = DB_PATH.lock().unwrap_or_else(|poisoned| {
            eprintln!("[rstar] DB_PATH mutex poisoned，恢复路径（上一个持有者 panic）");
            poisoned.into_inner()
        });
        g.clone()
            .ok_or_else(|| StorageError::Invalid("数据库未打开".into()))?
    };
    let dir = db_path
        .parent()
        .ok_or_else(|| StorageError::Invalid("主库路径缺少父目录".into()))?
        .to_path_buf();
    Ok((
        db_path,
        dir.join("rstar-restore-staging"),
        dir.join("rstar-photos"),
    ))
}

/// 读取当前照片代的全部文件（无照片子系统时为空）。
pub(crate) fn current_photos(
    photo_root: &std::path::Path,
) -> Result<Vec<(String, std::path::PathBuf)>, BridgeError> {
    let current = photo_root.join("CURRENT");
    if !current.is_file() {
        return Ok(Vec::new());
    }
    let gen = std::fs::read_to_string(&current)
        .map_err(|e| BridgeError {
            message: format!("读取照片代失败: {e}"),
        })?
        .trim()
        .to_string();
    if !rstar_storage::photo_sync::is_strict_generation_name(&gen) {
        return Err(BridgeError {
            message: "照片代名非法".into(),
        });
    }
    let dir = photo_root.join(&gen).join("photos");
    if !dir.is_dir() {
        return Ok(Vec::new());
    }
    let mut out = Vec::new();
    collect_photo_files(&dir, &dir, &mut out)?;
    out.sort_by(|a, b| a.0.cmp(&b.0));
    Ok(out)
}

/// 递归收集当前照片代下的文件；key 为相对 `photos/` 的路径（`book_1/x.jpg`）。
pub(crate) fn collect_photo_files(
    base: &std::path::Path,
    dir: &std::path::Path,
    out: &mut Vec<(String, std::path::PathBuf)>,
) -> Result<(), BridgeError> {
    let read = std::fs::read_dir(dir).map_err(|e| BridgeError {
        message: format!("读取照片目录失败: {e}"),
    })?;
    for entry in read {
        let entry = entry.map_err(|e| BridgeError {
            message: e.to_string(),
        })?;
        let ty = entry.file_type().map_err(|e| BridgeError {
            message: e.to_string(),
        })?;
        if ty.is_dir() {
            collect_photo_files(base, &entry.path(), out)?;
            continue;
        }
        if !ty.is_file() {
            continue;
        }
        let file_name = entry.file_name();
        let file_name_text = file_name.to_string_lossy();
        if crate::panel_photo::is_panel_temp_filename(&file_name_text) {
            // 落盘中途崩溃的 `.panel_*.tmp` 不是照片，不打包进 .rstar 备份。
            continue;
        }
        let key = entry
            .path()
            .strip_prefix(base)
            .map_err(|_| BridgeError {
                message: "照片路径越界".into(),
            })?
            .to_string_lossy()
            .replace('\\', "/");
        if key.is_empty() || key.len() > 256 || key.chars().any(|c| c.is_control()) {
            return Err(BridgeError {
                message: "照片标识非法".into(),
            });
        }
        out.push((key, entry.path()));
    }
    Ok(())
}

pub(crate) fn normalize_rule_error_message(message: String) -> BridgeError {
    // 旧路径历史断言把这些码视为完整错误串；保留原样只返回码本身。
    const COLLAPSE_CODES: [&str; 12] = [
        "rules_backup_too_large",
        "rules_backup_too_many",
        "rules_backup_entry_invalid",
        "rules_backup_corrupt",
        "rules_target_changed",
        "backup_too_many_photos",
        "backup_package_too_many_entries",
        "backup_photo_too_large",
        "backup_db_too_large",
        "backup_manifest_too_large",
        "backup_compression_ratio",
        "backup_package_overflow",
    ];
    // v5 新稳定码保留首个码之后的细节（如 photo_missing 的缺失键清单、
    // rollback_incomplete 的原因），但必须剥掉 StorageError 的「非法数据: 」前缀。
    const PRESERVE_CODES: [&str; 25] = [
        "invalid_zip",
        "unsupported_encryption",
        "wrong_password",
        "invalid_package_layout",
        "duplicate_entry",
        "unsafe_path",
        "package_version_unsupported",
        "invalid_manifest",
        "checksum_mismatch",
        "encryption_mode_mismatch",
        "backup_settings_too_large",
        "backup_photo_missing",
        "ledger_summary_overflow",
        "invalid_settings",
        "settings_invalid_category",
        "invalid_domain_selection",
        "invalid_photos_mode",
        "invalid_photo_manifest",
        "photo_missing",
        "restore_ticket_invalid",
        "restore_ticket_expired",
        "restore_journal_unsupported",
        "rollback_incomplete",
        "rules_reload_failed",
        "settings_restore_no_target",
    ];
    let stripped = message
        .strip_prefix("非法数据: ")
        .unwrap_or(message.as_str());
    let mut best: Option<(usize, &str, bool)> = None;
    for code in COLLAPSE_CODES {
        if let Some(pos) = stripped.find(code) {
            if best.is_none_or(|(at, _, _)| pos < at) {
                best = Some((pos, code, true));
            }
        }
    }
    for code in PRESERVE_CODES {
        if let Some(pos) = stripped.find(code) {
            if best.is_none_or(|(at, _, _)| pos < at) {
                best = Some((pos, code, false));
            }
        }
    }
    if let Some(pos) = stripped.find("MIGRATION_ERR:confirmation_required") {
        if best.is_none_or(|(at, _, _)| pos < at) {
            best = Some((pos, "MIGRATION_ERR:confirmation_required", false));
        }
    }
    if let Some((pos, code, collapse)) = best {
        return BridgeError {
            message: if collapse {
                code.to_string()
            } else {
                stripped[pos..].to_string()
            },
        };
    }
    BridgeError { message }
}

fn photos_mode_to_bridge(mode: rstar_storage::backup_v5::V5PhotosMode) -> RstarBackupPhotosMode {
    match mode {
        rstar_storage::backup_v5::V5PhotosMode::Embedded => RstarBackupPhotosMode::Embedded,
        rstar_storage::backup_v5::V5PhotosMode::ExternalSync => RstarBackupPhotosMode::ExternalSync,
    }
}

fn photos_mode_to_storage(mode: RstarBackupPhotosMode) -> rstar_storage::backup_v5::V5PhotosMode {
    match mode {
        RstarBackupPhotosMode::Embedded => rstar_storage::backup_v5::V5PhotosMode::Embedded,
        RstarBackupPhotosMode::ExternalSync => rstar_storage::backup_v5::V5PhotosMode::ExternalSync,
    }
}

fn photo_scope_to_bridge(scope: rstar_storage::backup_v5::V5PhotoScope) -> RstarPhotoScope {
    match scope {
        rstar_storage::backup_v5::V5PhotoScope::DetailsAndAvatars => {
            RstarPhotoScope::DetailsAndAvatars
        }
        rstar_storage::backup_v5::V5PhotoScope::DetailsOnly => RstarPhotoScope::DetailsOnly,
    }
}

fn domain_to_bridge(domain: rstar_storage::backup_v5::V5Domain) -> RstarBackupDomain {
    match domain {
        rstar_storage::backup_v5::V5Domain::Ledger => RstarBackupDomain::Ledger,
        rstar_storage::backup_v5::V5Domain::Settings => RstarBackupDomain::Settings,
        rstar_storage::backup_v5::V5Domain::Rules => RstarBackupDomain::Rules,
        rstar_storage::backup_v5::V5Domain::Photos => RstarBackupDomain::Photos,
    }
}

fn domain_to_storage(domain: RstarBackupDomain) -> rstar_storage::backup_v5::V5Domain {
    match domain {
        RstarBackupDomain::Ledger => rstar_storage::backup_v5::V5Domain::Ledger,
        RstarBackupDomain::Settings => rstar_storage::backup_v5::V5Domain::Settings,
        RstarBackupDomain::Rules => rstar_storage::backup_v5::V5Domain::Rules,
        RstarBackupDomain::Photos => rstar_storage::backup_v5::V5Domain::Photos,
    }
}

pub(crate) fn map_rstar_error(e: rstar_storage::StorageError) -> BridgeError {
    normalize_rule_error_message(e.to_string())
}

pub(crate) fn map_rstar_bridge_error(e: BridgeError) -> BridgeError {
    normalize_rule_error_message(e.message)
}

pub(crate) fn rule_slot_error(code: &str) -> BridgeError {
    BridgeError {
        message: code.to_string(),
    }
}

pub(crate) fn read_managed_file_for_backup(
    path: &std::path::Path,
    limit: u64,
) -> Result<Option<(std::path::PathBuf, u64)>, BridgeError> {
    let meta = match std::fs::symlink_metadata(path) {
        Ok(m) => m,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(_) => return Err(rule_slot_error("rules_backup_entry_invalid")),
    };
    if meta.file_type().is_symlink() || !meta.is_file() {
        return Err(rule_slot_error("rules_backup_entry_invalid"));
    }
    if meta.len() > limit {
        return Err(rule_slot_error("rules_backup_too_large"));
    }
    let f = std::fs::File::open(path).map_err(|_| rule_slot_error("rules_backup_entry_invalid"))?;
    let before = f
        .metadata()
        .map_err(|_| rule_slot_error("rules_backup_entry_invalid"))?;
    if !before.is_file() {
        return Err(rule_slot_error("rules_backup_entry_invalid"));
    }
    if before.len() > limit {
        return Err(rule_slot_error("rules_backup_too_large"));
    }
    if before.len() != meta.len() {
        return Err(rule_slot_error("rules_backup_entry_invalid"));
    }
    let after = std::fs::symlink_metadata(path)
        .map_err(|_| rule_slot_error("rules_backup_entry_invalid"))?;
    if after.file_type().is_symlink() || !after.is_file() || after.len() != before.len() {
        return Err(rule_slot_error("rules_backup_entry_invalid"));
    }
    Ok(Some((path.to_path_buf(), before.len())))
}

pub(crate) fn collect_rules_for_backup(
    rules_dir: &std::path::Path,
) -> Result<BackupRules, BridgeError> {
    match std::fs::symlink_metadata(rules_dir) {
        Ok(m) if m.file_type().is_symlink() || !m.is_dir() => {
            return Err(rule_slot_error("rules_backup_entry_invalid"))
        }
        Ok(_) => {}
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            return Ok(BackupRules {
                override_path: None,
                subscriptions: Vec::new(),
            })
        }
        Err(_) => return Err(rule_slot_error("rules_backup_entry_invalid")),
    }
    let override_file = read_managed_file_for_backup(
        &rules_dir.join("auto_overrides.ini"),
        rstar_storage::backup_package::MAX_RULE_OVERRIDE_BYTES,
    )?;
    let mut names: Vec<String> = Vec::new();
    let subs_dir = rules_dir.join("subscriptions");
    match std::fs::symlink_metadata(&subs_dir) {
        Ok(m) if m.file_type().is_symlink() || !m.is_dir() => {
            return Err(rule_slot_error("rules_backup_entry_invalid"))
        }
        Ok(_) => {
            let entries = std::fs::read_dir(&subs_dir)
                .map_err(|_| rule_slot_error("rules_backup_entry_invalid"))?;
            for entry in entries {
                let entry = entry.map_err(|_| rule_slot_error("rules_backup_entry_invalid"))?;
                let name_os = entry.file_name();
                let Some(name) = name_os.to_str() else {
                    continue;
                };
                if rstar_storage::backup_package::is_valid_subscription_file_name(name) {
                    names.push(name.to_string());
                }
            }
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(_) => return Err(rule_slot_error("rules_backup_entry_invalid")),
    }
    names.sort();
    if names.len() > rstar_storage::backup_package::MAX_RULE_SUBSCRIPTIONS {
        return Err(rule_slot_error("rules_backup_too_many"));
    }
    let mut subscriptions = Vec::with_capacity(names.len());
    let mut total = override_file.as_ref().map(|(_, size)| *size).unwrap_or(0);
    for name in names {
        let (path, size) = read_managed_file_for_backup(
            &subs_dir.join(&name),
            rstar_storage::backup_package::MAX_RULE_SUB_BYTES,
        )?
        .ok_or_else(|| rule_slot_error("rules_backup_entry_invalid"))?;
        total = total
            .checked_add(size)
            .ok_or_else(|| rule_slot_error("rules_backup_too_large"))?;
        if total > rstar_storage::backup_package::MAX_RULES_TOTAL_BYTES {
            return Err(rule_slot_error("rules_backup_too_large"));
        }
        subscriptions.push((name, path));
    }
    Ok(BackupRules {
        override_path: override_file.map(|(path, _)| path),
        subscriptions,
    })
}

fn backup_rule_input(rules: BackupRules) -> rstar_storage::backup_package::RuleInput {
    let subscriptions = rules
        .subscriptions
        .into_iter()
        .map(
            |(file_name, path)| rstar_storage::backup_package::RuleSubscriptionInput {
                file_name,
                path,
            },
        )
        .collect();
    rstar_storage::backup_package::RuleInput {
        override_path: rules.override_path,
        subscriptions,
    }
}

fn embedded_photo_inputs(
    photo_root: &std::path::Path,
    referenced_photos: &std::collections::BTreeSet<String>,
) -> Result<Vec<rstar_storage::backup_package::PhotoInput>, BridgeError> {
    current_photos(photo_root).map(|photos| {
        photos
            .into_iter()
            .filter(|(key, _)| referenced_photos.contains(key))
            .map(|(key, path)| rstar_storage::backup_package::PhotoInput { key, path })
            .collect()
    })
}

fn create_rstar_backup_v5_inner(
    dir: String,
    password: Option<String>,
    now_ms: i64,
    app_version: String,
    photos_mode: RstarBackupPhotosMode,
    device_name: Option<String>,
    install_id: Option<String>,
) -> Result<RstarBackupV5Dto, BridgeError> {
    let (db_path, _staging, photo_root) = rstar_paths()?;
    let referenced_photos = with_conn_locked(|conn| {
        conn.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);")?;
        if let Some(files_dir) = photo_root.parent() {
            let _ = crate::panel_photo::reclaim_orphan_panel_photos(conn, files_dir, now_ms);
        }
        rstar_storage::photo_sync::backup_photo_keys(conn)
    })?;
    let storage_mode = photos_mode_to_storage(photos_mode);
    let photo_inputs = match storage_mode {
        rstar_storage::backup_v5::V5PhotosMode::Embedded => {
            embedded_photo_inputs(&photo_root, &referenced_photos)?
        }
        rstar_storage::backup_v5::V5PhotosMode::ExternalSync => Vec::new(),
    };
    let files_dir = db_path.parent().ok_or_else(|| BridgeError {
        message: "主库路径缺少父目录".into(),
    })?;
    let rules = collect_rules_for_backup(&files_dir.join("rules"))?;
    let dest_dir = std::path::PathBuf::from(dir);
    std::fs::create_dir_all(&dest_dir).map_err(|e| BridgeError {
        message: format!("创建备份目录失败: {e}"),
    })?;
    let stamp = rstar_storage::backup::filename_stamp(now_ms);
    let name = rstar_storage::backup::unique_backup_name(
        &dest_dir,
        &format!("rstar-backup-{stamp}"),
        "rstar",
    );
    let dest = dest_dir.join(&name);
    let rule_input = backup_rule_input(rules);
    let written = rstar_storage::backup_v5::write_v5_package_with_identity(
        &db_path,
        &photo_inputs,
        &rule_input,
        &dest,
        password.as_deref(),
        now_ms,
        &app_version,
        storage_mode,
        device_name.as_deref(),
        install_id.as_deref(),
    )
    .map_err(map_rstar_error)?;
    let size = std::fs::metadata(&written.path)
        .map(|m| i64::try_from(m.len()).unwrap_or(0))
        .unwrap_or(0);
    let manifest = &written.manifest;
    Ok(RstarBackupV5Dto {
        path: written.path.to_string_lossy().to_string(),
        name,
        size_bytes: size,
        created_ms: now_ms,
        photo_count: i64::try_from(manifest.photos.len()).unwrap_or(i64::MAX),
        encrypted: manifest.encrypted,
        format_version: 5,
        rule_override_included: manifest
            .rules
            .as_ref()
            .and_then(|rules| rules.override_file.as_ref())
            .is_some(),
        rule_subscription_count: manifest
            .rules
            .as_ref()
            .map(|rules| rules.subscriptions.len())
            .unwrap_or(0)
            .try_into()
            .unwrap_or(i64::MAX),
        photos_mode: photos_mode_to_bridge(manifest.photos_mode),
        photo_scope: photo_scope_to_bridge(manifest.photo_scope),
        domains: manifest
            .domains
            .iter()
            .copied()
            .map(domain_to_bridge)
            .collect(),
        settings_included: manifest.settings.is_some(),
    })
}

/// 创建 `.rstar` v5 备份；固定使用调用方给出的 app_version、照片模式与
/// 可选设备身份（`None` 写 null）。
///
/// 从读库/照片/受管规则到写包成功或失败返回全程持恢复门读锁。
pub(crate) fn create_rstar_backup_v5(
    dir: String,
    password: Option<String>,
    now_ms: i64,
    app_version: String,
    photos_mode: RstarBackupPhotosMode,
    device_name: Option<String>,
    install_id: Option<String>,
) -> Result<RstarBackupV5Dto, BridgeError> {
    let _recovery = crate::recovery_gate::try_read()?;
    create_rstar_backup_v5_inner(
        dir,
        password,
        now_ms,
        app_version,
        photos_mode,
        device_name,
        install_id,
    )
}

/// 创建 `.rstar` 备份；旧签名薄包装 v5（Embedded + app_version="unknown"）。
///
/// 从读库/照片/受管规则到写包成功或失败返回全程持恢复门读锁。
pub(crate) fn create_rstar_backup(
    dir: String,
    password: Option<String>,
    now_ms: i64,
) -> Result<RstarBackupDto, BridgeError> {
    let _recovery = crate::recovery_gate::try_read()?;
    let v5 = create_rstar_backup_v5_inner(
        dir,
        password,
        now_ms,
        "unknown".to_string(),
        RstarBackupPhotosMode::Embedded,
        None,
        None,
    )?;
    Ok(RstarBackupDto {
        path: v5.path,
        name: v5.name,
        size_bytes: v5.size_bytes,
        created_ms: v5.created_ms,
        photo_count: v5.photo_count,
        encrypted: v5.encrypted,
        format_version: v5.format_version,
        rule_override_included: v5.rule_override_included,
        rule_subscription_count: v5.rule_subscription_count,
    })
}

fn estimate_rstar_backup_v5_inner(
    photos_mode: RstarBackupPhotosMode,
) -> Result<RstarBackupEstimateDto, BridgeError> {
    let (db_path, _staging, photo_root) = rstar_paths()?;
    let files_dir = db_path.parent().ok_or_else(|| BridgeError {
        message: "主库路径缺少父目录".into(),
    })?;
    let rules = collect_rules_for_backup(&files_dir.join("rules"))?;
    let rule_input = backup_rule_input(rules);
    let storage_mode = photos_mode_to_storage(photos_mode);
    let photo_inputs = match storage_mode {
        rstar_storage::backup_v5::V5PhotosMode::Embedded => {
            let referenced_photos = with_conn_locked(rstar_storage::photo_sync::backup_photo_keys)?;
            embedded_photo_inputs(&photo_root, &referenced_photos)?
        }
        rstar_storage::backup_v5::V5PhotosMode::ExternalSync => Vec::new(),
    };
    let mut db_bytes = std::fs::metadata(&db_path).map_err(StorageError::Io)?.len();
    let mut wal_path = db_path.as_os_str().to_os_string();
    wal_path.push("-wal");
    if let Ok(meta) = std::fs::metadata(std::path::PathBuf::from(wal_path)) {
        db_bytes = db_bytes
            .checked_add(meta.len())
            .ok_or_else(|| rule_slot_error(rstar_storage::backup_package::ERR_PACKAGE_OVERFLOW))?;
    }
    // 复用旧内核做 DB/照片/规则限额与溢出校验；v5 额外固定带 settings 条目，
    // manifest 也略大，因此按 v5 条目集合重算保守包体积。
    let validated =
        rstar_storage::backup_package::estimate_package_size(db_bytes, &photo_inputs, &rule_input)
            .map_err(map_rstar_error)?;
    let overflow = || rule_slot_error(rstar_storage::backup_package::ERR_PACKAGE_OVERFLOW);
    let rule_entries =
        usize::from(rule_input.override_path.is_some()) + rule_input.subscriptions.len();
    let entry_count = 3usize
        .checked_add(photo_inputs.len())
        .and_then(|value| value.checked_add(rule_entries))
        .ok_or_else(overflow)?;
    if entry_count > rstar_storage::backup_package::MAX_PACKAGE_ENTRIES {
        return Err(rule_slot_error(
            rstar_storage::backup_package::ERR_TOO_MANY_ENTRIES,
        ));
    }
    let photo_count = u64::try_from(photo_inputs.len()).map_err(|_| overflow())?;
    let rule_entries_u64 = u64::try_from(rule_entries).map_err(|_| overflow())?;
    let entry_count_u64 = u64::try_from(entry_count).map_err(|_| overflow())?;
    let raw_bytes = validated
        .db_bytes
        .checked_add(validated.photo_bytes)
        .and_then(|value| value.checked_add(validated.rules_bytes))
        .ok_or_else(overflow)?;
    let photo_manifest_estimate = photo_count.checked_mul(400).ok_or_else(overflow)?;
    let rule_manifest_estimate = rule_entries_u64.checked_mul(256).ok_or_else(overflow)?;
    let manifest_estimate = 2048u64
        .checked_add(photo_manifest_estimate)
        .and_then(|value| value.checked_add(rule_manifest_estimate))
        .ok_or_else(overflow)?;
    let zip_overhead = entry_count_u64.checked_mul(512).ok_or_else(overflow)?;
    let estimated_package_bytes = raw_bytes
        .checked_add(zip_overhead)
        .and_then(|value| value.checked_add(manifest_estimate))
        .ok_or_else(overflow)?;
    let scratch_bytes = validated.db_bytes.checked_mul(2).ok_or_else(overflow)?;
    let required_free_bytes = estimated_package_bytes
        .checked_add(scratch_bytes)
        .and_then(|value| value.checked_add(rstar_storage::backup_package::FREE_SPACE_MARGIN_BYTES))
        .ok_or_else(overflow)?;
    let to_i64 = |value: u64| i64::try_from(value).unwrap_or(i64::MAX);
    Ok(RstarBackupEstimateDto {
        db_bytes: to_i64(validated.db_bytes),
        photo_bytes: to_i64(validated.photo_bytes),
        rules_bytes: to_i64(validated.rules_bytes),
        photo_count: i64::try_from(photo_inputs.len()).unwrap_or(i64::MAX),
        estimated_package_bytes: to_i64(estimated_package_bytes),
        scratch_bytes: to_i64(scratch_bytes),
        required_free_bytes: to_i64(required_free_bytes),
    })
}

/// 估算下一次 `.rstar` 备份的磁盘空间需求；旧入口等价 `estimate_rstar_backup_v5(Embedded)`。
pub(crate) fn estimate_rstar_backup() -> Result<RstarBackupEstimateDto, BridgeError> {
    estimate_rstar_backup_v5(RstarBackupPhotosMode::Embedded)
}

/// 按照片模式估算下一次 `.rstar` v5 备份的磁盘空间需求。
pub(crate) fn estimate_rstar_backup_v5(
    photos_mode: RstarBackupPhotosMode,
) -> Result<RstarBackupEstimateDto, BridgeError> {
    let _recovery = crate::recovery_gate::try_read()?;
    estimate_rstar_backup_v5_inner(photos_mode)
}

/// 预检 `.rstar`：验证/解密到私有暂存并返回摘要；不写活库。
/// `password=None` 只适用于明文包；加密包缺口令会报错。
pub(crate) fn inspect_rstar_backup(
    path: String,
    password: Option<String>,
    now_ms: i64,
) -> Result<RstarRestorePreviewDto, BridgeError> {
    let (db_path, staging, _photo_root) = rstar_paths()?;
    let files_dir = db_path.parent().ok_or_else(|| BridgeError {
        message: "主库路径缺少父目录".into(),
    })?;
    let rules_dir = files_dir.join("rules");
    let preview = with_conn(|conn| {
        rstar_storage::restore_bundle::inspect_bundle(
            std::path::Path::new(&path),
            password.as_deref(),
            &staging,
            Some(conn),
            Some(&rules_dir),
            now_ms,
        )
    })
    .map_err(map_rstar_bridge_error)?;
    Ok(RstarRestorePreviewDto {
        ticket: preview.ticket,
        source_digest: preview.source_digest,
        created_ms: preview.created_ms,
        schema_version: preview.schema_version,
        detail_count: preview.detail_count,
        amount_sum_cents: preview.amount_sum_cents,
        photo_count: i64::try_from(preview.photo_count).unwrap_or(i64::MAX),
        book_count: preview.book_count,
        current_book_id: preview.current_book_id,
        target_exists: preview.target_exists,
        target_detail_count: preview.target_detail_count,
        target_book_count: preview.target_book_count,
        warnings: preview.warnings,
        encrypted: preview.encrypted,
        migration_required: preview.migration_required,
        migration_preview: preview.migration_preview.as_ref().map(|p| {
            let mut dto = preview_dto_from(p);
            dto.confirm_token = preview.confirm_token.clone().unwrap_or_default();
            dto
        }),
        confirm_token: preview.confirm_token,
        target_digest: preview.target_digest.unwrap_or_default(),
        format_version: preview.format_version,
        rules_in_backup: preview.rules_in_backup,
        rule_override_present: preview.rule_override_present,
        rule_subscription_count: i64::try_from(preview.rule_subscription_count).unwrap_or(i64::MAX),
        rules_restore_mode: match preview.rules_restore_mode {
            rstar_storage::restore_bundle::RuleRestoreMode::Replace => {
                RstarRulesRestoreMode::Replace
            }
            rstar_storage::restore_bundle::RuleRestoreMode::KeepLocalLegacy => {
                RstarRulesRestoreMode::KeepLocalLegacy
            }
        },
        domains: preview
            .domains
            .iter()
            .copied()
            .map(domain_to_bridge)
            .collect(),
        photos_mode: photos_mode_to_bridge(preview.photos_mode),
        photo_scope: photo_scope_to_bridge(preview.photo_scope),
        photo_manifest_version: preview.photo_manifest_version,
        photo_key_set_sha256: preview.photo_key_set_sha256,
        device_name: preview.device_name,
        install_id: preview.install_id,
        external_staging_dir: preview.external_staging_dir,
        domain_selection_supported: preview.domain_selection_supported,
        external_photo_manifest_required: preview.external_photo_manifest_required,
    })
}

/// 判断 `.rstar` 包是否加密（只读中央目录/条目头，不解密）。
pub(crate) fn rstar_package_encrypted(path: String) -> Result<bool, BridgeError> {
    let path = std::path::Path::new(&path);
    if rstar_storage::backup_v5::package_is_v5(path, None).map_err(map_rstar_error)? {
        return rstar_storage::backup_v5::package_is_encrypted_v5(path).map_err(map_rstar_error);
    }
    rstar_storage::backup_package::package_is_encrypted(path).map_err(BridgeError::from)
}

/// 确认 `.rstar` 恢复中的 v12 迁移预览（校验 token/暂存摘要）。
pub(crate) fn confirm_rstar_restore(
    ticket: String,
    confirm_token: String,
) -> Result<(), BridgeError> {
    rstar_storage::restore_bundle::confirm_restore(&ticket, &confirm_token).map_err(map_rstar_error)
}

fn finish_rules_restore_outcome(
    rules_outcome: rstar_storage::restore_bundle::RulesRestoreOutcome,
    original: Option<BridgeError>,
    ticket: &str,
    now_ms: i64,
    marker_before: bool,
    rules_dir: &std::path::Path,
) -> Result<(), BridgeError> {
    use rstar_storage::restore_bundle::RulesRestoreOutcome;
    let reload_failed = |error: String| BridgeError {
        message: format!("rules_reload_failed: 规则重建失败: {error}"),
    };
    match rules_outcome {
        RulesRestoreOutcome::NotApplicable => match original {
            Some(error) => Err(error),
            None => Ok(()),
        },
        RulesRestoreOutcome::Committed => {
            if let Some(error) = original {
                return Err(error);
            }
            if rstar_storage::restore_bundle::rollback_incomplete_marker_present(rules_dir) {
                crate::subscription::mark_rescue_blocked(rules_dir);
                return Err(BridgeError {
                    message: "rollback_incomplete: 待救援标记仍存在，规则未置有效".into(),
                });
            }
            crate::subscription::clear_rescue_blocked();
            if let Err(error) = crate::subscription::reload_subscriptions_locked(rules_dir) {
                crate::subscription::invalidate_for_recovery(rules_dir, ticket);
                return Err(reload_failed(error));
            }
            Ok(())
        }
        RulesRestoreOutcome::NotChanged | RulesRestoreOutcome::RolledBack => {
            if marker_before {
                crate::subscription::mark_rescue_blocked(rules_dir);
            }
            if !marker_before {
                if let Err(error) = crate::subscription::reload_subscriptions_locked(rules_dir) {
                    crate::subscription::invalidate_for_recovery(rules_dir, ticket);
                    if let Some(orig) = original {
                        return Err(orig);
                    }
                    return Err(reload_failed(error));
                }
            }
            if let Some(orig) = original {
                return Err(orig);
            }
            Err(BridgeError {
                message: "restore_failed".into(),
            })
        }
        RulesRestoreOutcome::RollbackIncomplete => {
            // 绝不重载/写快照/置有效；保证失效、旧快照移出、标记与进程内 rescue_blocked。
            crate::subscription::invalidate_for_recovery(rules_dir, ticket);
            let marker_result = rstar_storage::restore_bundle::write_rollback_incomplete_marker(
                rules_dir, ticket, now_ms,
            );
            crate::subscription::mark_rescue_blocked(rules_dir);
            let mut base = original.unwrap_or_else(|| BridgeError {
                message: "rollback_incomplete: 规则回滚不完整，请使用安全副本救援并停止写入".into(),
            });
            if !base.message.starts_with("rollback_incomplete") {
                base.message = format!("rollback_incomplete: {}", base.message);
            }
            if let Err(marker_err) = marker_result {
                if base.message == "rollback_incomplete" {
                    base.message = format!("rollback_incomplete: 待救援标记写入失败: {marker_err}");
                }
            }
            Err(base)
        }
    }
}

/// 提交 `.rstar` 恢复（安全副本 + 整组交换 + 重开复验）；返回恢复后的账本。
///
/// 按票据版本由 storage 分派：旧 v1-v4 走整包内核；v5 默认全选（allow_missing=false，
/// 使用票据已确认状态）。写门内先查票据 `rules_swap`：提交前清缓存、失效
/// `WatchedState`、删除/改名旧快照；按 `rules_outcome` 仅在完整旧/新组时内部无门重载。
pub(crate) fn commit_rstar_restore(ticket: String, now_ms: i64) -> Result<AppInfo, BridgeError> {
    let (db_path, _staging, photo_root) = rstar_paths()?;
    let files_dir = db_path.parent().ok_or_else(|| BridgeError {
        message: "主库路径缺少父目录".into(),
    })?;
    let safety = files_dir.join("rstar-restore-safety");
    let rules_dir = files_dir.join("rules");
    // 写锁覆盖整组交换；epoch 在存储层迁移/确认通过后、实际换库前写入。
    let gate = crate::recovery_gate::enter("rstar_restore")?;
    let rules_swap = rstar_storage::restore_bundle::ticket_rules_swap(&ticket, now_ms)
        .map_err(map_rstar_error)?;
    let marker_before =
        rstar_storage::restore_bundle::rollback_incomplete_marker_present(&rules_dir);
    if rules_swap {
        crate::rules::clear_rules_cache();
        crate::overrides::clear_overrides_cache();
        crate::subscription::clear_subscription_caches();
        crate::subscription::invalidate_for_recovery(&rules_dir, &ticket);
    }
    let attempt = {
        let mut guard = CONN.lock().unwrap_or_else(|poisoned| {
            eprintln!("[rstar] CONN mutex poisoned，恢复连接（上一个持有者 panic）");
            poisoned.into_inner()
        });
        rstar_storage::restore_bundle::commit_restore(
            &mut guard,
            &db_path,
            &photo_root,
            Some(&rules_dir),
            &safety,
            &ticket,
            now_ms,
            open_db_file,
        )
    };
    let mapped = attempt.result.map_err(map_rstar_error);
    let original = mapped.as_ref().err().cloned();
    finish_rules_restore_outcome(
        attempt.rules_outcome,
        original,
        &ticket,
        now_ms,
        marker_before,
        &rules_dir,
    )?;
    drop(gate);
    with_conn(|conn| {
        seed::ensure_preset_currencies(conn)?;
        // 恢复旧备份后按现行口径幂等对账存量待报销余额（无待报销零写入）。
        AccountRepo::reconcile_pending_reimburse_balances(conn)?;
        app_info_of(conn)
    })
}

/// 提交 `.rstar` v5 选域恢复；返回含 epoch/代名/缺失键的提交结果。
pub(crate) fn commit_rstar_restore_selected(
    ticket: String,
    now_ms: i64,
    domains: Vec<RstarBackupDomain>,
    allow_missing_photos: bool,
    confirm_token: Option<String>,
) -> Result<RstarV5RestoreCommitDto, BridgeError> {
    let (db_path, _staging, photo_root) = rstar_paths()?;
    let files_dir = db_path.parent().ok_or_else(|| BridgeError {
        message: "主库路径缺少父目录".into(),
    })?;
    let safety = files_dir.join("rstar-restore-safety");
    let rules_dir = files_dir.join("rules");
    let selected: Vec<rstar_storage::backup_v5::V5Domain> =
        domains.iter().copied().map(domain_to_storage).collect();
    let gate = crate::recovery_gate::enter("rstar_restore")?;
    let marker_before =
        rstar_storage::restore_bundle::rollback_incomplete_marker_present(&rules_dir);
    let attempt = {
        let mut guard = CONN.lock().unwrap_or_else(|poisoned| {
            eprintln!("[rstar] CONN mutex poisoned，恢复连接（上一个持有者 panic）");
            poisoned.into_inner()
        });
        rstar_storage::restore_v5::commit_restore_selected(
            &mut guard,
            &db_path,
            &photo_root,
            Some(&rules_dir),
            &safety,
            &ticket,
            now_ms,
            &selected,
            allow_missing_photos,
            confirm_token.as_deref(),
            open_db_file,
        )
    };
    // 选域校验失败/票据无效等 NotApplicable 路径不得触碰规则缓存或旧快照；
    // 只有规则参与本次提交（或遇到未收敛 journal）时才失效并移出旧快照。
    if attempt.rules_outcome != rstar_storage::restore_bundle::RulesRestoreOutcome::NotApplicable {
        crate::rules::clear_rules_cache();
        crate::overrides::clear_overrides_cache();
        crate::subscription::clear_subscription_caches();
        crate::subscription::invalidate_for_recovery(&rules_dir, &ticket);
    }
    let mapped = attempt.result.map_err(map_rstar_error);
    let original = mapped.as_ref().err().cloned();
    finish_rules_restore_outcome(
        attempt.rules_outcome,
        original,
        &ticket,
        now_ms,
        marker_before,
        &rules_dir,
    )?;
    let outcome = mapped?;
    let app_info = {
        let guard = CONN.lock().unwrap_or_else(|poisoned| {
            eprintln!("[rstar] CONN mutex poisoned，恢复连接（上一个持有者 panic）");
            poisoned.into_inner()
        });
        let conn = guard.as_ref().ok_or_else(|| BridgeError {
            message: "数据库未打开：请先调用 open_db".into(),
        })?;
        if outcome.ledger_restored {
            seed::ensure_preset_currencies(conn).map_err(BridgeError::from)?;
            AccountRepo::reconcile_pending_reimburse_balances(conn).map_err(BridgeError::from)?;
        }
        app_info_of(conn).map_err(BridgeError::from)?
    };
    let dto = RstarV5RestoreCommitDto {
        app_info,
        epoch: outcome.epoch,
        at_ms: outcome.at_ms,
        photos_generation: outcome.photos_generation,
        missing_photo_keys: outcome.missing_photo_keys,
        selected_domains: outcome
            .selected_domains
            .iter()
            .copied()
            .map(domain_to_bridge)
            .collect(),
    };
    drop(gate);
    Ok(dto)
}

/// 取消 `.rstar` 恢复预检（删除暂存与票据；未收敛 rules_done 时保留待恢复）。
pub(crate) fn cancel_rstar_restore(ticket: String) -> Result<(), BridgeError> {
    rstar_storage::restore_bundle::cancel_restore(&ticket).map_err(map_rstar_error)?;
    Ok(())
}

/// 查询 external_sync 票据的明细照片引用键（排序；含软删行，不含成员头像）。
pub(crate) fn rstar_external_photo_keys(ticket: String) -> Result<Vec<String>, BridgeError> {
    rstar_storage::restore_v5::external_photo_keys(&ticket, wall_clock_ms())
        .map_err(map_rstar_error)
}

/// 挂载 external_sync 共享照片到票据私有 staging 并校验。
pub(crate) fn attach_rstar_external_photos(
    ticket: String,
    photos_dir: String,
    manifest_path: String,
    allow_missing_photos: bool,
) -> Result<RstarExternalAttachDto, BridgeError> {
    let attach = rstar_storage::restore_v5::attach_rstar_external_photos(
        &ticket,
        std::path::Path::new(&photos_dir),
        std::path::Path::new(&manifest_path),
        allow_missing_photos,
    )
    .map_err(map_rstar_error)?;
    Ok(RstarExternalAttachDto {
        matched_count: attach.matched_count,
        missing_photo_keys: attach.missing_photo_keys,
        photo_key_set_sha256: attach.photo_key_set_sha256,
    })
}

/// 删除备份（`.db` + 同名 `.json`；只允许备份目录内）。
pub(crate) fn delete_backup(dir: String, path: String) -> Result<(), BridgeError> {
    let dir = std::path::PathBuf::from(dir);
    with_conn(|_| rstar_storage::backup::delete_snapshot(&dir, std::path::Path::new(&path)))
}

/// 导出预检问题项映射（storage → bridge DTO）。
fn export_issue_dto(issue: rstar_storage::ExportIssue) -> ExportIssueDto {
    ExportIssueDto {
        code: issue.code,
        severity: issue.severity,
        count: issue.count,
        reason: issue.reason,
    }
}

/// 导出预检 blocking 错误保证以 `EXPORT_ERR:` 开头（剥离 `StorageError::Invalid`
/// 的「非法数据: 」外壳），多个稳定码按 storage 给出的稳定顺序拼接。
fn ensure_export_error_prefix(e: BridgeError) -> BridgeError {
    if e.message.starts_with("EXPORT_ERR:") {
        return e;
    }
    if let Some(pos) = e.message.find("EXPORT_ERR:") {
        return BridgeError {
            message: e.message[pos..].to_string(),
        };
    }
    e
}

/// 导入预检/跳过错误剥离 `StorageError::Invalid` 的「非法数据: 」外壳，保证公开
/// `BridgeError.message` 以容器稳定前缀 `CSV_ERR:`/`XLSX_ERR:` 开头。
fn normalize_import_error(e: BridgeError) -> BridgeError {
    let message = e.message;
    if let Some(rest) = message.strip_prefix("非法数据: ") {
        if rest.starts_with("CSV_ERR:") || rest.starts_with("XLSX_ERR:") {
            return BridgeError {
                message: rest.to_string(),
            };
        }
    }
    BridgeError { message }
}

/// 导出 CSV 到 `dir`（`start_ms`/`end_ms` 传 0 = 全部），返回临时路径、笔数与预检元数据。
pub(crate) fn export_csv(
    dir: String,
    book_id: i64,
    start_ms: i64,
    end_ms: i64,
    utc_offset_ms: i64,
) -> Result<CsvExportDto, BridgeError> {
    let dir = std::path::PathBuf::from(dir);
    std::fs::create_dir_all(&dir).map_err(|e| BridgeError {
        message: format!("创建导出目录失败: {e}"),
    })?;
    let result = with_conn(|conn| {
        let name = format!(
            "R星记账-{}-{}.csv",
            if start_ms > 0 { "区间" } else { "全部" },
            now_filename()
        );
        let path = dir.join(name);
        let outcome = rstar_storage::csvio::export_book_range_to_path_outcome(
            conn,
            book_id,
            start_ms,
            end_ms,
            utc_offset_ms,
            &path,
        )?;
        let preflight = outcome.preflight;
        Ok(CsvExportDto {
            path: path.to_string_lossy().to_string(),
            rows: i64::try_from(outcome.rows).unwrap_or(0),
            amount_sum_cents: outcome.amount_sum_cents,
            format_version: preflight.format_version,
            needs_v2: preflight.needs_v2,
            v2_reasons: preflight.v2_reasons,
            reimportable: preflight.reimportable,
            issues: preflight.issues.into_iter().map(export_issue_dto).collect(),
            issues_truncated: preflight.issues_truncated,
        })
    });
    result.map_err(ensure_export_error_prefix)
}

/// 导出标准单表 XLSX（工作表 `账单`；v1/v2 由预检自动选择）。
pub(crate) fn export_xlsx(
    dir: String,
    book_id: i64,
    start_ms: i64,
    end_ms: i64,
    utc_offset_ms: i64,
) -> Result<ExportFileDto, BridgeError> {
    let dir = std::path::PathBuf::from(dir);
    std::fs::create_dir_all(&dir).map_err(|e| BridgeError {
        message: format!("创建导出目录失败: {e}"),
    })?;
    let result = with_conn(|conn| {
        let name = format!(
            "R-star-{}-{}.xlsx",
            if start_ms > 0 { "range" } else { "all" },
            now_filename()
        );
        let path = dir.join(name);
        let outcome = rstar_storage::xlsx_export::export_book_xlsx_outcome(
            conn,
            book_id,
            start_ms,
            end_ms,
            utc_offset_ms,
            &path,
        )?;
        let preflight = outcome.preflight;
        Ok(ExportFileDto {
            path: path.to_string_lossy().to_string(),
            rows: i64::try_from(outcome.rows).unwrap_or(0),
            format_version: preflight.format_version,
            needs_v2: preflight.needs_v2,
            v2_reasons: preflight.v2_reasons,
            reimportable: preflight.reimportable,
            issues: preflight.issues.into_iter().map(export_issue_dto).collect(),
            issues_truncated: preflight.issues_truncated,
        })
    });
    result.map_err(ensure_export_error_prefix)
}

/// 导入结果（storage → bridge DTO）。
pub(crate) fn import_report_dto(report: rstar_storage::csvio::ImportReport) -> ImportReportDto {
    ImportReportDto {
        total: report.total,
        imported: report.imported,
        skipped: report.skipped,
        batch_id: report.batch_id,
        issues: report
            .issues
            .into_iter()
            .map(|i| CsvRowIssueDto {
                line: i.line,
                code: i.code,
                reason: i.reason,
            })
            .collect(),
        skipped_member_split_count: 0,
        dropped_tags_count: 0,
        dropped_shops_count: 0,
    }
}

/// 导入标准 18 列 CSV（写当前账本；整单原子校验与入库）。
///
/// 同一账本下同文件内容已导入过时返回「重复导入」错误并给出既有批次；
/// `allow_duplicate = Some(true)` 是用户确认后的显式再导一次。
pub(crate) fn import_csv(
    path: String,
    now_ms: i64,
    utc_offset_ms: i64,
    allow_duplicate: Option<bool>,
) -> Result<ImportReportDto, BridgeError> {
    with_writable_book_resolved_gate(
        |conn| Ok(current_book_id(conn)),
        |conn| {
            let book_id = current_book_id(conn);
            let report = rstar_storage::csvio::import_book_from_path_with(
                conn,
                book_id,
                utc_offset_ms,
                std::path::Path::new(&path),
                now_ms,
                allow_duplicate.unwrap_or(false),
            )?;
            Ok(import_report_dto(report))
        },
    )
}

/// 导入标准 18 列 XLSX（写当前账本；与 [`import_csv`] 共用校验与单事务入库引擎）。
///
/// 同一账本下同文件内容已导入过时返回 `XLSX_ERR:duplicate:` 错误并给出既有批次；
/// `allow_duplicate = Some(true)` 是用户确认后的显式再导一次。
pub(crate) fn import_xlsx(
    path: String,
    now_ms: i64,
    utc_offset_ms: i64,
    allow_duplicate: Option<bool>,
) -> Result<ImportReportDto, BridgeError> {
    with_writable_book_resolved_gate(
        |conn| Ok(current_book_id(conn)),
        |conn| {
            let book_id = current_book_id(conn);
            let report = rstar_storage::xlsx_import::import_xlsx_path(
                conn,
                book_id,
                std::path::Path::new(&path),
                utc_offset_ms,
                now_ms,
                allow_duplicate.unwrap_or(false),
            )?;
            Ok(import_report_dto(report))
        },
    )
}

/// 缺项候选实体映射（storage → bridge DTO）。
fn import_entity_option_dto(
    option: rstar_storage::import_preflight::ImportEntityOption,
) -> ImportEntityOptionDto {
    ImportEntityOptionDto {
        id: option.id,
        name: option.name,
        kind: option.kind,
        detail_type: option.detail_type,
        parent_group_name: option.parent_group_name,
    }
}

/// 预检缺项项映射（storage → bridge DTO）。
fn import_missing_item_dto(
    item: rstar_storage::import_preflight::ImportMissingItem,
) -> ImportMissingItemDto {
    ImportMissingItemDto {
        kind: item.kind,
        name: item.name,
        detail_type: item.detail_type,
        parent_group_name: item.parent_group_name,
        ambiguous: item.ambiguous,
        candidates: item
            .candidates
            .into_iter()
            .map(import_entity_option_dto)
            .collect(),
        name_conflict: item.name_conflict,
        conflicting_parent_groups: item.conflicting_parent_groups,
    }
}

/// 用户确认选择映射（bridge DTO → storage）。
fn import_item_resolution(
    resolution: ImportItemResolutionDto,
) -> rstar_storage::import_preflight::ImportItemResolution {
    rstar_storage::import_preflight::ImportItemResolution {
        kind: resolution.kind,
        name: resolution.name,
        detail_type: resolution.detail_type,
        parent_group_name: resolution.parent_group_name,
        action: resolution.action,
        existing_id: resolution.existing_id,
        create_name: resolution.create_name,
        create_account_type: resolution.create_account_type,
        create_icon: resolution.create_icon,
    }
}

/// 只读导入预检（当前账本；不取写门、不写 DB/config/批次/指纹）。
pub(crate) fn import_preflight(
    path: String,
    now_ms: i64,
    utc_offset_ms: i64,
) -> Result<ImportPreflightDto, BridgeError> {
    let path = std::path::PathBuf::from(path);
    let result = with_conn(|conn| {
        let book_id = current_book_id(conn);
        let pre = rstar_storage::import_preflight::import_preflight_plan_path(
            conn,
            book_id,
            &path,
            now_ms,
            utc_offset_ms,
        )?;
        Ok(ImportPreflightDto {
            book_id: pre.book_id,
            book_name: pre.book_name,
            format_version: pre.format_version,
            source_sha256: pre.source_sha256,
            total: pre.total,
            valid_rows: pre.valid_rows,
            needs_mapping_rows: pre.needs_mapping_rows,
            invalid_rows: pre.invalid_rows,
            duplicate_batch_id: pre.duplicate_batch_id,
            groups: pre
                .groups
                .into_iter()
                .map(|g| ImportRowGroupDto {
                    kind: g.kind,
                    lines: g.lines,
                    parent_line: g.parent_line,
                    has_invalid_line: g.has_invalid_line,
                })
                .collect(),
            issues: pre
                .issues
                .into_iter()
                .map(|i| CsvRowIssueDto {
                    line: i.line,
                    code: i.code,
                    reason: i.reason,
                })
                .collect(),
            issues_truncated: pre.issues_truncated,
            missing_items: pre
                .missing_items
                .into_iter()
                .map(import_missing_item_dto)
                .collect(),
            missing_items_truncated: pre.missing_items_truncated,
        })
    });
    result.map_err(normalize_import_error)
}

/// 确认跳过坏行后提交导入（当前账本；写门内重读源文件并完整重校验）。
///
/// 使用 Q2 合并后的跳过路径：`needs_mapping_rows > 0` 时整单拒
/// `missing_item_unresolved` 零写入，成功路径恒有 `needs_mapping_rows == 0`。
pub(crate) fn import_commit_skipping(
    path: String,
    now_ms: i64,
    utc_offset_ms: i64,
    allow_duplicate: Option<bool>,
    expected_source_sha256: String,
    skipped_lines: Vec<i64>,
) -> Result<ImportReportDto, BridgeError> {
    let result = with_writable_book_resolved_gate(
        |conn| Ok(current_book_id(conn)),
        |conn| {
            let book_id = current_book_id(conn);
            let report = rstar_storage::import_preflight::import_commit_skipping_q2_path(
                conn,
                book_id,
                std::path::Path::new(&path),
                now_ms,
                utc_offset_ms,
                allow_duplicate.unwrap_or(false),
                &expected_source_sha256,
                &skipped_lines,
            )?;
            Ok(import_report_dto(report))
        },
    );
    result.map_err(normalize_import_error)
}

/// Q2 确认计划提交（当前账本；写门内同事务建项/映射并导入，失败整单回滚）。
#[allow(clippy::too_many_arguments)]
pub(crate) fn import_commit_with_plan(
    path: String,
    now_ms: i64,
    utc_offset_ms: i64,
    allow_duplicate: Option<bool>,
    expected_source_sha256: String,
    item_resolutions: Vec<ImportItemResolutionDto>,
    skipped_lines: Vec<i64>,
) -> Result<ImportPlanCommitDto, BridgeError> {
    let resolutions: Vec<rstar_storage::import_preflight::ImportItemResolution> = item_resolutions
        .into_iter()
        .map(import_item_resolution)
        .collect();
    let result = with_writable_book_resolved_gate(
        |conn| Ok(current_book_id(conn)),
        |conn| {
            let book_id = current_book_id(conn);
            let commit = rstar_storage::import_preflight::import_commit_with_plan_path(
                conn,
                book_id,
                std::path::Path::new(&path),
                now_ms,
                utc_offset_ms,
                allow_duplicate.unwrap_or(false),
                &expected_source_sha256,
                &resolutions,
                &skipped_lines,
            )?;
            Ok(ImportPlanCommitDto {
                report: import_report_dto(commit.report),
                created_accounts: commit.created_accounts,
                created_groups: commit.created_groups,
                created_categories: commit.created_categories,
                created_members: commit.created_members,
            })
        },
    );
    result.map_err(normalize_import_error)
}

/// 最近导入批次（含已撤销；按时间倒序）。
pub(crate) fn list_import_batches(
    book_id: i64,
    limit: i64,
) -> Result<Vec<ImportBatchDto>, BridgeError> {
    with_conn(|conn| list_import_batches_on(conn, book_id, limit))
}

/// 连接级 [`list_import_batches`]。
pub(crate) fn list_import_batches_on(
    conn: &Connection,
    book_id: i64,
    limit: i64,
) -> Result<Vec<ImportBatchDto>, StorageError> {
    let mut stmt = conn.prepare(
        "SELECT id, source, file_name, created_ms, total, imported, skipped, status
         FROM import_batches WHERE book_id = ?1 ORDER BY created_ms DESC, id DESC LIMIT ?2",
    )?;
    let rows = stmt.query_map(rusqlite::params![book_id, limit.clamp(1, 100)], |row| {
        Ok(ImportBatchDto {
            id: row.get(0)?,
            source: row.get(1)?,
            file_name: row.get(2)?,
            created_ms: row.get(3)?,
            total: row.get(4)?,
            imported: row.get(5)?,
            skipped: row.get(6)?,
            status: row.get(7)?,
        })
    })?;
    Ok(rows.collect::<Result<Vec<_>, _>>()?)
}

/// 撤销导入批次（软删该批次明细与派生行，重算余额；返回删除行数）。
pub(crate) fn undo_import_batch(batch_id: i64) -> Result<i64, BridgeError> {
    with_writable_book_resolved_gate(
        |conn| Ok(current_book_id(conn)),
        |conn| {
            let book_id = current_book_id(conn);
            let n = rstar_storage::csvio::undo_import_batch(conn, book_id, batch_id)?;
            Ok(i64::try_from(n).unwrap_or(0))
        },
    )
}

/// 文件名时间戳（本地无关；`YYYYMMDD-HHmmss`，UTC）。
pub(crate) fn now_filename() -> String {
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0);
    let days = now.div_euclid(DAY_MS);
    let (y, m, d) = civil_from_days(days);
    let rem = now.rem_euclid(DAY_MS);
    format!(
        "{y:04}{m:02}{d:02}-{:02}{:02}{:02}",
        rem / 3_600_000,
        (rem % 3_600_000) / 60_000,
        (rem % 60_000) / 1_000
    )
}

/// 对刚生成的 `.db` 快照生成 `meta/<base>.meta.json`。
///
/// 绝不对活库调用；`manifest_version` 由同步侧传入（批次 1 尚未产生 manifest，
/// 传 0）。meta 放在 `meta/` 子目录，不进入云端 `.db`/`.rstar` 列表。
pub(crate) fn create_ledger_meta(
    db_path: String,
    photo_root: String,
    manifest_version: i64,
) -> Result<LedgerMetaDto, BridgeError> {
    let meta = rstar_storage::photo_sync::create_ledger_meta(
        std::path::Path::new(&db_path),
        std::path::Path::new(&photo_root),
        manifest_version,
    )?;
    Ok(LedgerMetaDto {
        path: meta.path.to_string_lossy().into_owned(),
        ledger_name: meta.ledger_name,
        ledger_sha256: meta.ledger_sha256,
        created_ms: meta.created_ms,
        schema_version: meta.schema_version,
        detail_count: meta.detail_count,
        amount_sum_cents: meta.amount_sum_cents,
        photo_manifest_version: meta.photo_manifest_version,
        photo_key_set_sha256: meta.photo_key_set_sha256,
        photo_count: meta.photo_count,
        missing_photo_keys: meta.missing_photo_keys,
    })
}

pub(crate) fn validate_ledger_staging(
    staged_db_path: &str,
    staged_photos_dir: &str,
) -> Result<(std::path::PathBuf, std::path::PathBuf), BridgeError> {
    let (_db_path, staging_root, _photo_root) = rstar_paths()?;
    std::fs::create_dir_all(&staging_root).map_err(|e| BridgeError {
        message: format!("创建恢复暂存目录失败: {e}"),
    })?;
    let root = staging_root.canonicalize().map_err(|_| BridgeError {
        message: "恢复暂存目录不可用".into(),
    })?;
    let staged_db = std::path::Path::new(staged_db_path)
        .canonicalize()
        .map_err(|_| BridgeError {
            message: "配对恢复缺少暂存库 db.sqlite".into(),
        })?;
    let staged_photos = std::path::Path::new(staged_photos_dir)
        .canonicalize()
        .map_err(|_| BridgeError {
            message: "配对恢复缺少暂存照片目录".into(),
        })?;
    if !staged_db.starts_with(&root) || !staged_photos.starts_with(&root) {
        return Err(BridgeError {
            message: "非法暂存路径：必须在恢复暂存目录内".into(),
        });
    }
    let staging = staged_db
        .parent()
        .ok_or_else(|| BridgeError {
            message: "暂存库缺少父目录".into(),
        })?
        .to_path_buf();
    if staged_photos.parent() != Some(staging.as_path()) {
        return Err(BridgeError {
            message: "暂存库与照片目录必须在同一暂存目录".into(),
        });
    }
    Ok((staged_db, staging))
}

pub(crate) fn inspect_ledger_internal(
    staged_db_path: &str,
    staged_photos_dir: &str,
    allow_missing: bool,
    target: Option<(&str, &str)>,
) -> Result<LedgerInspectInternal, BridgeError> {
    let (staged_db, staging) = validate_ledger_staging(staged_db_path, staged_photos_dir)?;
    let missing_photo_keys = {
        let conn =
            Connection::open_with_flags(&staged_db, rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY)
                .map_err(BridgeError::from)?;
        let refs = rstar_storage::photo_sync::referenced_keys(&conn).map_err(BridgeError::from)?;
        let photos_dir = staging.join("photos");
        refs.keys()
            .filter(|key| !photos_dir.join(key).is_file())
            .cloned()
            .collect::<Vec<_>>()
    };
    if !allow_missing && !missing_photo_keys.is_empty() {
        let preview = missing_photo_keys
            .iter()
            .take(5)
            .cloned()
            .collect::<Vec<_>>()
            .join(", ");
        return Err(BridgeError {
            message: format!(
                "缺少 {} 张照片，未提交：{preview}{}",
                missing_photo_keys.len(),
                if missing_photo_keys.len() > 5 {
                    "…"
                } else {
                    ""
                }
            ),
        });
    }
    let source_digest =
        rstar_storage::backup::file_sha256(&staged_db).map_err(BridgeError::from)?;
    // 临时沙箱不能依赖 env temp_dir（Android 不可写），放暂存库同目录工作区并随守卫清理。
    let workspace = crate::temp_workspace::TempWorkspace::create_for_db_path(
        &staged_db,
        "rstar-ledger-preview",
    )
    .map_err(|err| BridgeError::from(StorageError::Io(err)))?;
    let tmp = workspace.path();
    let insp = rstar_storage::backup::inspect_legacy_snapshot(&staged_db, &tmp.join("sandbox"));
    drop(workspace);
    let insp = insp.map_err(BridgeError::from)?;
    let version = insp.original_schema_version;
    let (target_fp, target_digest) = match target {
        Some((fp, d)) => (fp.to_string(), d.to_string()),
        None => (String::new(), String::new()),
    };
    let (migration_required, preview, preview_digest, token, expected) =
        if version < rstar_storage::migrate::SCHEMA_VERSION {
            let mut preview = insp.migration_preview.clone().ok_or_else(|| BridgeError {
                message: "MIGRATION_ERR:not_pending: 无法生成迁移预览".into(),
            })?;
            preview.source_digest = source_digest.clone();
            let logical = insp.logical_state_digest.clone().unwrap_or_default();
            let deleted = insp.expected_deleted_ids.clone();
            let preview_digest = rstar_storage::restore_bundle::preview_digest_for(
                "ledger_restore",
                &source_digest,
                version,
                &logical,
                &deleted,
            );
            let token = rstar_storage::restore_bundle::confirm_token_for(
                "ledger_restore",
                &source_digest,
                version,
                &logical,
                &deleted,
                &target_fp,
                &target_digest,
            );
            let expected = if version == 12 {
                rstar_storage::migrate::MigrationExpectation::new_v12_to_v13(
                    source_digest.clone(),
                    logical,
                )
            } else {
                rstar_storage::migrate::MigrationExpectation::new(
                    version,
                    source_digest.clone(),
                    logical,
                    deleted,
                )
            };
            let mut preview_dto = preview_dto_from(&preview);
            preview_dto.preview_digest = preview_digest.clone();
            preview_dto.confirm_token = token.clone();
            (
                true,
                Some(preview_dto),
                preview_digest,
                Some(token),
                Some(expected),
            )
        } else {
            let preview_digest = rstar_storage::restore_bundle::preview_digest_for(
                "ledger_restore",
                &source_digest,
                version,
                "",
                &[],
            );
            (false, None, preview_digest, None, None)
        };
    Ok(LedgerInspectInternal {
        dto: LedgerRestoreInspectDto {
            migration_required,
            schema_version: i64::from(version),
            migration_preview: preview,
            confirm_token: token,
            source_digest,
            target_digest,
            preview_digest,
            missing_photo_keys,
            detail_count: insp.detail_count,
            amount_sum_cents: insp.amount_sum_cents,
        },
        expected,
        staging,
    })
}

/// 预检云端配对恢复的暂存库（沙箱副本，不修改暂存候选）。
pub(crate) fn inspect_ledger_restore(
    staged_db_path: String,
    staged_photos_dir: String,
    _now_ms: i64,
    allow_missing: bool,
) -> Result<LedgerRestoreInspectDto, BridgeError> {
    let target = with_conn(|conn| {
        let (fp, d) = rstar_storage::restore_bundle::target_digests(conn)?;
        Ok((fp, d))
    })?;
    let insp = inspect_ledger_internal(
        &staged_db_path,
        &staged_photos_dir,
        allow_missing,
        Some((&target.0, &target.1)),
    )?;
    Ok(insp.dto)
}

/// 提交云端配对恢复。
///
/// `staged_db_path` 与 `staged_photos_dir` 必须位于 `<app support>/rstar-restore-staging`
/// 下的同一个暂存目录：`db.sqlite` + `photos/<key>`。照片已由 Dart 下载并按
/// meta/manifest 校验；这里复用 `.rstar` 的整组提交内核完成原子换库/换代。
/// 缺图且 `allow_missing=false` 时拒绝并列出缺失键，绝不静默缺图。
pub(crate) fn commit_ledger_restore(
    staged_db_path: String,
    staged_photos_dir: String,
    now_ms: i64,
    allow_missing: bool,
    confirm_token: Option<String>,
) -> Result<LedgerRestoreDto, BridgeError> {
    let (db_path, _staging_root, photo_root) = rstar_paths()?;
    let safety = db_path
        .parent()
        .ok_or_else(|| BridgeError {
            message: "主库路径缺少父目录".into(),
        })?
        .join("rstar-restore-safety");
    // 先拿独占写门，再在写门内读取 target_digests、复验 inspect/token 并提交恢复，
    // 彻底消除锁外验 token 的 TOCTOU 窗口与嵌套取门风险。
    let gate = crate::recovery_gate::enter("db_restore")?;
    let outcome = {
        let mut guard = CONN.lock().unwrap_or_else(|poisoned| {
            eprintln!("[rstar] CONN mutex poisoned，恢复连接（上一个持有者 panic）");
            poisoned.into_inner()
        });
        let target = {
            let conn = guard.as_ref().ok_or(BridgeError {
                message: "数据库未打开：请先调用 open_db".into(),
            })?;
            rstar_storage::restore_bundle::target_digests(conn).map_err(BridgeError::from)?
        };
        let insp = inspect_ledger_internal(
            &staged_db_path,
            &staged_photos_dir,
            allow_missing,
            Some((&target.0, &target.1)),
        )?;
        if insp.dto.migration_required {
            let expected_token = insp.dto.confirm_token.as_deref().unwrap_or("");
            match confirm_token.as_deref() {
                None => {
                    return Err(migration_err(
                        "confirmation_required",
                        "旧账本恢复需要迁移确认令牌",
                    ));
                }
                Some(t) if t.trim().is_empty() => {
                    return Err(migration_err(
                        "confirmation_required",
                        "旧账本恢复需要迁移确认令牌",
                    ));
                }
                Some(t) if t != expected_token => {
                    if t.starts_with("ledger_restore:") {
                        return Err(BridgeError::from(StorageError::PreviewChanged));
                    }
                    return Err(migration_err(
                        "confirmation_required",
                        "确认令牌无效或已过期",
                    ));
                }
                Some(_) => {}
            }
        }
        let outcome = rstar_storage::restore_bundle::commit_ledger_restore_confirmed(
            &mut guard,
            &db_path,
            &photo_root,
            &safety,
            &insp.staging,
            now_ms,
            allow_missing,
            insp.expected.as_ref(),
            open_db_file,
        )?;
        if let Some(conn) = guard.as_ref() {
            seed::ensure_preset_currencies(conn)?;
            // 恢复旧备份后按现行口径幂等对账存量待报销余额（无待报销零写入）。
            AccountRepo::reconcile_pending_reimburse_balances(conn)?;
        }
        outcome
    };
    drop(gate);
    let epoch_info =
        rstar_storage::photo_sync::read_db_epoch(&db_path).map_err(BridgeError::from)?;
    let (epoch, at_ms) = epoch_info.map(|e| (e.epoch, e.at_ms)).unwrap_or((0, 0));
    Ok(LedgerRestoreDto {
        safety_copy: outcome
            .restore
            .safety_copy
            .map(|p| p.to_string_lossy().into_owned())
            .unwrap_or_default(),
        photos_generation: outcome.restore.photos_generation.unwrap_or_default(),
        missing_photo_keys: outcome.missing_photo_keys,
        epoch,
        at_ms,
        replaced: outcome.restore.replaced,
    })
}
