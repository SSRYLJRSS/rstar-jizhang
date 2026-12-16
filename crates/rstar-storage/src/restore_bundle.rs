//! B2：`.rstar` 整组恢复（库 + 照片代 + 启动收敛）。
//!
//! 流程：`inspect_bundle`（验证包、解出 DB/照片到私有暂存、只读预览、签发票据）
//! → `commit_restore`（安全副本 → 持久化日志 → 库交换 → 照片代切换 → 复验 →
//! COMMITTED → 清理）。失败回滚到旧库/旧代；进程中断后由
//! [`recover_pending_restore`] 在 `open_db` 之前收敛到整组 A 或 B。
//!
//! 照片目录布局：`photo_root/CURRENT`（代名）+ `photo_root/gen-*`。只有
//! `CURRENT` 指向的代对读取者可见，避免库/图混代。安全副本包含旧库与旧代
//! 照片（复制到安全目录），失败清理不删除。

use std::collections::HashMap;
use std::fs::{self, File};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{SystemTime, UNIX_EPOCH};

use rusqlite::{Connection, OpenFlags};
use sha2::{Digest, Sha256};

use crate::backup;
use crate::backup_package;
use crate::StorageError;

/// 预览票据有效期（30 分钟）。
pub const TICKET_TTL_MS: i64 = 30 * 60 * 1000;
const CURRENT_FILE: &str = "CURRENT";
const JOURNAL_FILE: &str = ".rstar-restore-journal.txt";
const JOURNAL_VERSION: u32 = 1;

/// 恢复预览（不含口令/照片内容）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RestorePreview {
    /// 一次性票据（提交/取消用；进程重启后失效，需重新预检）
    pub ticket: String,
    /// 包文件 SHA-256
    pub source_digest: String,
    /// 包创建时间（毫秒 UTC）
    pub created_ms: i64,
    /// 包内 DB 的 schema 版本（迁移前）
    pub schema_version: i64,
    /// 未删明细笔数
    pub detail_count: i64,
    /// 未删明细金额合计（分）
    pub amount_sum_cents: i64,
    /// 照片张数
    pub photo_count: usize,
    /// 包是否 AES-256 加密（v2 明文包 false）
    pub encrypted: bool,
    /// 账本数
    pub book_count: i64,
    /// 当前账本 id（配置缺失/失效时回落 1）
    pub current_book_id: i64,
    /// 目标当前是否存在
    pub target_exists: bool,
    /// 目标未删明细数（预检时）
    pub target_detail_count: i64,
    /// 目标账本数（预检时）
    pub target_book_count: i64,
    /// 提示（旧 schema、无照片等）
    pub warnings: Vec<String>,
}

/// 恢复结果。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RestoreOutcome {
    /// 恢复前安全副本（库）
    pub safety_copy: Option<PathBuf>,
    /// 旧照片安全副本（无旧代时为 None）
    pub safety_photos: Option<PathBuf>,
    /// 新照片代名（无照片时仍是空代）
    pub photos_generation: Option<String>,
    /// 是否替换了既有库（否则为首次安装）
    pub replaced: bool,
}

struct TicketEntry {
    staging: PathBuf,
    db_digest: String,
    target_digest: Option<String>,
    expires_ms: i64,
}

static TICKETS: Mutex<Option<HashMap<String, TicketEntry>>> = Mutex::new(None);
/// 同一进程一次只允许一个恢复提交（库/图/日志是单实例资源）。
static RESTORE_LOCK: Mutex<()> = Mutex::new(());

fn tickets() -> std::sync::MutexGuard<'static, Option<HashMap<String, TicketEntry>>> {
    TICKETS
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

/// 预检 `.rstar`：完整验证包，解出 DB/照片到 `staging_root` 下的私有目录，
/// 只读校验并签发票据。失败删除暂存，不触碰活库。
pub fn inspect_bundle(
    bundle: &Path,
    password: Option<&str>,
    staging_root: &Path,
    target: Option<&Connection>,
    now_ms: i64,
) -> Result<RestorePreview, StorageError> {
    if !bundle.is_file() {
        return Err(StorageError::Invalid("备份文件不存在".into()));
    }
    let source_digest = file_digest(bundle)?;
    let staging = unique_dir(staging_root, "rstar-inspect")?;
    let result = inspect_inner(bundle, password, &staging, source_digest, target, now_ms);
    if result.is_err() {
        let _ = fs::remove_dir_all(&staging);
    }
    result
}

fn inspect_inner(
    bundle: &Path,
    password: Option<&str>,
    staging: &Path,
    source_digest: String,
    target: Option<&Connection>,
    now_ms: i64,
) -> Result<RestorePreview, StorageError> {
    let staged_db = staging.join("db.sqlite");
    let manifest = backup_package::extract_database(bundle, password, &staged_db)?;
    let photos_dir = staging.join("photos");
    let photos = backup_package::extract_photos(bundle, password, &photos_dir)?;
    if photos != manifest.photos {
        return Err(StorageError::Invalid("照片清单不一致".into()));
    }
    let db_digest = file_digest(&staged_db)?;
    backup::validate_snapshot(&staged_db)?;
    let conn = Connection::open(&staged_db)?;
    crate::apply_pragmas(&conn, false)?;
    let schema_version: i64 = conn.query_row("PRAGMA user_version", [], |r| r.get(0))?;
    crate::migrate::migrate(&conn)?;
    backup::validate_open_connection(&conn)?;
    let (detail_count, amount_sum_cents): (i64, i64) = conn.query_row(
        "SELECT COUNT(*), COALESCE(SUM(amount_cents), 0) FROM details WHERE deleted = 0",
        [],
        |r| Ok((r.get(0)?, r.get(1)?)),
    )?;
    let book_count: i64 = conn.query_row("SELECT COUNT(*) FROM books", [], |r| r.get(0))?;
    let current_book_id = {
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
        // 配置缺失/失效时按 `sort,id` 取首个未删账本（与 bridge 选择同一口径），
        // 固定取 1 会让只有账本 7/9 的包在预览阶段就给出错误 ID。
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
    conn.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);")?;
    drop(conn);

    let (target_exists, target_detail_count, target_book_count, target_digest) = match target {
        Some(c) => (
            true,
            c.query_row("SELECT COUNT(*) FROM details WHERE deleted = 0", [], |r| {
                r.get::<_, i64>(0)
            })?,
            c.query_row("SELECT COUNT(*) FROM books", [], |r| r.get::<_, i64>(0))?,
            Some(target_fingerprint(c)?),
        ),
        None => (false, 0, 0, None),
    };

    let mut warnings = Vec::new();
    if schema_version < i64::from(crate::migrate::SCHEMA_VERSION) {
        warnings.push(format!(
            "包内 schema v{schema_version}，恢复时会迁移到 v{}",
            crate::migrate::SCHEMA_VERSION
        ));
    }
    if photos.is_empty() {
        warnings.push("包内没有照片：恢复后现有照片代将被空代替换".into());
    }

    let ticket = new_ticket_id(&source_digest, &db_digest, now_ms);
    let preview = RestorePreview {
        ticket: ticket.clone(),
        source_digest,
        created_ms: manifest.created_ms,
        schema_version,
        detail_count,
        amount_sum_cents,
        photo_count: photos.len(),
        encrypted: manifest.encrypted,
        book_count,
        current_book_id,
        target_exists,
        target_detail_count,
        target_book_count,
        warnings,
    };
    let mut map = tickets();
    let m = map.get_or_insert_with(HashMap::new);
    // 只清理暂存已消失的票据；过期由 commit/cancel 检查，避免用调用方
    // 传入的时间误删其他会话的有效票据。
    m.retain(|_, v| v.staging.exists());
    m.insert(
        ticket,
        TicketEntry {
            staging: staging.to_path_buf(),
            db_digest,
            target_digest,
            expires_ms: now_ms + TICKET_TTL_MS,
        },
    );
    Ok(preview)
}

/// 取消预检：删除暂存；票据立即失效。
pub fn cancel_restore(ticket: &str) -> Result<(), StorageError> {
    let entry = tickets()
        .as_mut()
        .and_then(|m| m.remove(ticket))
        .ok_or_else(|| StorageError::Invalid("恢复票据不存在或已失效".into()))?;
    let _ = fs::remove_dir_all(entry.staging);
    Ok(())
}

/// 提交恢复。`staging_root` 必须与主库同文件系统（库 rename 原子）；
/// `photo_root` 为照片代根；`safety_dir` 保存旧库/旧照片副本。
pub fn commit_restore<F>(
    slot: &mut Option<Connection>,
    db_path: &Path,
    photo_root: &Path,
    safety_dir: &Path,
    ticket: &str,
    now_ms: i64,
    reopen: F,
) -> Result<RestoreOutcome, StorageError>
where
    F: Fn(&Path) -> Result<Connection, StorageError>,
{
    let _guard = RESTORE_LOCK
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    commit_restore_inner(
        slot, db_path, photo_root, safety_dir, ticket, now_ms, &reopen, None,
    )
}

/// 配对恢复（云端账本 + meta/manifest + 照片）的提交结果。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LedgerRestoreOutcome {
    /// 常规整组恢复结果（安全副本、照片代、是否替换）。
    pub restore: RestoreOutcome,
    /// 暂存库引用但暂存照片目录缺失的键（提交前如实报告，不静默缺图）。
    pub missing_photo_keys: Vec<String>,
}

/// 提交配对恢复：`staging` 内必须是 `db.sqlite` 与 `photos/<key>`。
///
/// 复用 `.rstar` 的提交内核（安全副本、持久日志、原子换库、照片代切换）。
/// `allow_missing=false` 时，库引用了暂存中不存在的照片直接拒绝；`true` 时
/// 照常提交，并在结果里返回缺失键供调用方明确展示。
#[allow(clippy::too_many_arguments)]
pub fn commit_ledger_restore<F>(
    slot: &mut Option<Connection>,
    db_path: &Path,
    photo_root: &Path,
    safety_dir: &Path,
    staging: &Path,
    now_ms: i64,
    allow_missing: bool,
    reopen: F,
) -> Result<LedgerRestoreOutcome, StorageError>
where
    F: Fn(&Path) -> Result<Connection, StorageError>,
{
    let staged_db = staging.join("db.sqlite");
    if !staged_db.is_file() {
        return Err(StorageError::Invalid("配对恢复缺少暂存库 db.sqlite".into()));
    }
    backup::validate_snapshot(&staged_db)?;
    let missing_photo_keys = {
        let conn = Connection::open_with_flags(&staged_db, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
        let refs = crate::photo_sync::referenced_keys(&conn)?;
        drop(conn);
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
        return Err(StorageError::Invalid(format!(
            "缺少 {} 张照片，未提交：{preview}{}",
            missing_photo_keys.len(),
            if missing_photo_keys.len() > 5 {
                "…"
            } else {
                ""
            }
        )));
    }
    let db_digest = file_digest(&staged_db)?;
    let target_digest = match slot.as_ref() {
        Some(conn) => Some(target_fingerprint(conn)?),
        None if db_path.exists() => {
            let conn = Connection::open_with_flags(db_path, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
            Some(target_fingerprint(&conn)?)
        }
        None => None,
    };
    let ticket = new_ticket_id("paired-ledger", &db_digest, now_ms);
    {
        let mut map = tickets();
        map.get_or_insert_with(HashMap::new).insert(
            ticket.clone(),
            TicketEntry {
                staging: staging.to_path_buf(),
                db_digest,
                target_digest,
                expires_ms: now_ms + TICKET_TTL_MS,
            },
        );
    }
    let restore = commit_restore(
        slot, db_path, photo_root, safety_dir, &ticket, now_ms, reopen,
    )?;
    Ok(LedgerRestoreOutcome {
        restore,
        missing_photo_keys,
    })
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum FailPoint {
    AfterPrepare,
    AfterDbSwap,
}

fn commit_restore_inner<F>(
    slot: &mut Option<Connection>,
    db_path: &Path,
    photo_root: &Path,
    safety_dir: &Path,
    ticket: &str,
    now_ms: i64,
    reopen: &F,
    crash_at: Option<FailPoint>,
) -> Result<RestoreOutcome, StorageError>
where
    F: Fn(&Path) -> Result<Connection, StorageError>,
{
    let entry = tickets()
        .as_mut()
        .and_then(|m| m.remove(ticket))
        .ok_or_else(|| StorageError::Invalid("恢复票据不存在或已失效".into()))?;
    if entry.expires_ms <= now_ms {
        let _ = fs::remove_dir_all(&entry.staging);
        return Err(StorageError::Invalid("恢复票据已过期，请重新预检".into()));
    }
    let staged_db = entry.staging.join("db.sqlite");
    if !staged_db.is_file() || file_digest(&staged_db)? != entry.db_digest {
        let _ = fs::remove_dir_all(&entry.staging);
        return Err(StorageError::Invalid("暂存库已被修改，请重新预检".into()));
    }
    backup::validate_snapshot(&staged_db)?;
    // 预检后目标被修改 → 票据失效，绝不覆盖新写入。
    let current_target = match slot.as_ref() {
        Some(conn) => Some(target_fingerprint(conn)?),
        None if db_path.exists() => {
            let conn = Connection::open_with_flags(db_path, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
            Some(target_fingerprint(&conn)?)
        }
        None => None,
    };
    if current_target != entry.target_digest {
        let _ = fs::remove_dir_all(&entry.staging);
        return Err(StorageError::Invalid(
            "预检后目标已变化，请重新预检并确认".into(),
        ));
    }
    // 本机会话快照：恢复只认本机授权，旧包/外来包里的云凭据不生效。
    let local_credentials = match slot.as_ref() {
        Some(conn) => backup::capture_cloud_credentials(conn)?,
        None => Vec::new(),
    };

    let db_dir = db_path
        .parent()
        .ok_or_else(|| StorageError::Invalid("主库路径缺少父目录".into()))?;
    let rollback = db_dir.join(format!(".ledger.db.rollback-{}", short(&entry.db_digest)));
    let op_id = short(&entry.db_digest);
    let new_gen_name = format!("gen-{}-{}", now_ms, op_id);
    fs::create_dir_all(photo_root)?;
    let new_gen = photo_root.join(&new_gen_name);
    if new_gen.exists() {
        let _ = fs::remove_dir_all(&entry.staging);
        return Err(StorageError::Invalid("照片代目录已存在".into()));
    }
    let old_gen = read_current(photo_root)?;

    // 1) 安全副本（库 + 旧照片代），失败即停，不交换。
    let safety_copy = if db_path.exists() {
        let copy = match slot.as_ref() {
            Some(conn) => backup::create_safety_copy(conn, safety_dir, now_ms)?,
            None => {
                let conn = Connection::open_with_flags(db_path, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
                let p = backup::create_safety_copy(&conn, safety_dir, now_ms)?;
                drop(conn);
                p
            }
        };
        backup::validate_snapshot(&copy)?;
        Some(copy)
    } else {
        None
    };
    let mut safety_photos = None;
    if let Some(old) = old_gen.as_deref() {
        let dst = safety_dir.join(format!("rstar-before-restore-{now_ms}-photos"));
        if dst.exists() {
            return Err(StorageError::Invalid("照片安全副本目录已存在".into()));
        }
        copy_dir(&photo_root.join(old), &dst)?;
        safety_photos = Some(dst);
    }

    // 2) 照片先进新代（不可见），写持久日志（PREPARED）。
    let staged_photos = entry.staging.join("photos");
    if let Err(e) = if staged_photos.is_dir() {
        // staging/photos 里是按逻辑键排好的内容；代目录下再套一层 photos/，
        // 与 `current_photos`/Flutter 的 `<gen>/photos/<key>` 口径一致。
        fs::create_dir_all(&new_gen)?;
        fs::rename(&staged_photos, new_gen.join("photos"))
    } else {
        fs::create_dir_all(&new_gen)
    } {
        let _ = fs::remove_dir_all(&new_gen);
        let _ = fs::remove_dir_all(&entry.staging);
        return Err(e.into());
    }
    let journal = Journal {
        op_id: op_id.clone(),
        phase: Phase::Prepared,
        rollback: rollback
            .file_name()
            .map(|n| n.to_string_lossy().to_string())
            .unwrap_or_default(),
        new_gen: Some(new_gen_name.clone()),
        old_gen: old_gen.clone(),
        safety: safety_copy
            .as_ref()
            .and_then(|p| p.file_name())
            .map(|n| n.to_string_lossy().to_string()),
    };
    if let Err(e) = journal.write(&db_dir.join(JOURNAL_FILE)) {
        let _ = fs::remove_dir_all(&new_gen);
        let _ = fs::remove_dir_all(&entry.staging);
        return Err(e);
    }
    if crash_at == Some(FailPoint::AfterPrepare) {
        return Err(StorageError::Invalid("TEST_CRASH_AFTER_PREPARE".into()));
    }

    // 3) 交换库并重开复验；rollback 保留到照片切换/复验之后。
    if slot.is_some() {
        *slot = None;
    }
    remove_sidecars(db_path);
    let had_old_db = db_path.exists();
    if had_old_db {
        if let Err(e) = fs::rename(db_path, &rollback) {
            cleanup_prepared(
                photo_root,
                &new_gen,
                &db_dir.join(JOURNAL_FILE),
                &entry.staging,
            );
            return Err(StorageError::Invalid(format!("准备替换主库失败: {e}")));
        }
    }
    if let Err(e) = fs::rename(&staged_db, db_path) {
        if had_old_db {
            let _ = fs::rename(&rollback, db_path);
        }
        cleanup_prepared(
            photo_root,
            &new_gen,
            &db_dir.join(JOURNAL_FILE),
            &entry.staging,
        );
        restore_connection(slot, db_path, reopen);
        return Err(StorageError::Invalid(format!("安装候选库失败: {e}")));
    }
    match reopen(db_path).and_then(|conn| {
        backup::validate_open_connection(&conn)?;
        let _: i64 = conn.query_row("SELECT COUNT(*) FROM books", [], |r| r.get(0))?;
        Ok(conn)
    }) {
        Ok(conn) => {
            // 恢复后清掉包内可能夹带的外来授权，再写回本机会话。
            if let Err(e) = backup::restore_local_cloud_credentials(&conn, &local_credentials) {
                let _ = fs::remove_file(db_path);
                if had_old_db {
                    let _ = fs::rename(&rollback, db_path);
                }
                cleanup_prepared(
                    photo_root,
                    &new_gen,
                    &db_dir.join(JOURNAL_FILE),
                    &entry.staging,
                );
                restore_connection(slot, db_path, reopen);
                return Err(StorageError::Invalid(format!(
                    "恢复后写回本机会话失败，已回滚: {e}"
                )));
            }
            *slot = Some(conn)
        }
        Err(e) => {
            let _ = fs::remove_file(db_path);
            if had_old_db {
                let _ = fs::rename(&rollback, db_path);
            }
            cleanup_prepared(
                photo_root,
                &new_gen,
                &db_dir.join(JOURNAL_FILE),
                &entry.staging,
            );
            restore_connection(slot, db_path, reopen);
            return Err(StorageError::Invalid(format!(
                "恢复后校验失败，已回滚: {e}"
            )));
        }
    }
    let mut journal = journal;
    journal.phase = Phase::DbSwapped;
    if let Err(e) = journal.write(&db_dir.join(JOURNAL_FILE)) {
        return Err(rollback_swapped(
            slot,
            db_path,
            photo_root,
            &rollback,
            &new_gen,
            old_gen.as_deref(),
            &db_dir.join(JOURNAL_FILE),
            &entry.staging,
            reopen,
            format!("写恢复日志失败: {e}"),
        ));
    }
    if crash_at == Some(FailPoint::AfterDbSwap) {
        return Err(StorageError::Invalid("TEST_CRASH_AFTER_DB_SWAP".into()));
    }

    // 4) 切换照片代（唯一可见性开关）→ 写 COMMITTED。任一步失败都必须
    //    整组回滚，不能把 B 库和 A 图留给当前进程。
    if let Err(e) = write_current(photo_root, &new_gen_name) {
        return Err(rollback_swapped(
            slot,
            db_path,
            photo_root,
            &rollback,
            &new_gen,
            old_gen.as_deref(),
            &db_dir.join(JOURNAL_FILE),
            &entry.staging,
            reopen,
            format!("切换照片代失败: {e}"),
        ));
    }
    journal.phase = Phase::Committed;
    if let Err(e) = journal.write(&db_dir.join(JOURNAL_FILE)) {
        return Err(rollback_swapped(
            slot,
            db_path,
            photo_root,
            &rollback,
            &new_gen,
            old_gen.as_deref(),
            &db_dir.join(JOURNAL_FILE),
            &entry.staging,
            reopen,
            format!("写提交标记失败: {e}"),
        ));
    }

    // 5) 清理：旧代、rollback、日志、暂存。
    if let Some(old) = old_gen.as_deref() {
        if old != new_gen_name {
            let _ = fs::remove_dir_all(photo_root.join(old));
        }
    }
    let _ = fs::remove_file(&rollback);
    remove_sidecars(&rollback);
    let _ = fs::remove_file(db_dir.join(JOURNAL_FILE));
    let _ = fs::remove_dir_all(&entry.staging);

    Ok(RestoreOutcome {
        safety_copy,
        safety_photos,
        photos_generation: Some(new_gen_name),
        replaced: had_old_db,
    })
}

#[allow(clippy::too_many_arguments)]
fn rollback_swapped<F>(
    slot: &mut Option<Connection>,
    db_path: &Path,
    photo_root: &Path,
    rollback: &Path,
    new_gen: &Path,
    old_gen: Option<&str>,
    journal: &Path,
    staging: &Path,
    reopen: &F,
    cause: String,
) -> StorageError
where
    F: Fn(&Path) -> Result<Connection, StorageError>,
{
    *slot = None;
    remove_sidecars(db_path);
    let _ = fs::remove_file(db_path);
    let mut complete = true;
    if rollback.is_file() {
        complete &= fs::rename(rollback, db_path).is_ok();
    }
    match old_gen {
        Some(old) => complete &= write_current(photo_root, old).is_ok(),
        None => {
            let removed = match fs::remove_file(photo_root.join(CURRENT_FILE)) {
                Ok(()) => true,
                Err(e) => e.kind() == std::io::ErrorKind::NotFound,
            };
            complete &= removed;
        }
    }
    if new_gen.parent() == Some(photo_root) {
        let _ = fs::remove_dir_all(new_gen);
    }
    let _ = fs::remove_file(journal);
    let _ = fs::remove_dir_all(staging);
    if db_path.is_file() {
        match reopen(db_path) {
            Ok(conn) => match backup::validate_open_connection(&conn) {
                Ok(()) => *slot = Some(conn),
                Err(_) => complete = false,
            },
            Err(_) => complete = false,
        }
    }
    if complete {
        StorageError::Invalid(format!("{cause}；已整组回滚到恢复前状态"))
    } else {
        StorageError::Invalid(format!("{cause}；回滚不完整，请使用安全副本救援并停止写入"))
    }
}

/// 启动收敛：若存在未完成/已提交日志，把库与照片代收敛到整组 A 或 B。
/// 必须在 `open_db` 之前调用；返回是否执行了恢复动作。
pub fn recover_pending_restore<F>(
    db_path: &Path,
    photo_root: &Path,
    reopen: F,
) -> Result<bool, StorageError>
where
    F: Fn(&Path) -> Result<Connection, StorageError>,
{
    let db_dir = db_path
        .parent()
        .ok_or_else(|| StorageError::Invalid("主库路径缺少父目录".into()))?;
    let journal_path = db_dir.join(JOURNAL_FILE);
    if !journal_path.is_file() {
        return Ok(false);
    }
    let journal = Journal::read(&journal_path)?;
    let rollback = db_dir.join(&journal.rollback);
    if journal.phase == Phase::Committed {
        let _ = fs::remove_file(&rollback);
        remove_sidecars(&rollback);
        if let Some(old) = journal.old_gen.as_deref() {
            if journal.new_gen.as_deref() != Some(old) {
                let _ = fs::remove_dir_all(photo_root.join(old));
            }
        }
        let _ = fs::remove_file(&journal_path);
        // 已提交：新库必须在位且可读。
        if !db_path.is_file() {
            return Err(StorageError::Invalid(
                "恢复日志标记已提交但主库缺失；请使用安全副本救援".into(),
            ));
        }
        let conn = reopen(db_path)?;
        backup::validate_open_connection(&conn)?;
        drop(conn);
        return Ok(true);
    }

    // 未提交：回到旧库/旧代。
    if rollback.is_file() {
        remove_sidecars(db_path);
        let _ = fs::remove_file(db_path);
        fs::rename(&rollback, db_path).map_err(|e| {
            StorageError::Invalid(format!(
                "恢复中断且回滚失败（{e}）；请用安全副本救援，勿继续写入"
            ))
        })?;
    } else if journal.safety.is_none() && db_path.is_file() {
        // 首次安装且未提交：没有旧库可回，删除半套 B 库，回到“无库”。
        remove_sidecars(db_path);
        let _ = fs::remove_file(db_path);
    }
    match journal.old_gen.as_deref() {
        Some(old) => write_current(photo_root, old)?,
        None => {
            let _ = fs::remove_file(photo_root.join(CURRENT_FILE));
        }
    }
    if let Some(new) = journal.new_gen.as_deref() {
        if journal.old_gen.as_deref() != Some(new) {
            let _ = fs::remove_dir_all(photo_root.join(new));
        }
    }
    let _ = fs::remove_file(&journal_path);
    if db_path.is_file() {
        let conn = reopen(db_path)?;
        backup::validate_open_connection(&conn)?;
    } else if journal.safety.is_some() {
        return Err(StorageError::Invalid(
            "恢复中断且主库缺失；请用安全副本救援".into(),
        ));
    }
    Ok(true)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Phase {
    Prepared,
    DbSwapped,
    Committed,
}

impl Phase {
    fn as_str(self) -> &'static str {
        match self {
            Phase::Prepared => "prepared",
            Phase::DbSwapped => "db_swapped",
            Phase::Committed => "committed",
        }
    }
    fn parse(s: &str) -> Option<Self> {
        match s {
            "prepared" => Some(Phase::Prepared),
            "db_swapped" => Some(Phase::DbSwapped),
            "committed" => Some(Phase::Committed),
            _ => None,
        }
    }
}

struct Journal {
    op_id: String,
    phase: Phase,
    rollback: String,
    new_gen: Option<String>,
    old_gen: Option<String>,
    safety: Option<String>,
}

impl Journal {
    fn write(&self, path: &Path) -> Result<(), StorageError> {
        let text = format!(
            "rstar-restore-journal\nversion={JOURNAL_VERSION}\nop_id={}\nphase={}\n\
             rollback={}\nnew_gen={}\nold_gen={}\nsafety={}\n",
            self.op_id,
            self.phase.as_str(),
            self.rollback,
            self.new_gen.as_deref().unwrap_or(""),
            self.old_gen.as_deref().unwrap_or(""),
            self.safety.as_deref().unwrap_or(""),
        );
        let tmp = path.with_extension("txt.tmp");
        {
            let mut f = File::create(&tmp)?;
            f.write_all(text.as_bytes())?;
            f.flush()?;
            f.sync_all()?;
        }
        fs::rename(&tmp, path)?;
        sync_parent(path);
        Ok(())
    }

    fn read(path: &Path) -> Result<Self, StorageError> {
        let text = fs::read_to_string(path)?;
        let mut lines = text.lines();
        if lines.next() != Some("rstar-restore-journal") {
            return Err(StorageError::Invalid("恢复日志格式未知".into()));
        }
        let mut kv: HashMap<&str, &str> = HashMap::new();
        let mut version = None;
        for line in lines {
            if line.is_empty() {
                continue;
            }
            let (k, v) = line
                .split_once('=')
                .ok_or_else(|| StorageError::Invalid("恢复日志行格式非法".into()))?;
            if k == "version" {
                version = v.parse::<u32>().ok();
            }
            if kv.insert(k, v).is_some() {
                return Err(StorageError::Invalid("恢复日志键重复".into()));
            }
        }
        if version != Some(JOURNAL_VERSION) {
            return Err(StorageError::Invalid("恢复日志版本不支持".into()));
        }
        let get = |k: &str| kv.get(k).copied();
        let nonempty = |k: &str| get(k).filter(|s| !s.is_empty()).map(str::to_string);
        let rollback = nonempty("rollback").unwrap_or_default();
        if !rollback.starts_with(".ledger.db.rollback-")
            || rollback.contains(['/', '\\'])
            || rollback.contains("..")
        {
            return Err(StorageError::Invalid("恢复日志回滚名非法".into()));
        }
        let new_gen = nonempty("new_gen");
        let old_gen = nonempty("old_gen");
        if let Some(g) = new_gen.as_deref() {
            validate_gen_name(g)?;
        }
        if let Some(g) = old_gen.as_deref() {
            validate_gen_name(g)?;
        }
        Ok(Self {
            op_id: get("op_id").unwrap_or_default().to_string(),
            phase: get("phase")
                .and_then(Phase::parse)
                .ok_or_else(|| StorageError::Invalid("恢复日志阶段非法".into()))?,
            rollback,
            new_gen,
            old_gen,
            safety: nonempty("safety"),
        })
    }
}

// ---------- 辅助 ----------

fn new_ticket_id(source_digest: &str, db_digest: &str, now_ms: i64) -> String {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let mut h = Sha256::new();
    h.update(b"rstar-restore-ticket-v1");
    h.update(source_digest.as_bytes());
    h.update(db_digest.as_bytes());
    h.update(now_ms.to_le_bytes());
    h.update(nanos.to_le_bytes());
    h.update(std::process::id().to_le_bytes());
    let hex = format!("{:x}", h.finalize());
    hex.chars().take(32).collect()
}

fn short(digest: &str) -> String {
    digest.chars().take(16).collect()
}

fn unique_dir(root: &Path, tag: &str) -> Result<PathBuf, StorageError> {
    fs::create_dir_all(root)?;
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    for seq in 0u32.. {
        let p = root.join(format!("{tag}-{}-{nanos}-{seq}", std::process::id()));
        match fs::create_dir(&p) {
            Ok(()) => return Ok(p),
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(e) => return Err(e.into()),
        }
    }
    Err(StorageError::Invalid("无法创建暂存目录".into()))
}

fn target_fingerprint(conn: &Connection) -> Result<String, StorageError> {
    // 内容级摘要：明细逐行（含备注/商家原文）、账户与配置逐项纳入，
    // 同长度备注改写也能使旧票据失效；字段用长度前缀避免拼接歧义。
    let mut h = Sha256::new();
    h.update(b"rstar-restore-target-v2");
    {
        let mut stmt = conn.prepare(
            "SELECT id, book_id, detail_type, time_ms, amount_cents,
                    COALESCE(refund_amount_cents, 0), COALESCE(category_id, 0),
                    COALESCE(group_id, 0), COALESCE(account_id, 0),
                    COALESCE(target_account_id, 0), deleted,
                    COALESCE(remark, ''), COALESCE(shop_name, '')
             FROM details ORDER BY id",
        )?;
        let rows = stmt.query_map([], |r| {
            Ok((
                r.get::<_, i64>(0)?,
                r.get::<_, i64>(1)?,
                r.get::<_, i64>(2)?,
                r.get::<_, i64>(3)?,
                r.get::<_, i64>(4)?,
                r.get::<_, i64>(5)?,
                r.get::<_, i64>(6)?,
                r.get::<_, i64>(7)?,
                r.get::<_, i64>(8)?,
                r.get::<_, i64>(9)?,
                r.get::<_, i64>(10)?,
                r.get::<_, String>(11)?,
                r.get::<_, String>(12)?,
            ))
        })?;
        for row in rows {
            let (id, book, kind, ms, amount, refund, cat, grp, acc, tgt, deleted, remark, shop) =
                row?;
            for v in [
                id, book, kind, ms, amount, refund, cat, grp, acc, tgt, deleted,
            ] {
                h.update(v.to_le_bytes());
            }
            for text in [remark, shop] {
                let bytes = text.as_bytes();
                h.update((bytes.len() as u64).to_le_bytes());
                h.update(bytes);
            }
        }
    }
    {
        let mut stmt = conn.prepare(
            "SELECT id, book_id, balance_cents, opening_balance_cents, deleted FROM accounts ORDER BY id",
        )?;
        let rows = stmt.query_map([], |r| {
            Ok((
                r.get::<_, i64>(0)?,
                r.get::<_, i64>(1)?,
                r.get::<_, i64>(2)?,
                r.get::<_, i64>(3)?,
                r.get::<_, i64>(4)?,
            ))
        })?;
        for row in rows {
            let (id, book, balance, opening, deleted) = row?;
            for v in [id, book, balance, opening, deleted] {
                h.update(v.to_le_bytes());
            }
        }
    }
    {
        let mut stmt = conn.prepare("SELECT key, value FROM configs ORDER BY key")?;
        let rows = stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))?;
        for row in rows {
            let (key, value) = row?;
            for text in [key, value] {
                let bytes = text.as_bytes();
                h.update((bytes.len() as u64).to_le_bytes());
                h.update(bytes);
            }
        }
    }
    Ok(format!("{:x}", h.finalize()))
}

fn file_digest(path: &Path) -> Result<String, StorageError> {
    let mut f = File::open(path)?;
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

fn read_current(photo_root: &Path) -> Result<Option<String>, StorageError> {
    let path = photo_root.join(CURRENT_FILE);
    match fs::symlink_metadata(&path) {
        Ok(m) if m.file_type().is_symlink() || !m.is_file() => {
            return Err(StorageError::Invalid("照片 CURRENT 不是普通文件".into()));
        }
        Ok(_) => {}
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(e.into()),
    }
    let name = fs::read_to_string(&path)?;
    let name = name.trim().to_string();
    validate_gen_name(&name)?;
    Ok(Some(name))
}

fn write_current(photo_root: &Path, gen: &str) -> Result<(), StorageError> {
    validate_gen_name(gen)?;
    fs::create_dir_all(photo_root)?;
    let path = photo_root.join(CURRENT_FILE);
    let tmp = photo_root.join(format!(".CURRENT-{}", std::process::id()));
    {
        let mut f = File::create(&tmp)?;
        f.write_all(format!("{gen}\n").as_bytes())?;
        f.flush()?;
        f.sync_all()?;
    }
    fs::rename(&tmp, &path)?;
    sync_parent(&path);
    Ok(())
}

fn validate_gen_name(name: &str) -> Result<(), StorageError> {
    if !name.starts_with("gen-")
        || name.len() > 96
        || !name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
    {
        return Err(StorageError::Invalid("照片代名非法".into()));
    }
    Ok(())
}

fn copy_dir(src: &Path, dst: &Path) -> Result<(), StorageError> {
    fs::create_dir_all(dst)?;
    for entry in fs::read_dir(src)? {
        let entry = entry?;
        let ty = entry.file_type()?;
        if ty.is_symlink() || (!ty.is_file() && !ty.is_dir()) {
            return Err(StorageError::Invalid("照片目录含不支持的文件类型".into()));
        }
        let target = dst.join(entry.file_name());
        if ty.is_dir() {
            copy_dir(&entry.path(), &target)?;
        } else {
            fs::copy(entry.path(), &target)?;
        }
    }
    Ok(())
}

fn cleanup_prepared(photo_root: &Path, new_gen: &Path, journal: &Path, staging: &Path) {
    // 防御：只删除 photo_root 直接子目录。
    if new_gen.parent() == Some(photo_root) {
        let _ = fs::remove_dir_all(new_gen);
    }
    let _ = fs::remove_file(journal);
    let _ = fs::remove_dir_all(staging);
}

fn restore_connection<F>(slot: &mut Option<Connection>, db_path: &Path, reopen: &F)
where
    F: Fn(&Path) -> Result<Connection, StorageError>,
{
    if db_path.is_file() {
        *slot = reopen(db_path).ok();
    }
}

fn remove_sidecars(db_path: &Path) {
    for suffix in ["-wal", "-shm", "-journal"] {
        let mut p = db_path.to_path_buf().into_os_string();
        p.push(suffix);
        let _ = fs::remove_file(p);
    }
}

fn sync_parent(path: &Path) {
    if let Some(parent) = path.parent() {
        if let Ok(f) = File::open(parent) {
            let _ = f.sync_all();
        }
    }
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]

    use super::*;
    use crate::backup_package::{write_package, PhotoInput};

    struct TempDir(PathBuf);
    impl TempDir {
        fn new(tag: &str) -> Self {
            let nanos = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos();
            let p =
                std::env::temp_dir().join(format!("rstar-b2-{tag}-{}-{nanos}", std::process::id()));
            fs::create_dir_all(&p).unwrap();
            Self(p)
        }
        fn path(&self) -> &Path {
            &self.0
        }
    }
    impl Drop for TempDir {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    const PW: &str = "synthetic-pass-123";

    fn make_db(path: &Path, book: i64, amount: i64, account_balance_note: i64) {
        let conn = crate::open(path).unwrap();
        conn.execute(
            "INSERT INTO currencies(id, code, name) VALUES (0, 'CNY', '人民币')",
            [],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO books(id, name) VALUES (?1, ?2)",
            rusqlite::params![book, format!("Book{book}")],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO accounts(id, book_id, name, balance_cents) VALUES (?1, ?2, 'cash', 0)",
            rusqlite::params![book * 10, book],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO details(id, book_id, detail_type, time_ms, amount_cents, account_id)
             VALUES (?1, ?2, 0, 1700000000000, ?3, ?4)",
            rusqlite::params![book * 100, book, amount, book * 10],
        )
        .unwrap();
        conn.execute(
            "UPDATE accounts SET balance_cents = ?1 WHERE id = ?2",
            rusqlite::params![-amount + account_balance_note, book * 10],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO configs(key, value) VALUES ('current_book_id', ?1)
             ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            [book.to_string()],
        )
        .unwrap();
        conn.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);")
            .unwrap();
    }

    fn reopen(path: &Path) -> Result<Connection, StorageError> {
        let conn = Connection::open(path)?;
        crate::apply_pragmas(&conn, true)?;
        crate::migrate::migrate(&conn)?;
        Ok(conn)
    }

    fn build_package(dir: &Path, b_db: &Path, photos: &[(&str, &[u8])]) -> PathBuf {
        let out = dir.join("backup.rstar");
        let inputs: Vec<PhotoInput<'_>> = photos
            .iter()
            .map(|(k, b)| PhotoInput { key: k, bytes: b })
            .collect();
        write_package(b_db, &inputs, &out, Some(PW), 1_700_000_500_000).unwrap();
        out
    }

    fn state(dir: &Path) -> (PathBuf, PathBuf, PathBuf) {
        (
            dir.join("ledger.db"),
            dir.join("photos"),
            dir.join("safety"),
        )
    }

    fn setup_a(dir: &Path) -> (PathBuf, PathBuf, PathBuf, Option<Connection>) {
        let (db, photos, safety) = state(dir);
        make_db(&db, 1, 1000, 0);
        fs::create_dir_all(photos.join("gen-old")).unwrap();
        fs::write(photos.join("gen-old/old.bin"), b"old-photo").unwrap();
        write_current(&photos, "gen-old").unwrap();
        let slot = reopen(&db).unwrap();
        (db, photos, safety, Some(slot))
    }

    /// 预览后即使只改同长度备注，旧票据也必须失效，且保留用户刚做的修改。
    #[test]
    fn ticket_invalidated_by_same_length_remark_edit() {
        let dir = TempDir::new("ticket_remark");
        let (db, photos, safety, mut slot) = setup_a(dir.path());
        {
            let conn = slot.as_ref().unwrap();
            conn.execute("UPDATE details SET remark = 'AAAA'", [])
                .unwrap();
        }
        let b_db = dir.path().join("b.db");
        make_db(&b_db, 9, 2500, 0);
        let pkg = build_package(dir.path(), &b_db, &[]);
        let preview = inspect_bundle(
            &pkg,
            Some(PW),
            &dir.path().join("stage"),
            slot.as_ref(),
            1_700_000_600_000,
        )
        .unwrap();
        {
            let conn = slot.as_ref().unwrap();
            conn.execute("UPDATE details SET remark = 'BBBB'", [])
                .unwrap();
        }
        let err = commit_restore(
            &mut slot,
            &db,
            &photos,
            &safety,
            &preview.ticket,
            1_700_000_700_000,
            reopen,
        )
        .unwrap_err()
        .to_string();
        assert!(err.contains("目标已变化"), "{err}");
        let conn = reopen(&db).unwrap();
        let remark: String = conn
            .query_row("SELECT remark FROM details LIMIT 1", [], |r| r.get(0))
            .unwrap();
        assert_eq!(remark, "BBBB", "用户刚改的备注必须保留");
    }

    /// T6：包内只有账本 9 且没有 `current_book_id` 时，预览必须给出 9（而不是固定 1）。
    #[test]
    fn preview_picks_first_book_when_config_missing() {
        let dir = TempDir::new("preview_nocfg");
        let b_db = dir.path().join("b.db");
        make_db(&b_db, 9, 1234, 0);
        {
            let conn = Connection::open(&b_db).unwrap();
            conn.execute("DELETE FROM configs WHERE key = 'current_book_id'", [])
                .unwrap();
        }
        let pkg = build_package(dir.path(), &b_db, &[]);
        let preview = inspect_bundle(
            &pkg,
            Some(PW),
            &dir.path().join("stage"),
            None,
            1_700_000_600_000,
        )
        .unwrap();
        assert_eq!(preview.current_book_id, 9);
        assert_eq!(preview.book_count, 1);
        assert_eq!(preview.detail_count, 1);
        assert_eq!(preview.amount_sum_cents, 1234);
    }

    #[test]
    fn preview_and_commit_swap_db_and_photo_generation() {
        let dir = TempDir::new("commit");
        let (db, photos, safety, mut slot) = setup_a(dir.path());
        let b_db = dir.path().join("b.db");
        make_db(&b_db, 9, 2500, 0);
        let pkg = build_package(dir.path(), &b_db, &[("a.png", b"AAA"), ("b.png", b"BBB")]);
        let pkg_digest = file_digest(&pkg).unwrap();

        let preview = inspect_bundle(
            &pkg,
            Some(PW),
            &dir.path().join("stage"),
            slot.as_ref(),
            1_700_000_600_000,
        )
        .unwrap();
        assert_eq!(
            preview.schema_version,
            i64::from(crate::migrate::SCHEMA_VERSION)
        );
        assert_eq!(preview.book_count, 1);
        assert_eq!(preview.detail_count, 1);
        assert_eq!(preview.amount_sum_cents, 2500);
        assert_eq!(preview.photo_count, 2);
        assert_eq!(preview.current_book_id, 9);

        let out = commit_restore(
            &mut slot,
            &db,
            &photos,
            &safety,
            &preview.ticket,
            1_700_000_700_000,
            reopen,
        )
        .unwrap();
        assert!(out.replaced);
        assert!(out.safety_copy.as_ref().unwrap().is_file());
        let safety_photos = out.safety_photos.unwrap();
        assert_eq!(
            fs::read(safety_photos.join("old.bin")).unwrap(),
            b"old-photo"
        );
        let gen = out.photos_generation.unwrap();
        assert_eq!(read_current(&photos).unwrap(), Some(gen.clone()));
        assert_eq!(
            fs::read(photos.join(&gen).join("photos/a.png")).unwrap(),
            b"AAA"
        );
        assert_eq!(
            fs::read(photos.join(&gen).join("photos/b.png")).unwrap(),
            b"BBB"
        );
        assert!(!photos.join("gen-old").exists());
        assert_eq!(file_digest(&pkg).unwrap(), pkg_digest, "源包不得改动");
        // 安全副本可独立打开并仍是 A
        let safety_conn = Connection::open(out.safety_copy.as_ref().unwrap()).unwrap();
        backup::validate_open_connection(&safety_conn).unwrap();
        let old_book: i64 = safety_conn
            .query_row("SELECT id FROM books", [], |r| r.get(0))
            .unwrap();
        assert_eq!(old_book, 1);

        let conn = slot.as_ref().unwrap();
        let (book, amount): (i64, i64) = conn
            .query_row(
                "SELECT b.id, d.amount_cents FROM books b, details d LIMIT 1",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        assert_eq!((book, amount), (9, 2500));
        // 票据一次性
        assert!(commit_restore(
            &mut slot,
            &db,
            &photos,
            &safety,
            &preview.ticket,
            1_700_000_800_000,
            reopen
        )
        .is_err());
        // 再次启动无待恢复日志
        assert!(!recover_pending_restore(&db, &photos, reopen).unwrap());
    }

    #[test]
    fn wrong_password_and_cancel_do_not_touch_live_db() {
        let dir = TempDir::new("cancel");
        let (db, photos, _safety, mut slot) = setup_a(dir.path());
        let b_db = dir.path().join("b.db");
        make_db(&b_db, 9, 2500, 0);
        let pkg = build_package(dir.path(), &b_db, &[]);
        assert!(inspect_bundle(
            &pkg,
            Some("wrong-pass-123"),
            &dir.path().join("stage"),
            slot.as_ref(),
            1,
        )
        .is_err());

        let preview =
            inspect_bundle(&pkg, Some(PW), &dir.path().join("stage"), slot.as_ref(), 2).unwrap();
        cancel_restore(&preview.ticket).unwrap();
        assert!(commit_restore(
            &mut slot,
            &db,
            &photos,
            &dir.path().join("safety"),
            &preview.ticket,
            3,
            reopen
        )
        .is_err());
        let conn = slot.as_ref().unwrap();
        let book: i64 = conn
            .query_row("SELECT id FROM books", [], |r| r.get(0))
            .unwrap();
        assert_eq!(book, 1);
    }

    #[test]
    fn crash_after_db_swap_converges_back_to_old_group() {
        let dir = TempDir::new("crashdb");
        let (db, photos, safety, mut slot) = setup_a(dir.path());
        let b_db = dir.path().join("b.db");
        make_db(&b_db, 9, 2500, 0);
        let pkg = build_package(dir.path(), &b_db, &[("a.png", b"AAA")]);
        let preview = inspect_bundle(
            &pkg,
            Some(PW),
            &dir.path().join("stage"),
            slot.as_ref(),
            1_700_000_600_000,
        )
        .unwrap();
        let err = commit_restore_inner(
            &mut slot,
            &db,
            &photos,
            &safety,
            &preview.ticket,
            1_700_000_700_000,
            &reopen,
            Some(FailPoint::AfterDbSwap),
        )
        .unwrap_err();
        assert!(err.to_string().contains("TEST_CRASH"));
        // 模拟进程退出：连接消失，只剩磁盘状态。
        drop(slot);
        assert!(recover_pending_restore(&db, &photos, reopen).unwrap());
        let conn = reopen(&db).unwrap();
        let book: i64 = conn
            .query_row("SELECT id FROM books", [], |r| r.get(0))
            .unwrap();
        assert_eq!(book, 1, "应回到旧库");
        assert_eq!(read_current(&photos).unwrap().as_deref(), Some("gen-old"));
        assert_eq!(
            fs::read(photos.join("gen-old/old.bin")).unwrap(),
            b"old-photo"
        );
        assert!(!db.parent().unwrap().join(JOURNAL_FILE).exists());
    }

    #[test]
    fn crash_after_prepare_removes_new_generation() {
        let dir = TempDir::new("crashprep");
        let (db, photos, safety, mut slot) = setup_a(dir.path());
        let b_db = dir.path().join("b.db");
        make_db(&b_db, 9, 2500, 0);
        let pkg = build_package(dir.path(), &b_db, &[]);
        let preview =
            inspect_bundle(&pkg, Some(PW), &dir.path().join("stage"), slot.as_ref(), 10).unwrap();
        let err = commit_restore_inner(
            &mut slot,
            &db,
            &photos,
            &safety,
            &preview.ticket,
            11,
            &reopen,
            Some(FailPoint::AfterPrepare),
        )
        .unwrap_err();
        assert!(err.to_string().contains("TEST_CRASH"));
        // 崩溃点保留了新代（尚未切换 CURRENT）；重放应删除半套新代。
        assert!(fs::read_dir(&photos).unwrap().count() >= 3);
        drop(slot);
        assert!(recover_pending_restore(&db, &photos, reopen).unwrap());
        let entries: Vec<_> = fs::read_dir(&photos)
            .unwrap()
            .filter_map(|e| e.ok())
            .map(|e| e.file_name().to_string_lossy().to_string())
            .collect();
        assert_eq!(entries.len(), 2, "{entries:?}");
        assert!(entries.contains(&"gen-old".to_string()));
        assert!(entries.contains(&"CURRENT".to_string()));
        let conn = reopen(&db).unwrap();
        let book: i64 = conn
            .query_row("SELECT id FROM books", [], |r| r.get(0))
            .unwrap();
        assert_eq!(book, 1);
    }

    #[test]
    fn safety_copy_failure_leaves_target_untouched() {
        let dir = TempDir::new("safetyfail");
        let (db, photos, safety, mut slot) = setup_a(dir.path());
        fs::write(&safety, b"not-a-directory").unwrap();
        let b_db = dir.path().join("b.db");
        make_db(&b_db, 9, 2500, 0);
        let pkg = build_package(dir.path(), &b_db, &[]);
        let preview =
            inspect_bundle(&pkg, Some(PW), &dir.path().join("stage"), slot.as_ref(), 40).unwrap();
        let err = commit_restore(
            &mut slot,
            &db,
            &photos,
            &safety,
            &preview.ticket,
            41,
            reopen,
        )
        .unwrap_err();
        assert!(
            err.to_string().contains("IO") || err.to_string().contains("目录"),
            "{err}"
        );
        let conn = slot.as_ref().unwrap();
        let book: i64 = conn
            .query_row("SELECT id FROM books", [], |r| r.get(0))
            .unwrap();
        assert_eq!(book, 1);
        assert_eq!(read_current(&photos).unwrap().as_deref(), Some("gen-old"));
        assert!(!db.parent().unwrap().join(JOURNAL_FILE).exists());
    }

    #[test]
    fn hundred_photos_are_restored_and_old_generation_kept_in_safety() {
        let dir = TempDir::new("hundred");
        let (db, photos, safety, mut slot) = setup_a(dir.path());
        let b_db = dir.path().join("b.db");
        make_db(&b_db, 9, 2500, 0);
        let owned: Vec<(String, Vec<u8>)> = (0..100)
            .map(|i| (format!("img-{i}.bin"), vec![i as u8; 16]))
            .collect();
        let inputs: Vec<(&str, &[u8])> = owned
            .iter()
            .map(|(k, b)| (k.as_str(), b.as_slice()))
            .collect();
        let pkg = build_package(dir.path(), &b_db, &inputs);
        let preview =
            inspect_bundle(&pkg, Some(PW), &dir.path().join("stage"), slot.as_ref(), 50).unwrap();
        assert_eq!(preview.photo_count, 100);
        let out = commit_restore(
            &mut slot,
            &db,
            &photos,
            &safety,
            &preview.ticket,
            51,
            reopen,
        )
        .unwrap();
        let gen = out.photos_generation.unwrap();
        let restored: Vec<_> = fs::read_dir(photos.join(&gen).join("photos"))
            .unwrap()
            .filter_map(|e| e.ok())
            .collect();
        assert_eq!(restored.len(), 100);
        assert_eq!(
            fs::read(photos.join(&gen).join("photos/img-99.bin")).unwrap(),
            vec![99u8; 16]
        );
        assert!(out.safety_photos.unwrap().join("old.bin").is_file());
        assert!(!photos.join("gen-old").exists());
    }

    #[test]
    fn reopen_failure_rolls_back_db_and_photos() {
        let dir = TempDir::new("reopenfail");
        let (db, photos, safety, mut slot) = setup_a(dir.path());
        let b_db = dir.path().join("b.db");
        make_db(&b_db, 9, 2500, 0);
        let pkg = build_package(dir.path(), &b_db, &[("a.png", b"AAA")]);
        let preview =
            inspect_bundle(&pkg, Some(PW), &dir.path().join("stage"), slot.as_ref(), 30).unwrap();
        let fail = std::cell::Cell::new(true);
        let reopen_fail = |p: &Path| -> Result<Connection, StorageError> {
            if fail.get() {
                Err(StorageError::Invalid("INJECTED_REOPEN_FAIL".into()))
            } else {
                reopen(p)
            }
        };
        let err = commit_restore(
            &mut slot,
            &db,
            &photos,
            &safety,
            &preview.ticket,
            31,
            reopen_fail,
        )
        .unwrap_err();
        assert!(err.to_string().contains("已回滚"), "{err}");
        fail.set(false);
        let conn = reopen(&db).unwrap();
        backup::validate_open_connection(&conn).unwrap();
        let book: i64 = conn
            .query_row("SELECT id FROM books", [], |r| r.get(0))
            .unwrap();
        assert_eq!(book, 1);
        assert_eq!(read_current(&photos).unwrap().as_deref(), Some("gen-old"));
        assert!(!db.parent().unwrap().join(JOURNAL_FILE).exists());
    }

    #[test]
    fn committed_journal_keeps_new_group_on_restart() {
        let dir = TempDir::new("committed");
        let (db, photos, safety, mut slot) = setup_a(dir.path());
        let b_db = dir.path().join("b.db");
        make_db(&b_db, 9, 2500, 0);
        let pkg = build_package(dir.path(), &b_db, &[]);
        let preview =
            inspect_bundle(&pkg, Some(PW), &dir.path().join("stage"), slot.as_ref(), 20).unwrap();
        commit_restore(
            &mut slot,
            &db,
            &photos,
            &safety,
            &preview.ticket,
            21,
            reopen,
        )
        .unwrap();
        // 手工重建“已提交但未清理”的日志状态：rollback/旧代已删，日志残留。
        let op = "committed-test";
        let journal = Journal {
            op_id: op.into(),
            phase: Phase::Committed,
            rollback: format!(".ledger.db.rollback-{op}"),
            new_gen: read_current(&photos).unwrap(),
            old_gen: None,
            safety: None,
        };
        journal
            .write(&db.parent().unwrap().join(JOURNAL_FILE))
            .unwrap();
        drop(slot);
        assert!(recover_pending_restore(&db, &photos, reopen).unwrap());
        let conn = reopen(&db).unwrap();
        let book: i64 = conn
            .query_row("SELECT id FROM books", [], |r| r.get(0))
            .unwrap();
        assert_eq!(book, 9, "已提交 → 保留新库");
        assert!(!db.parent().unwrap().join(JOURNAL_FILE).exists());
    }

    #[test]
    fn commit_ledger_restore_swaps_db_and_photo_generation() {
        let dir = TempDir::new("pair-ok");
        let (db, photos, safety, mut slot) = setup_a(dir.path());
        let staging = dir.path().join("pair-stage");
        fs::create_dir_all(staging.join("photos/book_1")).unwrap();
        let staged_db = staging.join("db.sqlite");
        make_db(&staged_db, 2, 5000, 0);
        {
            let conn = Connection::open(&staged_db).unwrap();
            conn.execute(
                "UPDATE details SET img_json = '{\"s\":[\"book_1/a.jpg\"]}' WHERE id = 200",
                [],
            )
            .unwrap();
            conn.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);")
                .unwrap();
        }
        fs::write(staging.join("photos/book_1/a.jpg"), b"paired-photo").unwrap();

        let outcome = commit_ledger_restore(
            &mut slot,
            &db,
            &photos,
            &safety,
            &staging,
            1_700_000_600_000,
            false,
            reopen,
        )
        .unwrap();

        assert!(outcome.missing_photo_keys.is_empty());
        let generation = outcome.restore.photos_generation.clone().unwrap();
        assert!(photos
            .join(&generation)
            .join("photos/book_1/a.jpg")
            .is_file());
        assert_eq!(
            read_current(&photos).unwrap().as_deref(),
            Some(generation.as_str())
        );
        let conn = slot.as_ref().unwrap();
        let amount: i64 = conn
            .query_row("SELECT amount_cents FROM details WHERE id = 200", [], |r| {
                r.get(0)
            })
            .unwrap();
        assert_eq!(amount, 5000, "活库已换成配对恢复的账本");
        assert!(!staging.exists(), "提交后暂存目录应被清理");
    }

    #[test]
    fn commit_ledger_restore_reports_missing_photos_instead_of_silent_loss() {
        let dir = TempDir::new("pair-missing");
        let (db, photos, safety, mut slot) = setup_a(dir.path());
        let staging = dir.path().join("pair-stage");
        fs::create_dir_all(staging.join("photos")).unwrap();
        let staged_db = staging.join("db.sqlite");
        make_db(&staged_db, 2, 7000, 0);
        {
            let conn = Connection::open(&staged_db).unwrap();
            conn.execute(
                "UPDATE details SET img_json = '{\"s\":[\"book_1/miss.jpg\"]}' WHERE id = 200",
                [],
            )
            .unwrap();
            conn.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);")
                .unwrap();
        }

        let err = commit_ledger_restore(
            &mut slot,
            &db,
            &photos,
            &safety,
            &staging,
            1_700_000_700_000,
            false,
            reopen,
        )
        .unwrap_err();
        assert!(
            err.to_string().contains("缺少 1 张照片"),
            "缺图必须明确拒绝：{err}"
        );

        // 用户确认后允许缺图提交，但结果必须如实列出缺失键。
        let outcome = commit_ledger_restore(
            &mut slot,
            &db,
            &photos,
            &safety,
            &staging,
            1_700_000_700_001,
            true,
            reopen,
        )
        .unwrap();
        assert_eq!(outcome.missing_photo_keys, vec!["book_1/miss.jpg"]);
    }

    /// `.rstar` 包恢复同样只认本机会话：恢复后单键 token 包与 drive 必须回填。
    #[test]
    fn commit_restore_keeps_local_cloud_session() {
        let dir = TempDir::new("keep-session");
        let (db, photos, safety, mut slot) = setup_a(dir.path());
        {
            let conn = slot.as_ref().unwrap();
            conn.execute(
                "INSERT OR REPLACE INTO configs(key, value)
                 VALUES ('alipan_token_bundle', ?1)",
                ["{\"refresh\":\"LOCAL_BUNDLE\"}"],
            )
            .unwrap();
            conn.execute(
                "INSERT OR REPLACE INTO configs(key, value)
                 VALUES ('alipan_drive_id', 'LOCAL_DRIVE')",
                [],
            )
            .unwrap();
        }
        let b_db = dir.path().join("b.db");
        make_db(&b_db, 9, 2500, 0);
        let pkg = build_package(dir.path(), &b_db, &[]);
        let preview =
            inspect_bundle(&pkg, Some(PW), &dir.path().join("stage"), slot.as_ref(), 40).unwrap();
        commit_restore(
            &mut slot,
            &db,
            &photos,
            &safety,
            &preview.ticket,
            41,
            reopen,
        )
        .unwrap();
        let conn = slot.as_ref().unwrap();
        let bundle: String = conn
            .query_row(
                "SELECT value FROM configs WHERE key = 'alipan_token_bundle'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        let drive: String = conn
            .query_row(
                "SELECT value FROM configs WHERE key = 'alipan_drive_id'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(bundle, "{\"refresh\":\"LOCAL_BUNDLE\"}");
        assert_eq!(drive, "LOCAL_DRIVE");
    }

    #[test]
    fn rstar_v10_preview_warns_migration_to_v11() {
        let dir = TempDir::new("preview_v10");
        let b_db = dir.path().join("v10.db");
        {
            let conn = Connection::open(&b_db).unwrap();
            crate::migrate::migrate_to(&conn, 10).unwrap();
            conn.execute_batch(
                "INSERT INTO currencies(id, code, name, rate_x1000, use, auto, custom, sort, deleted)
                 VALUES (0, 'CNY', '人民币', 1000, 1, 0, 0, 0, 0);
                 INSERT INTO books(id, name, currency_id) VALUES (9, 'v10-book', 0);
                 INSERT INTO accounts(id, book_id, type, name, currency_id)
                 VALUES (90, 9, 0, 'cash', 0);
                 INSERT INTO details(id, book_id, detail_type, time_ms, amount_cents, currency_id,
                                     currency_rate_x1000, account_id)
                 VALUES (900, 9, 0, 1700000000000, 2500, 0, 1000, 90);
                 INSERT INTO configs(key, value) VALUES ('current_book_id', '9');",
            )
            .unwrap();
            conn.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);")
                .unwrap();
        }
        let pkg = build_package(dir.path(), &b_db, &[]);
        let preview = inspect_bundle(
            &pkg,
            Some(PW),
            &dir.path().join("stage"),
            None,
            1_700_000_600_000,
        )
        .unwrap();
        assert_eq!(preview.schema_version, 10);
        assert!(
            preview
                .warnings
                .iter()
                .any(|w| w.contains("v10") && w.contains("v11")),
            "v10 包预览应提示迁移 v11：{:?}",
            preview.warnings
        );
    }
}
