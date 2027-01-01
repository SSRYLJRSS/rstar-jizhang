//! 本地备份 / 恢复（WP-23b，ADR-0019 D1/D2）。
//!
//! - 备份 = `VACUUM INTO` 生成的一致性快照（单文件 `.db`）+ 同名 `.json` 清单；
//! - 目录由调用方给出（Android 为应用外置 files 目录，Dart 经 path_provider 取）；
//! - 恢复前由 bridge 先生成 `rstar-before-restore-*.db` 安全副本，再覆盖主库；
//! - 候选恢复在**同文件系统临时副本**上迁移/校验，通过后原子 rename 替换主库；
//! - 任一失败自动回滚到恢复前主库并重开连接（RP-12，ADR-0030）；
//! - 路径只允许落在显式允许的目录集合内（规范化后 `starts_with` 校验，防目录穿越）。

use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

use rusqlite::{Connection, OpenFlags};

use crate::migrate::{current_version, SCHEMA_VERSION};
use crate::timeutil::{civil_from_days, DAY_MS};
use crate::StorageError;

/// 备份文件前缀。
pub const BACKUP_PREFIX: &str = "rstar-";
/// 恢复前安全副本前缀。
pub const SAFETY_PREFIX: &str = "rstar-before-restore-";
/// v12 迁移前安全备份前缀（与恢复安全副本一起排除在备份列表外）。
pub const V12_SAFETY_PREFIX: &str = "rstar-before-v12-";
/// v13 迁移前安全备份前缀（ADR-0086；排除在普通备份列表外，供救援流程扫描）。
pub const V13_SAFETY_PREFIX: &str = "rstar-v13-safety-";
/// 待确认迁移 sidecar（与主库同目录；pending 状态由 bridge 写入/清理）。
pub const MIGRATION_SIDECAR_FILE: &str = "rstar-v12-migration-preview.json";
/// 毫秒/小时/分钟。
const HOUR_MS: i64 = 3_600_000;
const MIN_MS: i64 = 60_000;

/// 恢复候选必须具备的核心表（缺一不可；RP-12；v10 及更早）。
const REQUIRED_TABLES: &[&str] = &[
    "books",
    "currencies",
    "categories",
    "accounts",
    "details",
    "configs",
];

/// v11+ 恢复候选必备表：旧核心表 + 多币种汇率缓存表（ADR-0077）。
const REQUIRED_TABLES_V11: &[&str] = &[
    "books",
    "currencies",
    "categories",
    "accounts",
    "details",
    "configs",
    "exchange_rates",
];

/// 恢复时同类临时文件名的唯一序号（避免并发恢复撞名）。
static RESTORE_SEQ: AtomicU64 = AtomicU64::new(0);

/// 一份备份的元信息。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BackupInfo {
    /// 绝对路径
    pub path: PathBuf,
    /// 文件名
    pub name: String,
    /// 字节大小
    pub size_bytes: i64,
    /// 创建时间（毫秒 UTC，取自文件名时间戳）
    pub created_ms: i64,
    /// 未删明细笔数
    pub detail_count: i64,
    /// 未删明细金额合计（分）
    pub amount_sum_cents: i64,
    /// 库 schema 版本
    pub schema_version: i64,
    /// 是否可恢复（结构完整且版本不高于当前）
    pub valid: bool,
    /// 是否来自旧品牌目录/前缀（只读兼容：可恢复、不可删除）
    pub legacy: bool,
}

/// 时间戳 → 文件名片段 `YYYYMMDD-HHmmss`（UTC；文件名仅用于排序/识别）。
fn stamp(now_ms: i64) -> String {
    let days = now_ms.div_euclid(DAY_MS);
    let (y, m, d) = civil_from_days(days);
    let rem = now_ms.rem_euclid(DAY_MS);
    format!(
        "{y:04}{m:02}{d:02}-{:02}{:02}{:02}",
        rem / HOUR_MS,
        (rem % HOUR_MS) / MIN_MS,
        (rem % MIN_MS) / 1_000
    )
}

/// 设备授权/会话键：不进可导出快照，恢复时也不采纳外来值。
///
/// 这些键代表「这台设备的一次授权」；跨设备复制既无意义也泄露凭据。
/// 当前登录态以单键 token 包为准，必须与旧分键、drive/folder 一起保留或
/// 剔除，否则本机恢复后会掉登录。`alipan_auto`/`alipan_keep` 等偏好不在
/// 其中，随库迁移。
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

/// 永不入包的本机配置精确键：凭据、联网/隐私同意与明确命名的运行态键。
///
/// 与 [`EXCLUDED_CONFIG_PREFIXES`] 共同构成写包剔除、恢复保留本机值的单一事实源。
/// 未知键不在此列：只原样留在账本库，不进入将来的设置域白名单。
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
];

/// 永不入包的本机配置前缀：云同步游标、备份运行态、照片同步、汇率缓存、
/// 节假日缓存与草稿临时态。匹配任一前缀即整体剔除。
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
];

/// 配置键是否属于永不入包的本机值（写包剔除、恢复保留本机值共用）。
///
/// 只做精确/前缀命中；`alipan_auto`、`alipan_keep`、`alipan_upload_mode`、
/// `cloud_include_bundle`、`backup_wifi_only`、`fx_recent_currency_ids` 等偏好键
/// 与账本上下文键不在此列，继续随库迁移。
pub fn is_excluded_config_key(key: &str) -> bool {
    CLOUD_CREDENTIAL_KEYS.contains(&key)
        || EXCLUDED_CONFIG_EXACT_KEYS.contains(&key)
        || EXCLUDED_CONFIG_PREFIXES
            .iter()
            .any(|prefix| key.starts_with(prefix))
}

fn delete_excluded_config_keys(conn: &Connection) -> Result<(), StorageError> {
    for key in CLOUD_CREDENTIAL_KEYS
        .iter()
        .chain(EXCLUDED_CONFIG_EXACT_KEYS)
    {
        conn.execute("DELETE FROM configs WHERE key = ?1", [key])?;
    }
    for prefix in EXCLUDED_CONFIG_PREFIXES {
        conn.execute(
            "DELETE FROM configs WHERE substr(key, 1, ?1) = ?2",
            rusqlite::params![prefix.chars().count() as i64, prefix],
        )?;
    }
    let mut stmt = conn.prepare("SELECT key FROM configs")?;
    let rows = stmt.query_map([], |r| r.get::<_, String>(0))?;
    for key in rows {
        let key = key?;
        if is_excluded_config_key(&key) {
            return Err(StorageError::Invalid(format!("排除配置清理失败：{key}")));
        }
    }
    Ok(())
}

/// 从私有副本/快照副本删除全部排除配置键，返回删除后的剩余校验结果。
///
/// 只动 `configs`，业务表与保留/未知键原样不变；任何排除键残留都报错，
/// 防止 SQL 口径变化时静默把凭据或隐私状态带进包。
pub(crate) fn strip_excluded_configs(conn: &Connection) -> Result<(), StorageError> {
    let tx = conn.unchecked_transaction()?;
    delete_excluded_config_keys(conn)?;
    tx.commit()?;
    Ok(())
}

/// 捕获本机全部排除键的现值（恢复前调用，用于换库后原样写回）。
pub(crate) fn capture_excluded_configs(
    conn: &Connection,
) -> Result<Vec<(String, String)>, StorageError> {
    let mut stmt = conn.prepare("SELECT key, value FROM configs ORDER BY key")?;
    let rows = stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))?;
    let mut out = Vec::new();
    for row in rows {
        let (key, value) = row?;
        if is_excluded_config_key(&key) {
            out.push((key, value));
        }
    }
    Ok(out)
}

/// 恢复后写回本机排除键：先清掉候选/旧包里夹带的同名键，再写回本机现值。
///
/// 本机原本缺失的排除键保持缺失，绝不采纳外来凭据/隐私开关；失败时由调用方
/// 回滚整库。
pub(crate) fn restore_excluded_configs(
    conn: &Connection,
    saved: &[(String, String)],
) -> Result<(), StorageError> {
    let tx = conn.unchecked_transaction()?;
    delete_excluded_config_keys(conn)?;
    for (key, value) in saved {
        if !is_excluded_config_key(key) {
            continue;
        }
        conn.execute(
            "INSERT INTO configs(key, value) VALUES (?1, ?2)
             ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            rusqlite::params![key, value],
        )?;
    }
    tx.commit()?;
    Ok(())
}

/// 把本机排除键写进候选副本（换库前调用，消除「已换库但未写回」崩溃窗口）。
fn apply_local_excluded_configs(
    candidate: &Path,
    local: &[(String, String)],
) -> Result<(), StorageError> {
    let conn = Connection::open(candidate)?;
    restore_excluded_configs(&conn, local)
}

/// 备份文件名时间戳片段（`YYYYMMDD-HHmmss`，UTC）；调用方传入 `now_ms`。
pub fn filename_stamp(now_ms: i64) -> String {
    stamp(now_ms)
}

/// 在 `dir` 内为 `base.ext` 选择不覆盖已有文件的名称；撞名追 `-1`、`-2`、`-3`…。
pub fn unique_backup_name(dir: &Path, base: &str, ext: &str) -> String {
    let mut name = format!("{base}.{ext}");
    let mut n = 1u32;
    while dir.join(&name).exists() {
        name = format!("{base}-{n}.{ext}");
        n = n.saturating_add(1);
    }
    name
}

/// 生成一次备份（`dir/rstar-<时间戳>.db` + `.json`），返回元信息。
pub fn create_snapshot(
    conn: &Connection,
    dir: &Path,
    now_ms: i64,
    app_version: &str,
) -> Result<BackupInfo, StorageError> {
    std::fs::create_dir_all(dir)?;
    let base = format!("{BACKUP_PREFIX}{}", stamp(now_ms));
    let name = unique_backup_name(dir, &base, "db");
    let dest = dir.join(&name);
    vacuum_into(conn, &dest)?;
    // 可导出快照（也是云上传候选）不带凭据/隐私/运行态：只清副本，源库不变。
    {
        let snap = Connection::open(&dest)?;
        strip_excluded_configs(&snap)?;
    }
    let info = read_meta(&dest, now_ms)?;
    // 清单（人读元数据；恢复时以库内 PRAGMA/计数为准）
    let manifest = format!(
        "{{\"schema_version\":{},\"detail_count\":{},\"amount_sum_cents\":{},\
          \"created_ms\":{},\"app_version\":\"{}\"}}",
        info.schema_version,
        info.detail_count,
        info.amount_sum_cents,
        now_ms,
        app_version.replace('"', "")
    );
    std::fs::write(dest.with_extension("json"), manifest)?;
    Ok(info)
}

/// 与主库同目录的 pending 迁移 sidecar 路径。
pub fn migration_sidecar_path(db_path: &Path) -> PathBuf {
    db_path
        .parent()
        .unwrap_or_else(|| Path::new("."))
        .join(MIGRATION_SIDECAR_FILE)
}

/// 恢复前安全副本（`rstar-before-restore-<时间戳>.db`；不进备份列表）。
pub fn create_safety_copy(
    conn: &Connection,
    dir: &Path,
    now_ms: i64,
) -> Result<PathBuf, StorageError> {
    create_safety_copy_with_prefix(conn, dir, SAFETY_PREFIX, now_ms)
}

/// 生成 v12 迁移前安全备份（`rstar-before-v12-<时间戳>.db`；不进备份列表）。
pub fn create_v12_safety_copy(
    conn: &Connection,
    dir: &Path,
    now_ms: i64,
) -> Result<PathBuf, StorageError> {
    create_safety_copy_with_prefix(conn, dir, V12_SAFETY_PREFIX, now_ms)
}

/// 生成 v13 迁移前安全备份（`rstar-v13-safety-<时间戳>.db`；不进备份列表）。
pub fn create_v13_safety_copy(
    conn: &Connection,
    dir: &Path,
    now_ms: i64,
) -> Result<PathBuf, StorageError> {
    create_safety_copy_with_prefix(conn, dir, V13_SAFETY_PREFIX, now_ms)
}

/// 原子安全副本：`VACUUM INTO` 唯一 `.tmp` → 校验 → rename 为最终 `.db`。
///
/// 失败清理本次 `.tmp`，绝不留下半成品最终文件。
pub fn create_safety_copy_with_prefix(
    conn: &Connection,
    dir: &Path,
    prefix: &str,
    now_ms: i64,
) -> Result<PathBuf, StorageError> {
    std::fs::create_dir_all(dir)?;
    let base = format!("{prefix}{}", stamp(now_ms));
    let name = unique_backup_name(dir, &base, "db");
    let dest = dir.join(&name);
    let tmp = dir.join(format!(".{name}.tmp"));
    let _ = std::fs::remove_file(&tmp);
    if let Err(e) = vacuum_into(conn, &tmp) {
        let _ = std::fs::remove_file(&tmp);
        return Err(e);
    }
    if let Err(e) = validate_snapshot(&tmp) {
        let _ = std::fs::remove_file(&tmp);
        return Err(e);
    }
    if let Err(e) = std::fs::rename(&tmp, &dest) {
        let _ = std::fs::remove_file(&tmp);
        return Err(e.into());
    }
    Ok(dest)
}

/// 旧备份沙箱预检结果（不改原文件/候选）。
#[derive(Debug, Clone)]
pub struct LegacySnapshotInspect {
    /// 原快照 schema 版本
    pub original_schema_version: i32,
    /// 迁移预览（`< SCHEMA_VERSION` 时存在；v1..v11 为清理形状，v12 为零删除结构升级）
    pub migration_preview: Option<crate::legacy_v12::MigrationPreview>,
    /// v11/v12 形状上的逻辑状态摘要（`< SCHEMA_VERSION` 时存在）
    pub logical_state_digest: Option<String>,
    /// 排序后的删除集合 D（`< SCHEMA_VERSION` 时存在；v12 恒为空）
    pub expected_deleted_ids: Vec<i64>,
    /// 原快照未删明细数
    pub detail_count: i64,
    /// 原快照未删明细金额合计（分）
    pub amount_sum_cents: i64,
    /// 账本数
    pub book_count: i64,
    /// 当前账本 id（配置缺失/失效时按 `sort,id` 取首个未删账本）
    pub current_book_id: i64,
}

/// 在独立沙箱副本上预检旧快照：`< 12` 在沙箱 `migrate_up_to(11)` 并分类，
/// `== 12` 生成零删除结构升级预览与退款/孤儿统计。
///
/// 原文件只读；沙箱目录由调用方创建/清理。
pub fn inspect_legacy_snapshot(
    snapshot: &Path,
    sandbox_dir: &Path,
) -> Result<LegacySnapshotInspect, StorageError> {
    validate_snapshot(snapshot)?;
    let (original_schema_version, detail_count, amount_sum_cents, book_count) = {
        let conn = Connection::open_with_flags(snapshot, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
        let version = crate::migrate::current_version(&conn)?;
        let (count, sum): (i64, i64) = conn.query_row(
            "SELECT COUNT(*), COALESCE(SUM(amount_cents), 0) FROM details WHERE deleted = 0",
            [],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )?;
        let books: i64 = conn.query_row("SELECT COUNT(*) FROM books", [], |r| r.get(0))?;
        (version, count, sum, books)
    };
    let current_book_id = {
        let conn = Connection::open_with_flags(snapshot, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
        let saved: Option<String> = conn
            .query_row(
                "SELECT value FROM configs WHERE key = 'current_book_id'",
                [],
                |r| r.get(0),
            )
            .ok();
        let parsed = saved.and_then(|s| s.parse::<i64>().ok());
        let valid = parsed.filter(|id| {
            conn.query_row(
                "SELECT COUNT(*) FROM books WHERE id = ?1 AND deleted = 0",
                [id],
                |r| r.get::<_, i64>(0),
            )
            .unwrap_or(0)
                == 1
        });
        valid
            .or_else(|| {
                conn.query_row(
                    "SELECT id FROM books WHERE deleted = 0 ORDER BY sort, id LIMIT 1",
                    [],
                    |r| r.get(0),
                )
                .ok()
            })
            .unwrap_or(1)
    };
    let (migration_preview, logical_state_digest, expected_deleted_ids) =
        if original_schema_version < 12 {
            std::fs::create_dir_all(sandbox_dir)?;
            let sandbox = sandbox_dir.join("sandbox.sqlite");
            std::fs::copy(snapshot, &sandbox)?;
            let conn = Connection::open(&sandbox)?;
            if original_schema_version < 11 {
                crate::migrate::migrate_up_to(&conn, 11)?;
            }
            let cls = crate::legacy_v12::classify_v11(&conn)?;
            let mut preview = cls.preview;
            preview.source_schema_version = original_schema_version;
            preview.source_digest = file_sha256(snapshot)?;
            drop(conn);
            let _ = std::fs::remove_file(&sandbox);
            for suffix in ["-wal", "-shm", "-journal"] {
                let _ = std::fs::remove_file(format!("{}{suffix}", sandbox.display()));
            }
            (
                Some(preview),
                Some(cls.logical_state_digest),
                cls.deleted_ids,
            )
        } else if original_schema_version == 12 {
            let conn = Connection::open_with_flags(snapshot, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
            let stats = crate::migrate_v13::inspect_v12_refund_stats(&conn)?;
            let digest = crate::migrate_v13::v12_logical_state_digest(&conn)?;
            drop(conn);
            let preview = crate::legacy_v12::MigrationPreview {
                source_schema_version: 12,
                source_digest: file_sha256(snapshot)?,
                remaining_details_count: detail_count,
                remaining_amount_sum: amount_sum_cents,
                source_details_count: detail_count,
                source_amount_sum: amount_sum_cents,
                refund_rows_count: stats.refund_rows_count,
                orphan_count: stats.total_orphan_count(),
                has_changes: stats.refund_rows_count > 0,
                announcement_required: false,
                ..Default::default()
            };
            (Some(preview), Some(digest), Vec::new())
        } else if original_schema_version > SCHEMA_VERSION {
            return Err(StorageError::Invalid(format!(
                "MIGRATION_ERR:future_version: 备份 schema v{original_schema_version} 高于当前支持"
            )));
        } else {
            (None, None, Vec::new())
        };
    Ok(LegacySnapshotInspect {
        original_schema_version,
        migration_preview,
        logical_state_digest,
        expected_deleted_ids,
        detail_count,
        amount_sum_cents,
        book_count,
        current_book_id,
    })
}

/// 已确认恢复的候选准备结果（独立 work 副本，尚未迁移）。
#[derive(Debug, Clone)]
pub struct ConfirmedCandidate {
    /// 原始备份路径（canonical）
    pub original: PathBuf,
    /// 主库同目录 work 副本
    pub work: PathBuf,
    /// 原快照 sha256
    pub source_digest: String,
    /// 原 schema 版本
    pub schema_version: i32,
    /// 原快照未删明细数
    pub detail_count: i64,
    /// 原快照未删明细金额合计（分）
    pub amount_sum_cents: i64,
}

/// 校验原始 path allowlist 并复制到主库同目录独立 work 副本（不提前迁移）。
pub fn prepare_confirmed_candidate(
    backup_roots: &[PathBuf],
    candidate: &Path,
    db_path: &Path,
) -> Result<ConfirmedCandidate, StorageError> {
    let original = ensure_inside_roots(backup_roots, candidate)?;
    validate_snapshot(&original)?;
    let info = read_meta(&original, 0)?;
    let work = unique_sibling(db_path, "restore");
    if let Err(e) = std::fs::copy(&original, &work) {
        let _ = std::fs::remove_file(&work);
        return Err(StorageError::Invalid(format!(
            "复制备份到临时文件失败: {e}"
        )));
    }
    let source_digest = match file_sha256(&original) {
        Ok(d) => d,
        Err(e) => {
            remove_with_sidecars(&work);
            return Err(e);
        }
    };
    Ok(ConfirmedCandidate {
        original,
        work,
        source_digest,
        schema_version: info.schema_version as i32,
        detail_count: info.detail_count,
        amount_sum_cents: info.amount_sum_cents,
    })
}

/// 生成用于 pending 迁移预检的只读快照（`VACUUM INTO`，含未 checkpoint WAL）。
///
/// 返回 `(快照路径, sha256)`；不修改主库文件内容（只读事务）。
pub fn create_preview_snapshot(
    db_path: &Path,
    dir: &Path,
) -> Result<(PathBuf, String), StorageError> {
    std::fs::create_dir_all(dir)?;
    let dest = dir.join("preview-snapshot.sqlite");
    let _ = std::fs::remove_file(&dest);
    let conn = Connection::open_with_flags(db_path, OpenFlags::SQLITE_OPEN_READ_WRITE)?;
    conn.execute_batch("PRAGMA busy_timeout = 5000;")?;
    if let Err(e) = conn.execute("VACUUM INTO ?1", [dest.to_string_lossy().as_ref()]) {
        let _ = std::fs::remove_file(&dest);
        return Err(e.into());
    }
    drop(conn);
    let digest = file_sha256(&dest)?;
    Ok((dest, digest))
}

/// 完整文件 SHA-256（hex，小写）。
pub fn file_sha256(path: &Path) -> Result<String, StorageError> {
    use sha2::{Digest, Sha256};
    let mut f = std::fs::File::open(path)?;
    let mut h = Sha256::new();
    let mut buf = [0u8; 64 * 1024];
    loop {
        let n = f.read(&mut buf)?;
        if n == 0 {
            break;
        }
        h.update(&buf[..n]);
    }
    Ok(format!("{:x}", h.finalize()))
}

/// 生成一致性快照到 `dest`。
///
/// `VACUUM INTO` 会按 SQLite 文件语义写入目标；Android 的外置存储（FUSE
/// 挂载的 `Android/data/<pkg>/files`）上直接写可能因文件锁/临时文件受限而
/// 失败，因此先输出到数据库所在目录（应用内部存储）的临时文件，再复制到
/// 目标目录。内存库（测试）没有文件路径，直接写目标。
fn vacuum_into(conn: &Connection, dest: &Path) -> Result<(), StorageError> {
    let scratch = db_file(conn)
        .and_then(|p| p.parent().map(Path::to_path_buf))
        .filter(|p| Some(p.as_path()) != dest.parent());
    let Some(scratch) = scratch else {
        conn.execute("VACUUM INTO ?1", [dest.to_string_lossy().as_ref()])?;
        return Ok(());
    };
    let tag = dest
        .file_name()
        .map(|n| n.to_string_lossy().to_string())
        .unwrap_or_else(|| "snap.db".to_string());
    let tmp = scratch.join(format!(".rstar-tmp-{}-{tag}", std::process::id()));
    let _ = std::fs::remove_file(&tmp);
    conn.execute("VACUUM INTO ?1", [tmp.to_string_lossy().as_ref()])?;
    let copied = std::fs::copy(&tmp, dest).map_err(StorageError::from);
    let _ = std::fs::remove_file(&tmp);
    copied?;
    Ok(())
}

/// 主库文件路径（`:memory:` 等无文件库返回 None）。
fn db_file(conn: &Connection) -> Option<PathBuf> {
    let mut stmt = conn.prepare("PRAGMA database_list").ok()?;
    let mut rows = stmt.query([]).ok()?;
    while let Some(row) = rows.next().ok()? {
        let name: String = row.get(1).ok()?;
        if name != "main" {
            continue;
        }
        let file: String = row.get(2).ok()?;
        if !file.is_empty() {
            return Some(PathBuf::from(file));
        }
    }
    None
}

/// 列出目录内的备份（新→旧；损坏/非本应用的 `.db` 标 `valid=false`）。
pub fn list_snapshots(dir: &Path) -> Result<Vec<BackupInfo>, StorageError> {
    let mut out: Vec<BackupInfo> = Vec::new();
    let read = match std::fs::read_dir(dir) {
        Ok(r) => r,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(out),
        Err(e) => return Err(e.into()),
    };
    for entry in read {
        let entry = entry?;
        let name = entry.file_name().to_string_lossy().to_string();
        // 只列正式备份；安全副本不进列表
        let is_backup = name.starts_with(BACKUP_PREFIX);
        if !is_backup
            || !name.ends_with(".db")
            || name.starts_with(SAFETY_PREFIX)
            || name.starts_with(V12_SAFETY_PREFIX)
            || name.starts_with(V13_SAFETY_PREFIX)
        {
            continue;
        }
        let path = entry.path();
        let created = mtime_ms(&entry).unwrap_or(0);
        match read_meta(&path, created) {
            Ok(info) => out.push(info),
            Err(_) => out.push(BackupInfo {
                path,
                name,
                size_bytes: 0,
                created_ms: created,
                detail_count: 0,
                amount_sum_cents: 0,
                schema_version: 0,
                valid: false,
                legacy: false,
            }),
        }
    }
    out.sort_by(|a, b| b.created_ms.cmp(&a.created_ms).then(b.name.cmp(&a.name)));
    Ok(out)
}

/// 校验备份文件（只读打开；结构 + 完整性 + 外键 + 版本）。
///
/// RP-12：不能只看 `details` 表——缺 `books/accounts/configs` 的残缺库、
/// 损坏页、外键悬空、未来 schema 版本都必须在覆盖主库前拒绝。
pub fn validate_snapshot(path: &Path) -> Result<BackupInfo, StorageError> {
    if !path.is_file() {
        return Err(StorageError::Invalid("备份文件不存在".into()));
    }
    if !has_sqlite_header(path)? {
        return Err(StorageError::Invalid("备份文件不是 SQLite 数据库".into()));
    }
    let conn = Connection::open_with_flags(path, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
    validate_open_connection(&conn)?;
    drop(conn);
    let info = read_meta(path, 0)?;
    if !info.valid {
        return Err(StorageError::Invalid(
            "备份文件不可用（版本过新或结构缺失）".into(),
        ));
    }
    Ok(info)
}

/// 对已打开的库做恢复级校验（必需表 + 完整性 + 外键 + 版本范围）。
pub fn validate_open_connection(conn: &Connection) -> Result<(), StorageError> {
    let version = i64::from(current_version(conn)?);
    if version <= 0 || version > i64::from(SCHEMA_VERSION) {
        return Err(StorageError::Invalid(format!(
            "备份 schema 版本不支持：{version}（当前 {SCHEMA_VERSION}）"
        )));
    }
    let required = if version >= 11 {
        REQUIRED_TABLES_V11
    } else {
        REQUIRED_TABLES
    };
    for table in required {
        let exists: i64 = conn.query_row(
            "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name=?1",
            [table],
            |r| r.get(0),
        )?;
        if exists == 0 {
            return Err(StorageError::Invalid(format!("备份缺少必需表：{table}")));
        }
    }
    // 完整性：integrity_check 正常只返回一行 "ok"；损坏时首行即错误文本。
    let integrity: String = conn.query_row("PRAGMA integrity_check", [], |r| r.get(0))?;
    if !integrity.eq_ignore_ascii_case("ok") {
        return Err(StorageError::Invalid(format!(
            "备份完整性校验失败：{integrity}"
        )));
    }
    // 外键：任一悬空行即拒绝（避免恢复后出现孤儿明细）。
    let mut stmt = conn.prepare("PRAGMA foreign_key_check")?;
    if stmt.exists([])? {
        return Err(StorageError::Invalid("备份存在外键悬空记录".into()));
    }
    // 至少要有一个账本与币种，否则恢复后无法确定当前账本。
    let books: i64 = conn.query_row("SELECT COUNT(*) FROM books", [], |r| r.get(0))?;
    if books == 0 {
        return Err(StorageError::Invalid("备份不含任何账本".into()));
    }
    let currencies: i64 = conn.query_row("SELECT COUNT(*) FROM currencies", [], |r| r.get(0))?;
    if currencies == 0 {
        return Err(StorageError::Invalid("备份不含任何币种".into()));
    }
    Ok(())
}

/// 文件头是否为 SQLite 3 格式。
fn has_sqlite_header(path: &Path) -> Result<bool, StorageError> {
    let mut file = std::fs::File::open(path)?;
    let mut header = [0u8; 16];
    match file.read_exact(&mut header) {
        Ok(()) => Ok(&header == b"SQLite format 3\0"),
        Err(e) if e.kind() == std::io::ErrorKind::UnexpectedEof => Ok(false),
        Err(e) => Err(e.into()),
    }
}

/// 校验 `path` 落在任一允许目录内（规范化后按目录前缀比较；防 `../` 穿越）。
///
/// 旧品牌目录按「只读兼容」显式列入允许集合，而不是放行任意父目录。
pub fn ensure_inside_roots(roots: &[PathBuf], path: &Path) -> Result<PathBuf, StorageError> {
    let target = path
        .canonicalize()
        .map_err(|_| StorageError::Invalid("备份文件不存在".into()))?;
    for root in roots {
        let Ok(root) = root.canonicalize() else {
            continue;
        };
        if target.starts_with(&root) {
            return Ok(target);
        }
    }
    Err(StorageError::Invalid(
        "非法路径：不在允许的备份目录内".into(),
    ))
}

/// 恢复流程（RP-12）：验证 → 安全副本 → 同盘临时副本迁移/校验 → 原子替换
/// → 重开并复验；失败自动回滚。`reopen` 由调用方提供（bridge 传给 `open`）。
pub fn restore_snapshot_with<F>(
    slot: &mut Option<Connection>,
    db_path: &Path,
    backup_roots: &[PathBuf],
    candidate: &Path,
    safety_dir: &Path,
    now_ms: i64,
    reopen: F,
) -> Result<(), StorageError>
where
    F: Fn(&Path) -> Result<Connection, StorageError>,
{
    restore_snapshot_with_safety(
        slot,
        db_path,
        backup_roots,
        candidate,
        safety_dir,
        now_ms,
        reopen,
    )
    .map(|_| ())
}

/// 普通恢复换库日志的魔数（与包恢复日志分开，互不覆盖）。
const DB_SWAP_JOURNAL_MAGIC: &str = "rstar-db-swap-v1";

/// 换库日志路径：与主库同目录，隐藏文件（不进入备份列表）。
fn db_swap_journal_path(db_path: &Path) -> PathBuf {
    let base = db_path
        .file_name()
        .map(|n| n.to_string_lossy().to_string())
        .unwrap_or_else(|| "ledger.db".to_string());
    db_path.with_file_name(format!(".{base}.restore-journal"))
}

/// 写换库阶段日志（先落盘再改文件，保证崩溃后能判定「旧库在哪、候选在哪」）。
fn write_db_swap_journal(
    db_path: &Path,
    phase: &str,
    rollback: &Path,
    work: &Path,
) -> Result<(), StorageError> {
    let text = format!(
        "{DB_SWAP_JOURNAL_MAGIC}\nphase={phase}\nrollback={}\nwork={}\n",
        rollback
            .file_name()
            .map(|n| n.to_string_lossy().to_string())
            .unwrap_or_default(),
        work.file_name()
            .map(|n| n.to_string_lossy().to_string())
            .unwrap_or_default(),
    );
    let path = db_swap_journal_path(db_path);
    let mut file = std::fs::File::create(&path)?;
    file.write_all(text.as_bytes())?;
    file.sync_all()?;
    Ok(())
}

/// 普通恢复换库日志的解析结果（供救援扫描读取，ADR-0087）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DbSwapJournal {
    /// 日志阶段（`renaming_old` / `installing` / `installed`）
    pub phase: String,
    /// `rollback=` 字段（已排除空串与路径穿越）
    pub rollback: Option<String>,
    /// `work=` 字段（已排除空串与路径穿越）
    pub work: Option<String>,
}

fn is_safe_journal_filename(name: &str) -> bool {
    !name.is_empty()
        && !name.contains('/')
        && !name.contains('\\')
        && !name.contains('\0')
        && !name.contains("..")
        && !name.starts_with(".restore-rollback-")
}

/// 只读解析 `.ledger.db.restore-journal`；不存在或魔数不符返回 `None`。
pub fn read_db_swap_journal(db_path: &Path) -> Option<DbSwapJournal> {
    let text = std::fs::read_to_string(db_swap_journal_path(db_path)).ok()?;
    let mut phase = String::new();
    let mut rollback = None;
    let mut work = None;
    let mut magic_ok = false;
    for line in text.lines() {
        let line = line.trim();
        if line == DB_SWAP_JOURNAL_MAGIC {
            magic_ok = true;
        } else if let Some(v) = line.strip_prefix("phase=") {
            phase = v.trim().to_string();
        } else if let Some(v) = line.strip_prefix("rollback=") {
            let trimmed = v.trim();
            if is_safe_journal_filename(trimmed) {
                rollback = Some(trimmed.to_string());
            }
        } else if let Some(v) = line.strip_prefix("work=") {
            let trimmed = v.trim();
            if is_safe_journal_filename(trimmed) {
                work = Some(trimmed.to_string());
            }
        }
    }
    magic_ok.then_some(DbSwapJournal {
        phase,
        rollback,
        work,
    })
}

/// 清除换库日志（提交完成或已回滚）。
pub fn clear_db_swap_journal(db_path: &Path) {
    let _ = std::fs::remove_file(db_swap_journal_path(db_path));
}

/// 清理主库旁的 `-wal` / `-shm` / `-journal` 旁路文件。
pub fn remove_db_sidecars(db_path: &Path) {
    remove_sidecars(db_path);
}

/// 删除文件及其 SQLite 旁路文件。
pub fn remove_file_with_sidecars(path: &Path) {
    remove_with_sidecars(path);
}

/// 是否存在未收敛的普通换库日志（供 `open_db` 写门内二次复验使用）。
pub fn has_pending_db_swap_journal(db_path: &Path) -> bool {
    db_swap_journal_path(db_path).exists()
}

/// 启动时收敛中断的普通恢复（两次 rename 之间的窗口）。
///
/// 阶段语义：
/// - `renaming_old`：旧库可能还没移走，也可能已移到 rollback；主库缺席时移回；
/// - `installing`：旧库已在 rollback。主库已出现 = 候选已就位（视为提交），
///   否则回落旧库并丢弃候选——未提交不把半成品当真；
/// - `installed`：候选已就位，主库存在即保留，否则从 rollback/work 兜底。
///
/// 没有日志时只做一次 `metadata` 检查，不触碰任何文件。
///
/// 返回是否实际执行了收敛（有自写日志；用于启动后 bump 同步 epoch）。
pub fn recover_pending_db_swap(db_path: &Path) -> Result<bool, StorageError> {
    // 旧版本库（1..=12）或存在 pending 迁移 sidecar：不移动/不替换任何文件或日志。
    if let Ok(version) = crate::peek_version(db_path) {
        if (1..=12).contains(&version) {
            return Ok(false);
        }
    }
    if migration_sidecar_path(db_path).exists() {
        return Ok(false);
    }
    let journal = db_swap_journal_path(db_path);
    let Ok(text) = std::fs::read_to_string(&journal) else {
        return Ok(false);
    };
    let mut phase = String::new();
    let mut rollback = None;
    let mut work = None;
    let mut magic_ok = false;
    for line in text.lines() {
        let line = line.trim();
        if line == DB_SWAP_JOURNAL_MAGIC {
            magic_ok = true;
        } else if let Some(v) = line.strip_prefix("phase=") {
            phase = v.trim().to_string();
        } else if let Some(v) = line.strip_prefix("rollback=") {
            rollback = Some(v.trim().to_string());
        } else if let Some(v) = line.strip_prefix("work=") {
            work = Some(v.trim().to_string());
        }
    }
    if !magic_ok {
        // 不是本模块写的日志：不猜，原样留待人工处理（不算执行了收敛）。
        return Ok(false);
    }
    let dir = db_path.parent().unwrap_or_else(|| Path::new("."));
    let rollback = rollback
        .filter(|n| !n.is_empty())
        .map(|n| dir.join(n))
        .filter(|p| p.exists());
    let work = work
        .filter(|n| !n.is_empty())
        .map(|n| dir.join(n))
        .filter(|p| p.exists());
    let db_ready = db_path
        .metadata()
        .map(|m| m.is_file() && m.len() > 0)
        .unwrap_or(false);

    let keep_new = matches!(phase.as_str(), "installing" | "installed") && db_ready;
    if keep_new {
        // 提交后、复验前崩溃：候选损坏时保留主库、回滚库、临时候选与恢复日志，
        // 绝不销毁现场或自动改名覆盖，交由救援流程显式处理。
        let usable = Connection::open(db_path)
            .ok()
            .map(|conn| validate_open_connection(&conn).is_ok())
            .unwrap_or(false);
        if !usable {
            return Err(StorageError::Invalid(
                "RESCUE_ERR:corrupt_candidate: 换库候选校验失败，已保留现场与回滚库，请进入救援流程"
                    .into(),
            ));
        }
    }
    if !keep_new {
        // 未提交/主库缺席：优先恢复旧库；没有旧库才用候选（首次安装）。
        if !db_ready {
            if let Some(rb) = rollback.as_ref() {
                let _ = std::fs::rename(rb, db_path);
            } else if let Some(wk) = work.as_ref() {
                let _ = std::fs::rename(wk, db_path);
            }
        }
    }
    remove_sidecars(db_path);
    if let Some(rb) = rollback {
        remove_with_sidecars(&rb);
    }
    if let Some(wk) = work {
        remove_with_sidecars(&wk);
    }
    clear_db_swap_journal(db_path);
    Ok(true)
}

/// 同 [`restore_snapshot_with`]，额外返回恢复前安全副本路径（I2 发布需要
/// 在结果里告知用户副本位置）。
pub fn restore_snapshot_with_safety<F>(
    slot: &mut Option<Connection>,
    db_path: &Path,
    backup_roots: &[PathBuf],
    candidate: &Path,
    safety_dir: &Path,
    now_ms: i64,
    reopen: F,
) -> Result<PathBuf, StorageError>
where
    F: Fn(&Path) -> Result<Connection, StorageError>,
{
    let candidate = ensure_inside_roots(backup_roots, candidate)?;
    validate_snapshot(&candidate)?;
    if slot.is_none() {
        return Err(StorageError::Invalid("数据库未打开".into()));
    }

    // 1) 恢复前安全副本（任何后续失败都保留，不删除）+ 本机会话快照
    let (safety, local_credentials) = {
        let conn = slot
            .as_ref()
            .ok_or_else(|| StorageError::Invalid("数据库未打开".into()))?;
        (
            create_safety_copy(conn, safety_dir, now_ms)?,
            capture_excluded_configs(conn)?,
        )
    };

    // 2) 候选复制到主库同目录（同一文件系统，保证 rename 原子）+ 迁移/校验
    let work = unique_sibling(db_path, "restore");
    if let Err(e) = std::fs::copy(&candidate, &work) {
        let _ = std::fs::remove_file(&work);
        return Err(StorageError::Invalid(format!(
            "复制备份到临时文件失败: {e}"
        )));
    }
    if let Err(e) = verify_candidate_copy(&work) {
        remove_with_sidecars(&work);
        return Err(e);
    }
    // 本机排除键在换库前写入候选副本：rename 后无论在哪一步崩溃，
    // 落盘的新库都不会残留包内凭据/隐私开关或丢失本机现值。
    if let Err(e) = apply_local_excluded_configs(&work, &local_credentials) {
        remove_with_sidecars(&work);
        return Err(e);
    }

    // 3) 关闭当前连接（WAL/SHM 一并清理）后原子替换。
    //    两次 rename 之间主库会短暂缺席；先写阶段日志，启动时据此收敛。
    *slot = None;
    remove_sidecars(db_path);
    let rollback = unique_sibling(db_path, "rollback");
    if let Err(e) = write_db_swap_journal(db_path, "renaming_old", &rollback, &work) {
        remove_with_sidecars(&work);
        if let Ok(conn) = reopen(db_path) {
            *slot = Some(conn);
        }
        return Err(StorageError::Invalid(format!("写入恢复日志失败: {e}")));
    }
    if let Err(e) = std::fs::rename(db_path, &rollback) {
        clear_db_swap_journal(db_path);
        remove_with_sidecars(&work);
        // 主库未被移动，直接重开恢复服务
        if let Ok(conn) = reopen(db_path) {
            *slot = Some(conn);
        }
        return Err(StorageError::Invalid(format!("准备替换主库失败: {e}")));
    }
    if let Err(e) = write_db_swap_journal(db_path, "installing", &rollback, &work) {
        // 旧库已在 rollback：搬回去再报错，不让日志缺失状态下继续换库。
        let _ = std::fs::rename(&rollback, db_path);
        clear_db_swap_journal(db_path);
        remove_with_sidecars(&work);
        if let Ok(conn) = reopen(db_path) {
            *slot = Some(conn);
        }
        return Err(StorageError::Invalid(format!("写入恢复日志失败: {e}")));
    }
    if let Err(e) = std::fs::rename(&work, db_path) {
        // 主库仍完整躺在 rollback 里，搬回去再重开。
        let restored = std::fs::rename(&rollback, db_path).is_ok();
        clear_db_swap_journal(db_path);
        remove_with_sidecars(&work);
        let reopened = if restored { reopen(db_path).ok() } else { None };
        *slot = reopened;
        return Err(StorageError::Invalid(format!(
            "替换主库失败: {e}{}",
            if restored {
                ""
            } else {
                "；回滚文件移动失败"
            }
        )));
    }
    // 候选已就位：此后崩溃按「已提交」处理（见 recover_pending_db_swap）。
    let _ = write_db_swap_journal(db_path, "installed", &rollback, &work);

    // 4) 重开新主库并做核心读验证；失败回滚旧库
    match reopen(db_path) {
        Ok(conn) => {
            if let Err(e) = validate_open_connection(&conn) {
                drop(conn);
                rollback_restore(slot, db_path, &rollback, &safety, &reopen)?;
                return Err(StorageError::Invalid(format!(
                    "恢复后校验失败，已回滚: {e}"
                )));
            }
            // 换库前已把本机排除键写进候选；重开后幂等复核，失败回滚。
            if let Err(e) = restore_excluded_configs(&conn, &local_credentials) {
                drop(conn);
                rollback_restore(slot, db_path, &rollback, &safety, &reopen)?;
                return Err(StorageError::Invalid(format!(
                    "恢复后写回本机会话失败，已回滚: {e}"
                )));
            }
            *slot = Some(conn);
            let _ = std::fs::remove_file(&rollback);
            clear_db_swap_journal(db_path);
            Ok(safety)
        }
        Err(e) => {
            rollback_restore(slot, db_path, &rollback, &safety, &reopen)?;
            Err(StorageError::Invalid(format!(
                "恢复后重新打开失败，已回滚: {e}"
            )))
        }
    }
}

/// 校验已迁移到 v13 的候选副本（不对旧候选调用 `migrate()`）。
fn verify_candidate_copy(work: &Path) -> Result<(), StorageError> {
    let conn = Connection::open(work)?;
    crate::apply_pragmas(&conn, false)?;
    let version = crate::migrate::current_version(&conn)?;
    if version != SCHEMA_VERSION {
        return Err(StorageError::Invalid(format!(
            "MIGRATION_ERR:invalid_target: 候选 schema v{version} 未迁移到 v{SCHEMA_VERSION}"
        )));
    }
    validate_open_connection(&conn)?;
    // 核心读验证：账本/账户/配置可读，避免「表在但内容不可读」。
    let _: i64 = conn.query_row("SELECT COUNT(*) FROM books", [], |r| r.get(0))?;
    let _: i64 = conn.query_row("SELECT COUNT(*) FROM accounts", [], |r| r.get(0))?;
    let _: i64 = conn.query_row("SELECT COUNT(*) FROM configs", [], |r| r.get(0))?;
    Ok(())
}

/// 安装已确认/已迁移到 v12 的候选副本并切换照片代（safety 由调用方先创建）。
///
/// 不重复创建 safety、不对旧候选调用 `migrate()`；写换库日志、原子替换、
/// 重开复验与失败回滚语义同 [`restore_snapshot_with_safety`]。
pub fn restore_prepared_with_safety<F>(
    slot: &mut Option<Connection>,
    db_path: &Path,
    work: &Path,
    safety: &Path,
    reopen: F,
) -> Result<(), StorageError>
where
    F: Fn(&Path) -> Result<Connection, StorageError>,
{
    verify_candidate_copy(work)?;
    let local_credentials = match slot.as_ref() {
        Some(conn) => capture_excluded_configs(conn)?,
        None => {
            return Err(StorageError::Invalid(
                "数据库未打开，无法保留本机排除配置".into(),
            ))
        }
    };
    // 本机排除键在换库前写入候选副本：rename 后无论在哪一步崩溃，
    // 落盘的新库都不会残留包内凭据/隐私开关或丢失本机现值。
    apply_local_excluded_configs(work, &local_credentials)?;
    let safety = safety.to_path_buf();
    let work = work.to_path_buf();
    // 3) 关闭当前连接（WAL/SHM 一并清理）后原子替换。
    //    两次 rename 之间主库会短暂缺席；先写阶段日志，启动时据此收敛。
    *slot = None;
    remove_sidecars(db_path);
    let rollback = unique_sibling(db_path, "rollback");
    if let Err(e) = write_db_swap_journal(db_path, "renaming_old", &rollback, &work) {
        remove_with_sidecars(&work);
        if let Ok(conn) = reopen(db_path) {
            *slot = Some(conn);
        }
        return Err(StorageError::Invalid(format!("写入恢复日志失败: {e}")));
    }
    if let Err(e) = std::fs::rename(db_path, &rollback) {
        clear_db_swap_journal(db_path);
        remove_with_sidecars(&work);
        // 主库未被移动，直接重开恢复服务
        if let Ok(conn) = reopen(db_path) {
            *slot = Some(conn);
        }
        return Err(StorageError::Invalid(format!("准备替换主库失败: {e}")));
    }
    if let Err(e) = write_db_swap_journal(db_path, "installing", &rollback, &work) {
        // 旧库已在 rollback：搬回去再报错，不让日志缺失状态下继续换库。
        let _ = std::fs::rename(&rollback, db_path);
        clear_db_swap_journal(db_path);
        remove_with_sidecars(&work);
        if let Ok(conn) = reopen(db_path) {
            *slot = Some(conn);
        }
        return Err(StorageError::Invalid(format!("写入恢复日志失败: {e}")));
    }
    if let Err(e) = std::fs::rename(&work, db_path) {
        // 主库仍完整躺在 rollback 里，搬回去再重开。
        let restored = std::fs::rename(&rollback, db_path).is_ok();
        clear_db_swap_journal(db_path);
        remove_with_sidecars(&work);
        let reopened = if restored { reopen(db_path).ok() } else { None };
        *slot = reopened;
        return Err(StorageError::Invalid(format!(
            "替换主库失败: {e}{}",
            if restored {
                ""
            } else {
                "；回滚文件移动失败"
            }
        )));
    }
    // 候选已就位：此后崩溃按「已提交」处理（见 recover_pending_db_swap）。
    let _ = write_db_swap_journal(db_path, "installed", &rollback, &work);

    // 4) 重开新主库并做核心读验证；失败回滚旧库
    match reopen(db_path) {
        Ok(conn) => {
            if let Err(e) = validate_open_connection(&conn) {
                drop(conn);
                rollback_restore(slot, db_path, &rollback, &safety, &reopen)?;
                return Err(StorageError::Invalid(format!(
                    "恢复后校验失败，已回滚: {e}"
                )));
            }
            // 换库前已把本机排除键写进候选；重开后幂等复核，失败回滚。
            if let Err(e) = restore_excluded_configs(&conn, &local_credentials) {
                drop(conn);
                rollback_restore(slot, db_path, &rollback, &safety, &reopen)?;
                return Err(StorageError::Invalid(format!(
                    "恢复后写回本机会话失败，已回滚: {e}"
                )));
            }
            *slot = Some(conn);
            let _ = std::fs::remove_file(&rollback);
            clear_db_swap_journal(db_path);
            Ok(())
        }
        Err(e) => {
            rollback_restore(slot, db_path, &rollback, &safety, &reopen)?;
            Err(StorageError::Invalid(format!(
                "恢复后重新打开失败，已回滚: {e}"
            )))
        }
    }
}

/// 回滚到恢复前主库并重开；安全副本始终保留。
fn rollback_restore<F>(
    slot: &mut Option<Connection>,
    db_path: &Path,
    rollback: &Path,
    safety: &Path,
    reopen: &F,
) -> Result<(), StorageError>
where
    F: Fn(&Path) -> Result<Connection, StorageError>,
{
    clear_db_swap_journal(db_path);
    remove_with_sidecars(db_path);
    std::fs::rename(rollback, db_path).map_err(|e| {
        StorageError::Invalid(format!(
            "回滚失败：无法移回旧库（{e}）；请用安全副本手动恢复：{}",
            safety.display()
        ))
    })?;
    remove_sidecars(db_path);
    let conn = reopen(db_path).map_err(|e| {
        StorageError::Invalid(format!(
            "回滚后重新打开旧库失败（{e}）；请用安全副本手动恢复：{}",
            safety.display()
        ))
    })?;
    validate_open_connection(&conn)?;
    *slot = Some(conn);
    Ok(())
}

/// 同目录唯一临时路径（pid + 纳秒 + 进程内序号，避免并发撞名）。
fn unique_sibling(db_path: &Path, tag: &str) -> PathBuf {
    let base = db_path
        .file_name()
        .map(|n| n.to_string_lossy().to_string())
        .unwrap_or_else(|| "ledger.db".to_string());
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    loop {
        let seq = RESTORE_SEQ.fetch_add(1, Ordering::Relaxed);
        let path = db_path.with_file_name(format!(
            ".{base}.{tag}-{}-{nanos}-{seq}",
            std::process::id()
        ));
        if !path.exists() {
            return path;
        }
    }
}

/// 清理主库旁的 `-wal` / `-shm` / `-journal`（SQLite 旁路文件，不属于备份）。
fn remove_sidecars(db_path: &Path) {
    for suffix in ["-wal", "-shm", "-journal"] {
        let mut p = db_path.to_path_buf().into_os_string();
        p.push(suffix);
        let _ = std::fs::remove_file(p);
    }
}

/// 删除文件及其 SQLite 旁路文件。
fn remove_with_sidecars(path: &Path) {
    let _ = std::fs::remove_file(path);
    remove_sidecars(path);
}

/// 校验 `path` 落在 `dir` 内（规范化后按目录前缀比较；防 `../` 穿越）。
pub fn ensure_inside(dir: &Path, path: &Path) -> Result<PathBuf, StorageError> {
    let dir = dir
        .canonicalize()
        .map_err(|_| StorageError::Invalid("备份目录不存在".into()))?;
    let path = path
        .canonicalize()
        .map_err(|_| StorageError::Invalid("备份文件不存在".into()))?;
    if !path.starts_with(&dir) {
        return Err(StorageError::Invalid("非法路径：不在备份目录内".into()));
    }
    Ok(path)
}

/// 删除一份备份（同时删同名 `.json` 清单）。
pub fn delete_snapshot(dir: &Path, path: &Path) -> Result<(), StorageError> {
    let path = ensure_inside(dir, path)?;
    std::fs::remove_file(&path)?;
    let _ = std::fs::remove_file(path.with_extension("json"));
    Ok(())
}

/// 读取备份元信息（`created_ms_hint` 用于文件名无时间戳时的兜底）。
fn read_meta(path: &Path, created_ms_hint: i64) -> Result<BackupInfo, StorageError> {
    let conn = Connection::open_with_flags(path, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
    let version = i64::from(current_version(&conn)?);
    let has_details: i64 = conn.query_row(
        "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='details'",
        [],
        |r| r.get(0),
    )?;
    let (count, sum): (i64, i64) = if has_details > 0 {
        conn.query_row(
            "SELECT COUNT(*), COALESCE(SUM(amount_cents), 0) FROM details WHERE deleted = 0",
            [],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )?
    } else {
        (0, 0)
    };
    let size = std::fs::metadata(path)
        .map(|m| i64::try_from(m.len()).unwrap_or(0))
        .unwrap_or(0);
    let name = path
        .file_name()
        .map(|n| n.to_string_lossy().to_string())
        .unwrap_or_default();
    let created = parse_stamp(&name).unwrap_or(created_ms_hint);
    Ok(BackupInfo {
        path: path.to_path_buf(),
        legacy: false,
        name,
        size_bytes: size,
        created_ms: created,
        detail_count: count,
        amount_sum_cents: sum,
        schema_version: version,
        valid: invalid_marker(version, has_details > 0),
    })
}

/// 可恢复判定：结构存在且版本不高于当前应用。
fn invalid_marker(version: i64, has_details: bool) -> bool {
    has_details && version <= i64::from(SCHEMA_VERSION)
}

/// 文件名 `rstar-YYYYMMDD-HHmmss.db` → 毫秒（解析失败 → None）。
fn parse_stamp(name: &str) -> Option<i64> {
    let rest = name.strip_prefix(BACKUP_PREFIX)?.strip_suffix(".db")?;
    // 取前 15 个字符（兼容 `-1` 重名后缀）
    let s = rest.get(..15)?;
    let b = s.as_bytes();
    if b[8] != b'-' {
        return None;
    }
    let num = |a: usize, z: usize| -> Option<i64> { s.get(a..z)?.parse().ok() };
    let (y, mo, d) = (num(0, 4)?, num(4, 6)?, num(6, 8)?);
    let (h, mi, se) = (num(9, 11)?, num(11, 13)?, num(13, 15)?);
    let days = crate::timeutil::days_from_civil(y as i32, mo as u32, d as u32);
    Some(days * DAY_MS + h * HOUR_MS + mi * MIN_MS + se * 1_000)
}

/// 文件修改时间（毫秒；失败 None）。
fn mtime_ms(entry: &std::fs::DirEntry) -> Option<i64> {
    entry
        .metadata()
        .ok()?
        .modified()
        .ok()?
        .duration_since(std::time::UNIX_EPOCH)
        .ok()
        .map(|d| d.as_millis() as i64)
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used, clippy::expect_used)]
    use super::*;
    use crate::repo::{AccountRepo, ConfigRepo, Detail, DetailRepo};
    use crate::{seed, testutil::seeded_conn};

    fn temp_dir(tag: &str) -> PathBuf {
        let p = std::env::temp_dir().join(format!("rstar_backup_{}_{}", tag, std::process::id()));
        let _ = std::fs::remove_dir_all(&p);
        std::fs::create_dir_all(&p).unwrap();
        p
    }

    /// 造一个带 `configs.marker` 的最小可校验库（模拟「旧库 / 新库」两份完整数据）。
    fn marker_db(path: &Path, marker: &str) {
        let conn = Connection::open(path).unwrap();
        crate::apply_pragmas(&conn, false).unwrap();
        crate::migrate::migrate(&conn).unwrap();
        conn.execute_batch(
            "INSERT OR REPLACE INTO currencies(id, code, name) VALUES (0, 'CNY', '人民币');
             INSERT OR IGNORE INTO books(id, name, currency_id) VALUES (1, '合成账本', 0);",
        )
        .unwrap();
        conn.execute(
            "INSERT OR REPLACE INTO configs(key, value) VALUES ('marker', ?1)",
            [marker],
        )
        .unwrap();
    }

    fn read_marker(path: &Path) -> Option<String> {
        if !path.exists() {
            return None;
        }
        let conn = Connection::open(path).ok()?;
        conn.query_row("SELECT value FROM configs WHERE key = 'marker'", [], |r| {
            r.get(0)
        })
        .ok()
    }

    /// T7：每个改名窗口中断后，启动收敛必须得到完整旧库或完整新库，不能建空库。
    #[test]
    fn recover_db_swap_converges_to_one_complete_database() {
        // 窗口一：第一次改名后中断（主库缺席，旧库在 rollback，候选在 work）。
        let dir = temp_dir("swap_renaming");
        let db = dir.join("ledger.db");
        let rollback = dir.join(".ledger.db.rollback-x");
        let work = dir.join(".ledger.db.work-x");
        marker_db(&rollback, "old3000");
        marker_db(&work, "new10000");
        write_db_swap_journal(&db, "renaming_old", &rollback, &work).unwrap();
        recover_pending_db_swap(&db).unwrap();
        assert_eq!(
            read_marker(&db).as_deref(),
            Some("old3000"),
            "未提交应回到旧库"
        );
        assert!(!rollback.exists() && !work.exists(), "收敛后不残留临时文件");
        assert!(!db_swap_journal_path(&db).exists());

        // 窗口二：第二次改名后中断且日志仍停在 installing → 新库已就位，视为提交。
        marker_db(&rollback, "old3000");
        marker_db(&db, "new10000");
        write_db_swap_journal(&db, "installing", &rollback, &work).unwrap();
        recover_pending_db_swap(&db).unwrap();
        assert_eq!(read_marker(&db).as_deref(), Some("new10000"));

        // 窗口三：第二次改名完成但还没写 installed（主库缺席、候选在 work）→ 未提交回落旧库。
        let dir2 = temp_dir("swap_installing_absent");
        let db2 = dir2.join("ledger.db");
        let rollback2 = dir2.join(".ledger.db.rollback-y");
        let work2 = dir2.join(".ledger.db.work-y");
        marker_db(&rollback2, "old3000");
        marker_db(&work2, "new10000");
        write_db_swap_journal(&db2, "installing", &rollback2, &work2).unwrap();
        recover_pending_db_swap(&db2).unwrap();
        assert_eq!(read_marker(&db2).as_deref(), Some("old3000"));

        // 无日志：不得触碰任何文件。
        let dir3 = temp_dir("swap_nojournal");
        let db3 = dir3.join("ledger.db");
        marker_db(&db3, "keep");
        recover_pending_db_swap(&db3).unwrap();
        assert_eq!(read_marker(&db3).as_deref(), Some("keep"));

        let _ = std::fs::remove_dir_all(&dir);
        let _ = std::fs::remove_dir_all(&dir2);
        let _ = std::fs::remove_dir_all(&dir3);
    }

    /// 正常恢复成功后不留下换库日志或回滚文件。
    #[test]
    fn restore_clears_db_swap_journal_after_success() {
        let (dir, db) = file_db("swap_clean", "main");
        let cand = dir.join("rstar-cand.db");
        marker_db(&cand, "restored");
        let mut slot = Some(crate::testutil::test_open(&db).unwrap());
        restore_snapshot_with_safety(
            &mut slot,
            &db,
            std::slice::from_ref(&dir),
            &cand,
            &dir,
            1_764_000_000_222,
            crate::open,
        )
        .unwrap();
        assert_eq!(read_marker(&db).as_deref(), Some("restored"));
        assert!(!db_swap_journal_path(&db).exists());
        let leftovers: Vec<_> = std::fs::read_dir(&dir)
            .unwrap()
            .filter_map(|e| e.ok())
            .filter(|e| e.file_name().to_string_lossy().contains("rollback-"))
            .collect();
        assert!(leftovers.is_empty(), "回滚文件应被清理");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn restore_prepared_rejects_missing_slot_instead_of_clearing_excluded_configs() {
        let (dir, db) = file_db("prepared_no_slot", "main");
        let work = dir.join("candidate-work.db");
        marker_db(&work, "candidate");
        let safety = dir.join("safety.db");
        marker_db(&safety, "safety");
        let mut slot: Option<Connection> = None;
        let err = restore_prepared_with_safety(&mut slot, &db, &work, &safety, crate::open)
            .unwrap_err()
            .to_string();
        assert!(err.contains("数据库未打开"), "{err}");
        assert_eq!(
            probe_of(&db),
            "main",
            "slot 缺失必须报错，不得换库或清空本机排除键"
        );
        assert!(slot.is_none());
        assert!(!db_swap_journal_path(&db).exists());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn restore_prepared_writes_local_excluded_configs_before_swap_becomes_visible() {
        let (dir, db) = file_db("prepared_local_first", "main");
        {
            let conn = Connection::open(&db).unwrap();
            conn.execute_batch(
                "INSERT OR REPLACE INTO configs(key, value) VALUES ('network_enabled', '0');
                 INSERT OR REPLACE INTO configs(key, value) VALUES ('alipan_token_bundle', 'LOCAL_BUNDLE');
                 INSERT OR REPLACE INTO configs(key, value) VALUES ('alipan_auto', 'local-auto');",
            )
            .unwrap();
        }
        let work = dir.join("candidate-work.db");
        marker_db(&work, "candidate");
        {
            let conn = Connection::open(&work).unwrap();
            conn.execute_batch(
                "INSERT OR REPLACE INTO configs(key, value) VALUES ('network_enabled', '1');
                 INSERT OR REPLACE INTO configs(key, value) VALUES ('alipan_token_bundle', 'FOREIGN_BUNDLE');
                 INSERT OR REPLACE INTO configs(key, value) VALUES ('alipan_auto', 'candidate-auto');",
            )
            .unwrap();
        }
        let safety = dir.join("safety.db");
        marker_db(&safety, "safety");
        let mut slot = Some(crate::open(&db).unwrap());
        // 首次 reopen 发生在换库 rename 之后、函数尾部复核写回之前；
        // 此时已能看到本机排除值，证明候选在不可逆换库前就写入了本机值。
        let reopen = |path: &Path| -> Result<Connection, StorageError> {
            {
                let probe = Connection::open_with_flags(path, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
                let read = |key: &str| -> String {
                    probe
                        .query_row("SELECT value FROM configs WHERE key = ?1", [key], |r| {
                            r.get(0)
                        })
                        .unwrap()
                };
                assert_eq!(read("network_enabled"), "0");
                assert_eq!(read("alipan_token_bundle"), "LOCAL_BUNDLE");
                assert_eq!(read("alipan_auto"), "candidate-auto");
            }
            crate::open(path)
        };
        restore_prepared_with_safety(&mut slot, &db, &work, &safety, reopen).unwrap();
        let conn = slot.as_ref().unwrap();
        assert_eq!(
            ConfigRepo::new(conn)
                .get("network_enabled")
                .unwrap()
                .as_deref(),
            Some("0")
        );
        assert_eq!(
            ConfigRepo::new(conn)
                .get("alipan_token_bundle")
                .unwrap()
                .as_deref(),
            Some("LOCAL_BUNDLE")
        );
        assert_eq!(
            ConfigRepo::new(conn).get("alipan_auto").unwrap().as_deref(),
            Some("candidate-auto")
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// 损坏候选落位时必须保留主库、回滚库、临时候选与换库日志，并返回 RESCUE_ERR:corrupt_candidate:。
    #[test]
    fn recover_db_swap_preserves_rollback_on_corrupt_candidate() {
        let dir = temp_dir("swap_corrupt_cand");
        let db = dir.join("ledger.db");
        let rollback = dir.join(".ledger.db.rollback-corrupt");
        let work = dir.join(".ledger.db.work-corrupt");
        marker_db(&rollback, "old_intact");
        marker_db(&work, "work_cand");
        std::fs::write(&db, b"not a valid sqlite database file").unwrap();
        write_db_swap_journal(&db, "installing", &rollback, &work).unwrap();
        let journal = db_swap_journal_path(&db);

        let err = recover_pending_db_swap(&db).unwrap_err();
        let msg = err.to_string();
        assert!(
            msg.contains("RESCUE_ERR:corrupt_candidate:"),
            "unexpected error: {msg}"
        );
        assert!(db.exists(), "损坏主库现场应保留");
        assert!(rollback.exists(), "唯一回滚库绝不能被删除");
        assert!(work.exists(), "临时候选应保留");
        assert!(journal.exists(), "换库日志应保留");
        assert_eq!(
            read_marker(&rollback).as_deref(),
            Some("old_intact"),
            "回滚库内容必须完好且未被自动改名覆盖"
        );
        assert_eq!(
            std::fs::read(&db).unwrap(),
            b"not a valid sqlite database file"
        );

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn snapshot_roundtrip_and_meta() {
        let conn = seeded_conn();
        let acc = seed::DEFAULT_ACCOUNT_ID;
        DetailRepo::new(&conn)
            .insert(&Detail {
                book_id: seed::DEFAULT_BOOK_ID,
                detail_type: 0,
                from_src: 0,
                time_ms: 1_700_000_000_000,
                amount_cents: 1234,
                currency_id: seed::RMB_ID,
                currency_rate_x1000: 1000,
                account_id: Some(acc),
                last_update_ms: 1_700_000_000_000,
                ..Default::default()
            })
            .unwrap();
        let dir = temp_dir("snap");
        let info = create_snapshot(&conn, &dir, 1_764_000_000_000, "test").unwrap();
        assert!(info.valid);
        assert_eq!(info.detail_count, 1);
        assert_eq!(info.amount_sum_cents, 1234);
        assert_eq!(info.schema_version, i64::from(SCHEMA_VERSION));
        assert!(info.path.with_extension("json").exists(), "清单应生成");

        let list = list_snapshots(&dir).unwrap();
        assert_eq!(list.len(), 1);
        assert_eq!(list[0].detail_count, 1);
        assert!(list[0].valid);

        // 备份文件确实独立可读
        let bconn = Connection::open(&info.path).unwrap();
        let n: i64 = bconn
            .query_row("SELECT COUNT(*) FROM details", [], |r| r.get(0))
            .unwrap();
        assert_eq!(n, 1);
        assert_eq!(AccountRepo::new(&bconn).list_by_book(1).unwrap().len(), 1);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn snapshot_same_second_uses_now_ms_and_appends_suffix() {
        let conn = seeded_conn();
        let dir = temp_dir("snap_collision");
        let now_ms = 1_764_000_000_000;
        let first = create_snapshot(&conn, &dir, now_ms, "t").unwrap();
        let first_bytes = std::fs::read(&first.path).unwrap();
        let second = create_snapshot(&conn, &dir, now_ms, "t").unwrap();
        assert_ne!(first.path, second.path);
        assert!(first.name.ends_with(".db"));
        assert_eq!(
            second.name,
            format!("{}-1.db", first.name.trim_end_matches(".db"))
        );
        assert_eq!(std::fs::read(&first.path).unwrap(), first_bytes);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn list_snapshots_rejects_legacy_prefix() {
        // 旧品牌 `xxjz-*.db` 与旧安全副本 `xxjz-before-restore-*` 均不再列出
        let conn = seeded_conn();
        let dir = temp_dir("legacy_prefix");
        let info = create_snapshot(&conn, &dir, 1_764_000_000_000, "test").unwrap();
        std::fs::copy(&info.path, dir.join("xxjz-20250101-000000.db")).unwrap();
        std::fs::copy(
            &info.path,
            dir.join("xxjz-before-restore-20250101-000000.db"),
        )
        .unwrap();
        let list = list_snapshots(&dir).unwrap();
        let names: Vec<&str> = list.iter().map(|b| b.name.as_str()).collect();
        assert!(names.contains(&info.name.as_str()), "现行前缀应可列出");
        assert!(
            !names.iter().any(|n| n.starts_with("xxjz-")),
            "旧品牌前缀及旧安全副本均不应进列表"
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn file_db_snapshot_copies_from_scratch() {
        let db_dir = temp_dir("filedb_src");
        let db_path = db_dir.join("ledger.db");
        let conn = Connection::open(&db_path).unwrap();
        crate::migrate::migrate(&conn).unwrap();
        crate::seed::seed_default_data(&conn).unwrap();
        let dir = temp_dir("filedb_dst");
        let info = create_snapshot(&conn, &dir, 1_764_000_000_000, "test").unwrap();
        assert!(info.valid);
        assert!(info.path.starts_with(&dir));
        // 临时文件已清理，目标文件可独立打开
        let leftovers: Vec<_> = std::fs::read_dir(&db_dir)
            .unwrap()
            .filter_map(|e| e.ok())
            .filter(|e| e.file_name().to_string_lossy().starts_with(".rstar-tmp-"))
            .collect();
        assert!(leftovers.is_empty(), "临时快照应清理");
        let bconn = Connection::open(&info.path).unwrap();
        let n: i64 = bconn
            .query_row("SELECT COUNT(*) FROM books", [], |r| r.get(0))
            .unwrap();
        assert!(n >= 1);
        drop(bconn);
        drop(conn);
        let _ = std::fs::remove_dir_all(&db_dir);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn path_must_stay_inside_dir() {
        let dir = temp_dir("outside");
        let outside = std::env::temp_dir().join("rstar_outside_test.db");
        std::fs::write(&outside, b"x").unwrap();
        assert!(ensure_inside(&dir, &outside).is_err());
        let _ = std::fs::remove_file(&outside);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn delete_removes_db_and_manifest() {
        let conn = seeded_conn();
        let dir = temp_dir("delete");
        let info = create_snapshot(&conn, &dir, 1_764_000_000_000, "t").unwrap();
        assert!(info.path.exists());
        delete_snapshot(&dir, &info.path).unwrap();
        assert!(!info.path.exists());
        assert!(!info.path.with_extension("json").exists());
        assert!(list_snapshots(&dir).unwrap().is_empty());
        let _ = std::fs::remove_dir_all(&dir);
    }

    // ===== RP-12：恢复候选必须完整、完整性与外键通过、失败可回滚 =====

    /// 建一个只含 `details` 一表的残缺 SQLite 文件。
    fn incomplete_candidate(dir: &Path) -> PathBuf {
        let path = dir.join("rstar-incomplete.db");
        let conn = Connection::open(&path).unwrap();
        conn.execute_batch(
            "CREATE TABLE details(id INTEGER PRIMARY KEY, amount_cents INTEGER NOT NULL DEFAULT 0,
                 deleted INTEGER NOT NULL DEFAULT 0);
             PRAGMA user_version = 2;",
        )
        .unwrap();
        path
    }

    /// 用给定连接生成一份 v2 快照到 `dir`。
    fn snapshot_of(conn: &Connection, dir: &Path, tag: &str) -> PathBuf {
        create_snapshot(conn, dir, 1_764_000_000_000 + tag.len() as i64, tag)
            .unwrap()
            .path
    }

    fn file_db(tag: &str, config: &str) -> (PathBuf, PathBuf) {
        let dir = temp_dir(tag);
        let db = dir.join("ledger.db");
        let conn = crate::testutil::test_open(&db).unwrap();
        seed::seed_default_data(&conn).unwrap();
        ConfigRepo::new(&conn).set("rp12_probe", config).unwrap();
        drop(conn);
        (dir, db)
    }

    fn probe_of(path: &Path) -> String {
        let conn = crate::testutil::test_open(path).unwrap();
        ConfigRepo::new(&conn)
            .get("rp12_probe")
            .unwrap()
            .unwrap_or_default()
    }

    /// 安全副本不进 `list_snapshots`（刻意如此），测试直接扫目录。
    fn safety_copies(dir: &Path) -> Vec<PathBuf> {
        std::fs::read_dir(dir)
            .unwrap()
            .filter_map(|e| e.ok())
            .map(|e| e.path())
            .filter(|p| {
                let name = p.file_name().unwrap_or_default().to_string_lossy();
                name.starts_with(SAFETY_PREFIX) && name.ends_with(".db")
            })
            .collect()
    }

    #[test]
    fn validate_rejects_incomplete_tables() {
        let dir = temp_dir("rp12_incomplete");
        let path = incomplete_candidate(&dir);
        let err = validate_snapshot(&path).unwrap_err().to_string();
        assert!(err.contains("必需表"), "应拒绝残缺表结构：{err}");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn validate_rejects_non_sqlite_file() {
        let dir = temp_dir("rp12_text");
        let path = dir.join("rstar-note.db");
        std::fs::write(&path, b"this is not a sqlite database at all").unwrap();
        let err = validate_snapshot(&path).unwrap_err().to_string();
        assert!(err.contains("不是 SQLite"), "应拒绝非 SQLite 文件：{err}");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn validate_rejects_corrupt_pages() {
        let dir = temp_dir("rp12_corrupt");
        let conn = seeded_conn();
        // 造足够多页，再把中间页写坏
        for i in 0..200 {
            conn.execute(
                "INSERT INTO details(book_id, detail_type, time_ms, amount_cents, account_id, remark)
                 VALUES (1, 0, ?1, 100, 1, 'corrupt-probe')",
                [1_700_000_000_000i64 + i],
            )
            .unwrap();
        }
        let path = snapshot_of(&conn, &dir, "corrupt");
        let mut bytes = std::fs::read(&path).unwrap();
        assert!(bytes.len() > 8192);
        for b in &mut bytes[4096..8192] {
            *b = 0xFF;
        }
        std::fs::write(&path, &bytes).unwrap();
        assert!(
            validate_snapshot(&path).is_err(),
            "损坏页必须被完整性校验拒绝"
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn validate_rejects_foreign_key_violation() {
        let dir = temp_dir("rp12_fk");
        let path = dir.join("rstar-fk.db");
        let conn = Connection::open(&path).unwrap();
        crate::migrate::migrate(&conn).unwrap();
        // 默认 foreign_keys=OFF，制造悬空 book_id
        conn.execute("PRAGMA foreign_keys = OFF", []).unwrap();
        conn.execute(
            "INSERT INTO accounts(id, book_id, name) VALUES (9, 999, 'orphan')",
            [],
        )
        .unwrap();
        drop(conn);
        let err = validate_snapshot(&path).unwrap_err().to_string();
        assert!(err.contains("外键"), "应拒绝外键悬空：{err}");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn validate_rejects_future_schema_version() {
        let dir = temp_dir("rp12_future");
        let conn = seeded_conn();
        let path = snapshot_of(&conn, &dir, "future");
        let c = Connection::open(&path).unwrap();
        c.pragma_update(None, "user_version", 999).unwrap();
        drop(c);
        let err = validate_snapshot(&path).unwrap_err().to_string();
        assert!(err.contains("版本不支持"), "应拒绝未来版本：{err}");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn validate_accepts_v1_snapshot() {
        let dir = temp_dir("rp12_v1ok");
        let path = dir.join("rstar-v1.db");
        let conn = Connection::open(&path).unwrap();
        conn.execute_batch(crate::schema::SCHEMA_SQL).unwrap();
        conn.pragma_update(None, "user_version", 1).unwrap();
        conn.execute(
            "INSERT INTO currencies(id, code, name) VALUES (0, 'CNY', '人民币')",
            [],
        )
        .unwrap();
        conn.execute("INSERT INTO books(id, name) VALUES (1, 'b')", [])
            .unwrap();
        drop(conn);
        let info = validate_snapshot(&path).unwrap();
        assert_eq!(info.schema_version, 1);
        assert!(info.valid);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn restore_rejects_incomplete_candidate_and_keeps_current_db_usable() {
        let (dir, db) = file_db("rp12_reject_bad", "main");
        let bad = incomplete_candidate(&dir);
        let mut slot = Some(crate::testutil::test_open(&db).unwrap());
        let err = restore_snapshot_with(
            &mut slot,
            &db,
            std::slice::from_ref(&dir),
            &bad,
            &dir,
            1_764_000_000_000,
            crate::open,
        )
        .unwrap_err()
        .to_string();
        assert!(err.contains("必需表"), "{err}");
        // 当前连接仍在，且库未被改动
        let conn = slot.as_ref().unwrap();
        assert_eq!(
            ConfigRepo::new(conn).get("rp12_probe").unwrap().as_deref(),
            Some("main")
        );
        conn.execute(
            "INSERT INTO details(book_id, detail_type, time_ms, amount_cents, account_id)
             VALUES (1, 0, 1700000000000, 100, 1)",
            [],
        )
        .unwrap();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn restore_v1_candidate_migrates_copy_only_and_keeps_safety_copy() {
        let (dir, db) = file_db("rp12_v1_restore", "main");
        // v1 候选（源文件不应被迁移）
        let cand = dir.join("rstar-v1-candidate.db");
        {
            let c = Connection::open(&cand).unwrap();
            c.execute_batch(crate::schema::SCHEMA_SQL).unwrap();
            c.pragma_update(None, "user_version", 1).unwrap();
            c.execute(
                "INSERT INTO currencies(id, code, name) VALUES (0, 'CNY', '人民币')",
                [],
            )
            .unwrap();
            c.execute("INSERT INTO books(id, name) VALUES (1, 'b')", [])
                .unwrap();
            c.execute(
                "INSERT INTO configs(key, value) VALUES ('rp12_probe', 'backup')",
                [],
            )
            .unwrap();
        }
        let mut slot = Some(crate::testutil::test_open(&db).unwrap());
        crate::seed::seed_default_data(slot.as_ref().unwrap()).unwrap();
        let insp = inspect_legacy_snapshot(&cand, &dir.join("inspect")).unwrap();
        let cc = prepare_confirmed_candidate(std::slice::from_ref(&dir), &cand, &db).unwrap();
        let preview = insp.migration_preview.unwrap();
        let expected = crate::migrate_v12::MigrationExpectation::new(
            insp.original_schema_version,
            preview.source_digest,
            insp.logical_state_digest.unwrap_or_default(),
            insp.expected_deleted_ids,
        );
        {
            let conn = crate::open_confirmed_migration(&cc.work).unwrap();
            crate::migrate::migrate_candidate_with_expected(&conn, &expected).unwrap();
        }
        let safety = create_safety_copy(slot.as_ref().unwrap(), &dir, 1_764_000_000_111).unwrap();
        restore_prepared_with_safety(&mut slot, &db, &cc.work, &safety, crate::open).unwrap();
        // 主库已是新库 + 新版 schema；候选源文件仍是 v1
        assert_eq!(probe_of(&db), "backup");
        assert_eq!(
            crate::migrate::current_version(&crate::testutil::test_open(&db).unwrap()).unwrap(),
            SCHEMA_VERSION
        );
        assert_eq!(
            crate::migrate::current_version(&Connection::open(&cand).unwrap()).unwrap(),
            1
        );
        // 安全副本存在且为迁移前主库（probe=main）
        let safety = safety_copies(&dir);
        assert_eq!(safety.len(), 1, "恢复前安全副本应保留");
        assert_eq!(probe_of(&safety[0]), "main");
        // 没有残留 rollback 临时文件
        let leftovers: Vec<_> = std::fs::read_dir(db.parent().unwrap())
            .unwrap()
            .filter_map(|e| e.ok())
            .filter(|e| e.file_name().to_string_lossy().contains(".rollback-"))
            .collect();
        assert!(leftovers.is_empty(), "成功恢复后不应残留 rollback 文件");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn restore_rolls_back_when_reopen_fails_then_can_retry() {
        let (dir, db) = file_db("rp12_reopen_fail", "main");
        let other = seeded_conn();
        ConfigRepo::new(&other).set("rp12_probe", "backup").unwrap();
        let cand = snapshot_of(&other, &dir, "reopen");

        let mut slot = Some(crate::testutil::test_open(&db).unwrap());
        let calls = std::cell::Cell::new(0usize);
        let flaky = |p: &Path| -> Result<Connection, StorageError> {
            let n = calls.get();
            calls.set(n + 1);
            if n == 0 {
                Err(StorageError::Invalid("模拟 reopen 失败".into()))
            } else {
                crate::testutil::test_open(p)
            }
        };
        let err = restore_snapshot_with(
            &mut slot,
            &db,
            std::slice::from_ref(&dir),
            &cand,
            &dir,
            1_764_000_000_222,
            flaky,
        )
        .unwrap_err()
        .to_string();
        assert!(err.contains("已回滚"), "{err}");
        // 连接回到恢复前主库且可继续读写
        {
            let conn = slot.as_ref().expect("回滚后必须保留可用连接");
            assert_eq!(
                ConfigRepo::new(conn).get("rp12_probe").unwrap().as_deref(),
                Some("main")
            );
            conn.execute(
                "INSERT INTO details(book_id, detail_type, time_ms, amount_cents, account_id)
                 VALUES (1, 0, 1700000000000, 100, 1)",
                [],
            )
            .unwrap();
        }
        // 可再次恢复（重试）
        let mut slot = slot;
        restore_snapshot_with(
            &mut slot,
            &db,
            std::slice::from_ref(&dir),
            &cand,
            &dir,
            1_764_000_000_333,
            crate::open,
        )
        .unwrap();
        assert_eq!(probe_of(&db), "backup");
        // 两次安全副本都在，没有被回滚流程删除/覆盖
        assert_eq!(safety_copies(&dir).len(), 2, "安全副本不得被清理");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn restore_allows_explicit_legacy_root_but_not_arbitrary_paths() {
        let (dir, db) = file_db("rp12_legacy_root", "main");
        let legacy = temp_dir("rp12_legacy_old");
        let conn = seeded_conn();
        ConfigRepo::new(&conn).set("rp12_probe", "backup").unwrap();
        let src = snapshot_of(&conn, &legacy, "legacy");
        let legacy_path = legacy.join("rstar-20250101-000000.db");
        std::fs::copy(&src, &legacy_path).unwrap();
        assert!(ensure_inside_roots(&[dir.clone(), legacy.clone()], &legacy_path).is_ok());
        assert!(ensure_inside_roots(std::slice::from_ref(&dir), &legacy_path).is_err());
        // 任意目录外路径仍拒绝
        let outside = temp_dir("rp12_outside");
        let outside_file = outside.join("rstar-outside.db");
        std::fs::copy(&src, &outside_file).unwrap();
        assert!(ensure_inside_roots(&[dir.clone(), legacy.clone()], &outside_file).is_err());

        // 旧目录快照可正常恢复
        let mut slot = Some(crate::testutil::test_open(&db).unwrap());
        restore_snapshot_with(
            &mut slot,
            &db,
            &[dir.clone(), legacy.clone()],
            &legacy_path,
            &dir,
            1_764_000_000_444,
            crate::open,
        )
        .unwrap();
        drop(slot);
        assert_eq!(probe_of(&db), "backup");
        let _ = std::fs::remove_dir_all(&dir);
        let _ = std::fs::remove_dir_all(&legacy);
        let _ = std::fs::remove_dir_all(&outside);
    }

    #[test]
    fn legacy_snapshot_is_excluded_from_listing() {
        let conn = seeded_conn();
        let dir = temp_dir("rp12_legacy_flag");
        let info = create_snapshot(&conn, &dir, 1_764_000_000_000, "t").unwrap();
        std::fs::copy(&info.path, dir.join("xxjz-20250101-000000.db")).unwrap();
        let listed = list_snapshots(&dir).unwrap();
        assert!(!listed.iter().any(|b| b.name.starts_with("xxjz-")));
        assert!(!info.legacy);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// R1b 审 B11 反例：可导出快照（也是云上传候选）不应携带云凭据。
    ///
    /// 当前登录态以单键 token 包为准；drive/folder 与旧分键同属设备会话，
    /// 便携快照一律不带。
    #[test]
    fn r1b_b11_snapshot_excludes_cloud_credentials() {
        let conn = seeded_conn();
        let repo = ConfigRepo::new(&conn);
        for key in CLOUD_CREDENTIAL_KEYS {
            repo.set(key, "SENTINEL_R1B11").unwrap();
        }
        let dir = temp_dir("r1b11_portable");
        let info = create_snapshot(&conn, &dir, 1_764_000_000_000, "t").unwrap();
        let snap = Connection::open(&info.path).unwrap();
        let mut leaked_msgs = Vec::new();
        for key in CLOUD_CREDENTIAL_KEYS {
            let leaked: Option<String> = snap
                .query_row("SELECT value FROM configs WHERE key = ?1", [key], |r| {
                    r.get(0)
                })
                .ok();
            if leaked.is_some() {
                leaked_msgs.push(format!("便携快照仍含 {key}"));
            }
            let source_kept = repo.get(key).unwrap();
            if source_kept.as_deref() != Some("SENTINEL_R1B11") {
                leaked_msgs.push(format!("源会话凭据被改动：{key}={source_kept:?}"));
            }
        }
        drop(snap);
        let _ = std::fs::remove_dir_all(&dir);
        assert!(leaked_msgs.is_empty(), "B11 快照外发反例：{leaked_msgs:#?}");
    }

    /// R1b 审 B11 反例：恢复便携快照不应采纳其中的外来授权。
    ///
    /// 用当前登录态真正依赖的 `alipan_token_bundle` 构造反例：本机已连接时
    /// 恢复后必须回填本机包，外来包里的授权不能生效。
    #[test]
    fn r1b_b11_restore_does_not_adopt_foreign_credentials() {
        let src_dir = temp_dir("r1b11_src");
        let src_path = src_dir.join("ledger.db");
        let src = crate::testutil::test_open(&src_path).unwrap();
        seed::seed_default_data(&src).unwrap();
        let bak_dir = src_dir.join("backups");
        std::fs::create_dir_all(&bak_dir).unwrap();
        let info = create_snapshot(&src, &bak_dir, 1_764_000_000_000, "t").unwrap();
        drop(src);
        // 旧版本/外来包可能夹带授权：直接写进候选，验证恢复时被清除。
        {
            let cand = Connection::open(&info.path).unwrap();
            let repo = ConfigRepo::new(&cand);
            repo.set("alipan_token_bundle", "{\"refresh\":\"FOREIGN_R1B11\"}")
                .unwrap();
            repo.set("alipan_drive_id", "FOREIGN_DRIVE").unwrap();
            cand.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);")
                .unwrap();
        }

        let dst_dir = temp_dir("r1b11_dst");
        let dst_path = dst_dir.join("ledger.db");
        let dst = crate::testutil::test_open(&dst_path).unwrap();
        seed::seed_default_data(&dst).unwrap();
        let dst_repo = ConfigRepo::new(&dst);
        dst_repo
            .set("alipan_token_bundle", "{\"refresh\":\"LOCAL_R1B11\"}")
            .unwrap();
        dst_repo.set("alipan_drive_id", "LOCAL_DRIVE").unwrap();
        let safety_dir = dst_dir.join("safety");
        std::fs::create_dir_all(&safety_dir).unwrap();
        let mut slot = Some(dst);
        restore_snapshot_with(
            &mut slot,
            &dst_path,
            &[bak_dir],
            &info.path,
            &safety_dir,
            1_764_000_001_000,
            crate::open,
        )
        .unwrap();
        let repo = ConfigRepo::new(slot.as_ref().unwrap());
        let bundle = repo.get("alipan_token_bundle").unwrap();
        let drive = repo.get("alipan_drive_id").unwrap();
        let _ = std::fs::remove_dir_all(&src_dir);
        let _ = std::fs::remove_dir_all(&dst_dir);
        assert_eq!(
            bundle.as_deref(),
            Some("{\"refresh\":\"LOCAL_R1B11\"}"),
            "本机 token 包必须在恢复后回填"
        );
        assert_ne!(
            bundle.as_deref(),
            Some("{\"refresh\":\"FOREIGN_R1B11\"}"),
            "B11 恢复反例：当前会话被外来云授权覆盖"
        );
        assert_eq!(drive.as_deref(), Some("LOCAL_DRIVE"), "本机 drive 必须保留");
    }

    #[test]
    fn snapshot_strips_all_excluded_configs_and_keeps_preferences() {
        let conn = seeded_conn();
        let repo = ConfigRepo::new(&conn);
        let mut excluded_keys: Vec<String> = EXCLUDED_CONFIG_EXACT_KEYS
            .iter()
            .map(|k| (*k).to_string())
            .collect();
        for prefix in EXCLUDED_CONFIG_PREFIXES {
            excluded_keys.push(format!("{prefix}probe"));
        }
        excluded_keys.push("holiday_2027".to_string());
        excluded_keys.push("ocr_draft_currency:0".to_string());
        for key in &excluded_keys {
            repo.set(key, "SENTINEL_EXCLUDED").unwrap();
        }
        let retained = [
            ("alipan_auto", "1"),
            ("alipan_keep", "7"),
            ("alipan_upload_mode", "rstar"),
            ("cloud_include_bundle", "1"),
            ("backup_wifi_only", "1"),
            ("fx_recent_currency_ids", "[0]"),
            ("month_start", "1"),
            ("theme_mode", "dark"),
            ("unknown_future_key", "keep-me"),
        ];
        for (key, value) in retained {
            repo.set(key, value).unwrap();
        }
        let dir = temp_dir("excluded_snap");
        let info = create_snapshot(&conn, &dir, 1_764_000_000_000, "t").unwrap();
        let snap = Connection::open(&info.path).unwrap();
        let snap_repo = ConfigRepo::new(&snap);
        for key in &excluded_keys {
            assert_eq!(
                snap_repo.get(key).unwrap(),
                None,
                "便携快照仍含排除键 {key}"
            );
            assert!(
                repo.get(key).unwrap().is_some(),
                "源库排除键不应被改写：{key}"
            );
        }
        let mut stmt = snap.prepare("SELECT key FROM configs").unwrap();
        let keys: Vec<String> = stmt
            .query_map([], |r| r.get(0))
            .unwrap()
            .map(Result::unwrap)
            .collect();
        assert!(
            keys.iter().all(|k| !is_excluded_config_key(k)),
            "快照含未剔除键"
        );
        for (key, value) in retained {
            assert_eq!(snap_repo.get(key).unwrap().as_deref(), Some(value));
        }
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn restore_keeps_local_excluded_values_and_drops_foreign_ones() {
        let src_dir = temp_dir("excluded_src");
        let src_path = src_dir.join("ledger.db");
        let src = crate::testutil::test_open(&src_path).unwrap();
        seed::seed_default_data(&src).unwrap();
        let src_repo = ConfigRepo::new(&src);
        src_repo.set("network_enabled", "1").unwrap();
        src_repo
            .set("alipan_token_bundle", "FOREIGN_BUNDLE")
            .unwrap();
        src_repo.set("alipan_drive_id", "FOREIGN_DRIVE").unwrap();
        src_repo.set("backup_last_ms", "999").unwrap();
        src_repo.set("photo_sync_last_ms", "999").unwrap();
        src_repo.set("holiday_2027", "FOREIGN").unwrap();
        src_repo.set("alipan_auto", "foreign-auto").unwrap();
        src_repo
            .set("unknown_future_key", "foreign-unknown")
            .unwrap();
        let bak_dir = src_dir.join("backups");
        std::fs::create_dir_all(&bak_dir).unwrap();
        let info = create_snapshot(&src, &bak_dir, 1_764_000_000_000, "t").unwrap();
        drop(src);
        // 旧版本/外来包可能夹带排除键：直接写进候选，恢复时必须清掉。
        {
            let cand = Connection::open(&info.path).unwrap();
            let repo = ConfigRepo::new(&cand);
            repo.set("network_enabled", "1").unwrap();
            repo.set("alipan_token_bundle", "FOREIGN_BUNDLE").unwrap();
            repo.set("alipan_drive_id", "FOREIGN_DRIVE").unwrap();
            repo.set("backup_last_ms", "999").unwrap();
            repo.set("photo_sync_last_ms", "999").unwrap();
            repo.set("holiday_2027", "FOREIGN").unwrap();
            repo.set("fx_last_sync_ms", "999").unwrap();
            repo.set("auto_draft_expense", "FOREIGN").unwrap();
            repo.set("ocr_draft_currency:0", "FOREIGN").unwrap();
            cand.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);")
                .unwrap();
        }

        let dst_dir = temp_dir("excluded_dst");
        let dst_path = dst_dir.join("ledger.db");
        let dst = crate::testutil::test_open(&dst_path).unwrap();
        seed::seed_default_data(&dst).unwrap();
        let dst_repo = ConfigRepo::new(&dst);
        for (key, value) in [
            ("network_enabled", "0"),
            ("fx_enabled", "0"),
            ("alipan_token_bundle", "LOCAL_BUNDLE"),
            ("backup_last_ms", "111"),
            ("photo_sync_last_ms", "222"),
            ("holiday_2027", "LOCAL_HOLIDAY"),
            ("alipan_auto", "local-auto"),
            ("backup_wifi_only", "1"),
            ("fx_recent_currency_ids", "[0]"),
        ] {
            dst_repo.set(key, value).unwrap();
        }
        let safety_dir = dst_dir.join("safety");
        std::fs::create_dir_all(&safety_dir).unwrap();
        let mut slot = Some(dst);
        restore_snapshot_with(
            &mut slot,
            &dst_path,
            &[bak_dir],
            &info.path,
            &safety_dir,
            1_764_000_001_000,
            crate::open,
        )
        .unwrap();
        let repo = ConfigRepo::new(slot.as_ref().unwrap());
        for (key, value) in [
            ("network_enabled", "0"),
            ("fx_enabled", "0"),
            ("alipan_token_bundle", "LOCAL_BUNDLE"),
            ("backup_last_ms", "111"),
            ("photo_sync_last_ms", "222"),
            ("holiday_2027", "LOCAL_HOLIDAY"),
        ] {
            assert_eq!(
                repo.get(key).unwrap().as_deref(),
                Some(value),
                "本机排除键必须在恢复后原样保留：{key}"
            );
        }
        assert_eq!(
            repo.get("alipan_drive_id").unwrap(),
            None,
            "本机缺失的排除键不得复活"
        );
        assert_eq!(repo.get("fx_last_sync_ms").unwrap(), None);
        assert_eq!(repo.get("auto_draft_expense").unwrap(), None);
        assert_eq!(repo.get("ocr_draft_currency:0").unwrap(), None);
        assert_eq!(
            repo.get("alipan_auto").unwrap().as_deref(),
            Some("foreign-auto"),
            "保留偏好键随包恢复"
        );
        assert_eq!(
            repo.get("unknown_future_key").unwrap().as_deref(),
            Some("foreign-unknown")
        );
        let _ = std::fs::remove_dir_all(&src_dir);
        let _ = std::fs::remove_dir_all(&dst_dir);
    }

    #[test]
    fn config_exclusion_constants_match_contract_and_scan_constants() {
        let expected_exact = [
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
        ];
        let expected_prefixes = [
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
        ];
        assert_eq!(EXCLUDED_CONFIG_EXACT_KEYS, &expected_exact[..]);
        assert_eq!(EXCLUDED_CONFIG_PREFIXES, &expected_prefixes[..]);
        for key in expected_exact {
            assert!(is_excluded_config_key(key), "{key}");
        }
        for prefix in expected_prefixes {
            assert!(
                is_excluded_config_key(&format!("{prefix}probe")),
                "{prefix}"
            );
        }
        for key in [
            "alipan_auto",
            "alipan_keep",
            "alipan_upload_mode",
            "cloud_include_bundle",
            "backup_wifi_only",
            "fx_recent_currency_ids",
            "fx_recent_not_a_prefix",
            "month_start",
            "theme_mode",
        ] {
            assert!(!is_excluded_config_key(key), "偏好键被误排除：{key}");
        }

        fn collect_rs(dir: &Path, out: &mut Vec<PathBuf>) {
            let Ok(entries) = std::fs::read_dir(dir) else {
                return;
            };
            for entry in entries.flatten() {
                let path = entry.path();
                if path.is_dir() {
                    if path.file_name().and_then(|n| n.to_str()) != Some("target") {
                        collect_rs(&path, out);
                    }
                } else if path.extension().and_then(|e| e.to_str()) == Some("rs") {
                    out.push(path);
                }
            }
        }
        let crates_dir = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../..")
            .join("crates");
        let mut files = Vec::new();
        collect_rs(&crates_dir, &mut files);
        let mut scanned = std::collections::BTreeSet::new();
        for file in files {
            let Ok(text) = std::fs::read_to_string(&file) else {
                continue;
            };
            for line in text.lines() {
                let line = line.trim();
                if !line.contains("const ") || !line.contains("CONFIG") {
                    continue;
                }
                let Some(start) = line.find(": &str = \"") else {
                    continue;
                };
                let rest = &line[start + ": &str = \"".len()..];
                if let Some(end) = rest.find('"') {
                    scanned.insert(rest[..end].to_string());
                }
            }
        }
        assert!(!scanned.is_empty(), "未扫描到配置常量，扫描路径失效");
        let retained_constants = [
            "amount_color_swap",
            "app_language",
            "auto_book_id",
            "auto_bookkeeping",
            "auto_default_account",
            "auto_disabled_apps",
            "auto_mode",
            "auto_notify",
            "create_common_category_count",
            "create_common_remarks",
            "create_default_account",
            "current_book_id",
            "detail_list_style",
            "dynamic_theme",
            "font_scale",
            "font_scale_mode",
            "hide_amount",
            "hide_system_bills",
            "home_data_slots",
            "home_show_quick_entry",
            "migrated_default_account_per_book",
            "month_start_day",
            "theme_mode",
            "theme_seed_color",
        ];
        let mut unregistered = Vec::new();
        for key in &scanned {
            if is_excluded_config_key(key) || retained_constants.contains(&key.as_str()) {
                continue;
            }
            unregistered.push(key.clone());
        }
        assert!(
            unregistered.is_empty(),
            "源码配置常量未登记到排除/保留清单：{unregistered:?}"
        );
    }

    /// 恢复前未连接：不写回任何云凭据，恢复后仍保持未连接。
    #[test]
    fn restore_without_local_session_writes_no_credentials() {
        let (dir, db) = file_db("restore_no_creds", "main");
        let mut slot = Some(crate::testutil::test_open(&db).unwrap());
        let cand_src = seeded_conn();
        let cand = snapshot_of(&cand_src, &dir, "cand");
        // 候选里夹带外来授权：未连接的本机恢复后也不能采纳。
        {
            let cand_conn = Connection::open(&cand).unwrap();
            let repo = ConfigRepo::new(&cand_conn);
            repo.set("alipan_token_bundle", "{\"refresh\":\"FOREIGN_NO_LOCAL\"}")
                .unwrap();
            repo.set("alipan_drive_id", "FOREIGN_DRIVE").unwrap();
            cand_conn
                .execute_batch("PRAGMA wal_checkpoint(TRUNCATE);")
                .unwrap();
        }
        restore_snapshot_with_safety(
            &mut slot,
            &db,
            std::slice::from_ref(&dir),
            &cand,
            &dir,
            1_764_000_002_000,
            crate::open,
        )
        .unwrap();
        let conn = slot.as_ref().unwrap();
        for key in CLOUD_CREDENTIAL_KEYS {
            let got: Option<String> = conn
                .query_row("SELECT value FROM configs WHERE key = ?1", [key], |r| {
                    r.get(0)
                })
                .ok();
            assert!(got.is_none(), "未连接时不应写回 {key}");
        }
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// 恢复失败：已回滚，不向当前库回填或覆盖任何云凭据。
    #[test]
    fn restore_failure_keeps_local_cloud_session() {
        let (dir, db) = file_db("restore_fail_creds", "main");
        {
            let conn = crate::testutil::test_open(&db).unwrap();
            let repo = ConfigRepo::new(&conn);
            repo.set("alipan_token_bundle", "{\"refresh\":\"LOCAL_FAIL\"}")
                .unwrap();
            repo.set("alipan_drive_id", "LOCAL_FAIL_DRIVE").unwrap();
        }
        let mut slot = Some(crate::testutil::test_open(&db).unwrap());
        let cand_src = seeded_conn();
        let cand = snapshot_of(&cand_src, &dir, "cand");
        let calls = std::cell::Cell::new(0);
        let reopen = |p: &Path| -> Result<Connection, StorageError> {
            let n = calls.get();
            calls.set(n + 1);
            if n == 0 {
                Err(StorageError::Invalid("INJECTED_REOPEN_FAIL".into()))
            } else {
                crate::testutil::test_open(p)
            }
        };
        let err = restore_snapshot_with_safety(
            &mut slot,
            &db,
            std::slice::from_ref(&dir),
            &cand,
            &dir,
            1_764_000_003_000,
            reopen,
        )
        .unwrap_err();
        assert!(err.to_string().contains("已回滚"), "{err}");
        let repo = ConfigRepo::new(slot.as_ref().unwrap());
        assert_eq!(
            repo.get("alipan_token_bundle").unwrap().as_deref(),
            Some("{\"refresh\":\"LOCAL_FAIL\"}"),
            "恢复失败不得丢失本机 token 包"
        );
        assert_eq!(
            repo.get("alipan_drive_id").unwrap().as_deref(),
            Some("LOCAL_FAIL_DRIVE")
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    // ===== C9：备份 v11 兼容（版本感知必需表 + v10 备份迁移恢复） =====

    /// 写一个 v10 存档库（CNY 干净书/CNY 含外币书/旧非 RMB 书）。
    fn write_v10_fixture(dir: &Path, tag: &str) -> PathBuf {
        let path = dir.join(format!("rstar-v10-{tag}.db"));
        let conn = Connection::open(&path).unwrap();
        crate::apply_pragmas(&conn, false).unwrap();
        crate::migrate::migrate_to(&conn, 10).unwrap();
        conn.execute_batch(
            "INSERT INTO currencies(id, code, name, rate_x1000, use, auto, custom, sort, deleted)
             VALUES (0, 'CNY', '人民币', 1000, 1, 0, 0, 0, 0),
                    (1, 'USD', '美元', 7250, 1, 0, 0, 1, 0);
             INSERT INTO books(id, name, currency_id) VALUES
                    (1, 'cny-clean', 0), (2, 'cny-foreign', 0), (3, 'legacy-usd', 1);
             INSERT INTO accounts(id, book_id, type, name, currency_id) VALUES
                    (10, 1, 0, 'a1', 0), (20, 2, 0, 'a2', 0), (30, 3, 0, 'a3', 1);
             INSERT INTO details(id, book_id, detail_type, time_ms, amount_cents, currency_id,
                                 currency_amount_cents, currency_rate_x1000, account_id, deleted)
             VALUES (100, 1, 0, 1000, 12345, 0, NULL, 1000, 10, 0),
                    (200, 2, 0, 2000, 5000, 1, 1000, 7250, 20, 0),
                    (201, 2, 0, 3000, 777, 1, 100, 0, 20, 0),
                    (300, 3, 0, 4000, 5000, 1, 1000, 7250, 30, 0);",
        )
        .unwrap();
        conn.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);")
            .unwrap();
        path
    }

    type LegacyDetailRow = (i64, i64, i32, i64, i64, i64, Option<i64>, i64, i64, i64);

    fn legacy_detail_rows(conn: &Connection) -> Vec<LegacyDetailRow> {
        let mut stmt = conn
            .prepare(
                "SELECT id, book_id, detail_type, time_ms, amount_cents, currency_id,
                        currency_amount_cents, currency_rate_x1000, account_id, deleted
                 FROM details ORDER BY id",
            )
            .unwrap();
        stmt.query_map([], |r| {
            Ok((
                r.get(0)?,
                r.get(1)?,
                r.get(2)?,
                r.get(3)?,
                r.get(4)?,
                r.get(5)?,
                r.get(6)?,
                r.get(7)?,
                r.get(8)?,
                r.get(9)?,
            ))
        })
        .unwrap()
        .map(|r| r.unwrap())
        .collect()
    }

    fn restore_into_new_db(dir: &Path, cand: &Path) -> Connection {
        let db = dir.join("ledger.db");
        let mut slot = Some(crate::testutil::test_open(&db).unwrap());
        crate::seed::seed_default_data(slot.as_ref().unwrap()).unwrap();
        let insp = inspect_legacy_snapshot(cand, &dir.join("inspect")).unwrap();
        let cc = prepare_confirmed_candidate(std::slice::from_ref(&dir.to_path_buf()), cand, &db)
            .unwrap();
        if let Some(preview) = insp.migration_preview {
            let expected = crate::migrate_v12::MigrationExpectation::new(
                insp.original_schema_version,
                preview.source_digest,
                insp.logical_state_digest.unwrap_or_default(),
                insp.expected_deleted_ids,
            );
            let conn = crate::open_confirmed_migration(&cc.work).unwrap();
            crate::migrate::migrate_candidate_with_expected(&conn, &expected).unwrap();
        }
        let safety = create_safety_copy(
            slot.as_ref().unwrap(),
            &dir.join("safety"),
            1_764_000_010_000,
        )
        .unwrap();
        restore_prepared_with_safety(&mut slot, &db, &cc.work, &safety, crate::open).unwrap();
        slot.unwrap()
    }

    #[test]
    fn v10_backup_restore_backfills_snapshot_and_audit() {
        let dir = temp_dir("v10_restore");
        let cand = write_v10_fixture(&dir, "restore");
        let before = legacy_detail_rows(&Connection::open(&cand).unwrap());

        let conn = restore_into_new_db(&dir, &cand);
        assert_eq!(crate::migrate::current_version(&conn).unwrap(), 13);
        // 迁移后旧金额/币种/汇率/软删列逐列不变
        assert_eq!(legacy_detail_rows(&conn), before);

        let snap = |id: i64| -> (i64, String, String, i64) {
            conn.query_row(
                "SELECT currency_rate_e8, currency_rate_date, currency_rate_source,
                        currency_rate_est
                 FROM details WHERE id = ?1",
                [id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
            )
            .unwrap()
        };
        assert_eq!(
            snap(100),
            (100_000_000, String::new(), "identity".to_string(), 0)
        );
        assert_eq!(
            snap(200),
            (725_000_000, String::new(), "legacy_x1000".to_string(), 1)
        );
        assert_eq!(
            snap(201),
            (0, String::new(), "legacy_invalid".to_string(), 1)
        );
        let exchange_exists: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='exchange_rates'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(exchange_exists, 1);

        let book = |id: i64| -> (i64, i64) {
            conn.query_row(
                "SELECT currency_id, currency_audit FROM books WHERE id = ?1",
                [id],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap()
        };
        assert_eq!(book(1), (0, 0), "CNY 无外币明细 → audit=0");
        assert_eq!(book(2), (0, 1), "CNY 含外币明细 → audit=1");
        assert_eq!(book(3), (1, 1), "旧非 RMB 账本 → audit=1 只读");
        // CNY 账本即使 audit=1 仍不在只读门内，可以继续写入。
        let (currency_id, audit) = book(2);
        assert!(!(currency_id != 0 && audit == 1));
        let new_id = DetailRepo::new(&conn)
            .insert(&Detail {
                book_id: 2,
                detail_type: 0,
                time_ms: 5000,
                amount_cents: 100,
                currency_id: seed::RMB_ID,
                currency_rate_x1000: 1000,
                account_id: Some(20),
                last_update_ms: 5000,
                ..Default::default()
            })
            .unwrap();
        assert!(new_id > 0);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn v10_backup_cny_without_foreign_detail_audit_zero() {
        let dir = temp_dir("v10_clean");
        let cand = write_v10_fixture(&dir, "clean");
        let conn = restore_into_new_db(&dir, &cand);
        let audit: i64 = conn
            .query_row("SELECT currency_audit FROM books WHERE id = 1", [], |r| {
                r.get(0)
            })
            .unwrap();
        assert_eq!(audit, 0);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn v10_backup_legacy_non_rmb_book_marks_audit_one() {
        let dir = temp_dir("v10_legacy");
        let cand = write_v10_fixture(&dir, "legacy");
        let conn = restore_into_new_db(&dir, &cand);
        let (currency_id, audit): (i64, i64) = conn
            .query_row(
                "SELECT currency_id, currency_audit FROM books WHERE id = 3",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        assert_eq!((currency_id, audit), (1, 1));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn v11_backup_missing_exchange_rates_rejected() {
        let dir = temp_dir("v11_missing_rates");
        let path = dir.join("rstar-v11-missing.db");
        {
            let conn = Connection::open(&path).unwrap();
            crate::migrate::migrate(&conn).unwrap();
            crate::seed::seed_default_data(&conn).unwrap();
            conn.execute("DROP TABLE exchange_rates", []).unwrap();
            conn.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);")
                .unwrap();
        }
        let err = validate_snapshot(&path).unwrap_err().to_string();
        assert!(err.contains("exchange_rates"), "{err}");
        assert!(err.contains("必需表"), "{err}");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn v11_backup_preserves_full_content() {
        let dir = temp_dir("v11_full");
        let cand = dir.join("rstar-v11-full.db");
        let usd_id;
        {
            let conn = Connection::open(&cand).unwrap();
            crate::migrate::migrate(&conn).unwrap();
            crate::seed::seed_default_data(&conn).unwrap();
            usd_id = crate::repo::CurrencyRepo::new(&conn)
                .insert(&crate::repo::Currency {
                    code: "USD".into(),
                    name: "美元".into(),
                    rate_x1000: 7123,
                    enabled: true,
                    auto: true,
                    sort: 1,
                    symbol: "US$".into(),
                    decimals: 2,
                    decimals_unknown: false,
                    rate_e8: 712_340_000,
                    rate_source: "manual".into(),
                    rate_date: "2026-12-15".into(),
                    rate_updated_ms: 111,
                    ..Default::default()
                })
                .unwrap();
            crate::repo::BookRepo::new(&conn)
                .insert(&crate::repo::Book {
                    name: "USDBook".into(),
                    currency_id: usd_id,
                    month_start: 1,
                    theme: 1,
                    ..Default::default()
                })
                .unwrap();
            let book2: i64 = conn
                .query_row("SELECT MAX(id) FROM books", [], |r| r.get(0))
                .unwrap();
            let acc2 = crate::repo::AccountRepo::new(&conn)
                .insert(&crate::repo::Account {
                    book_id: book2,
                    name: "Cash2".into(),
                    currency_id: usd_id,
                    ..Default::default()
                })
                .unwrap();
            let detail_repo = DetailRepo::new(&conn);
            let detail_id = detail_repo
                .insert(&Detail {
                    book_id: book2,
                    detail_type: 0,
                    time_ms: 1_700_000_000_000,
                    amount_cents: 71_234,
                    currency_id: usd_id,
                    currency_amount_cents: Some(10_000),
                    currency_rate_x1000: 7123,
                    account_id: Some(acc2),
                    last_update_ms: 1_700_000_000_000,
                    ..Default::default()
                })
                .unwrap();
            detail_repo
                .set_currency_snapshot(detail_id, 712_340_000, "2026-12-15", "csv_v2", true)
                .unwrap();
            conn.execute(
                "UPDATE books SET currency_audit = 2, currency_audit_ms = 55 WHERE id = ?1",
                [book2],
            )
            .unwrap();
            conn.execute(
                "INSERT INTO exchange_rates(rate_date, base_code, quote_code, rate_e8, source,
                                            fetched_ms)
                 VALUES ('2026-12-15', 'CNY', 'USD', 71234, 'frankfurter', 999)",
                [],
            )
            .unwrap();
            conn.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);")
                .unwrap();
        }
        let conn = restore_into_new_db(&dir, &cand);
        let usd: (String, String, i64, i64, String, String, i64, i64) = conn
            .query_row(
                "SELECT symbol, name, decimals, rate_e8, rate_source, rate_date, rate_x1000,
                        rate_updated_ms
                 FROM currencies WHERE id = ?1",
                [usd_id],
                |r| {
                    Ok((
                        r.get(0)?,
                        r.get(1)?,
                        r.get(2)?,
                        r.get(3)?,
                        r.get(4)?,
                        r.get(5)?,
                        r.get(6)?,
                        r.get(7)?,
                    ))
                },
            )
            .unwrap();
        assert_eq!(
            usd,
            (
                "US$".to_string(),
                "美元".to_string(),
                2,
                712_340_000,
                "manual".to_string(),
                "2026-12-15".to_string(),
                7123,
                111
            )
        );
        let rate: (i64, String, i64) = conn
            .query_row(
                "SELECT rate_e8, source, fetched_ms FROM exchange_rates
                 WHERE base_code = 'CNY' AND quote_code = 'USD' AND rate_date = '2026-12-15'",
                [],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .unwrap();
        assert_eq!(rate, (71234, "frankfurter".to_string(), 999));
        let snap: (i64, String, String, i64) = conn
            .query_row(
                "SELECT currency_rate_e8, currency_rate_date, currency_rate_source,
                        currency_rate_est
                 FROM details ORDER BY id DESC LIMIT 1",
                [],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
            )
            .unwrap();
        assert_eq!(
            snap,
            (
                712_340_000,
                "2026-12-15".to_string(),
                "csv_v2".to_string(),
                1
            )
        );
        let audit: (i64, i64) = conn
            .query_row(
                "SELECT currency_audit, currency_audit_ms FROM books ORDER BY id DESC LIMIT 1",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        assert_eq!(audit, (2, 55));
        let _ = std::fs::remove_dir_all(&dir);
    }
}
