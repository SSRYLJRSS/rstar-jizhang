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

use std::collections::{BTreeMap, HashMap};
use std::fs::{self, File};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{SystemTime, UNIX_EPOCH};

use rusqlite::{Connection, OpenFlags};
use sha2::{Digest, Sha256};

use crate::backup;
use crate::backup_package;
use crate::backup_v5::{self, V5Domain, V5PhotoScope, V5PhotosMode};
use crate::StorageError;

/// 预览票据有效期（30 分钟）。
pub const TICKET_TTL_MS: i64 = 30 * 60 * 1000;
pub(crate) const CURRENT_FILE: &str = "CURRENT";
pub(crate) const JOURNAL_FILE: &str = ".rstar-restore-journal.txt";
const JOURNAL_VERSION: u32 = 3;
pub(crate) const RULES_SNAPSHOT_FILE: &str = "watched_snapshot.txt";
pub(crate) const ROLLBACK_INCOMPLETE_MARKER: &str = ".rollback-incomplete";
pub(crate) const RESTORE_NEW_PREFIX: &str = ".restore-new-";
pub(crate) const RESTORE_ROLLBACK_PREFIX: &str = ".restore-rollback-";
pub(crate) const ROLLBACK_META_FILE: &str = "meta.json";

/// 恢复后的规则处理模式（ADR-0082）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RuleRestoreMode {
    /// v3/v4：整组替换受管规则集合。
    Replace,
    /// v1/v2：保留本机规则（不触碰）。
    KeepLocalLegacy,
}

/// 规则组恢复结果（ADR-0082 §7.5）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RulesRestoreOutcome {
    /// rules_swap=0（旧 v1/v2 / 配对）：不适用规则结果。
    NotApplicable,
    /// rules_swap=1：新受管组完整安装且 journal=committed。
    Committed,
    /// rules_swap=1：live 规则未被触碰前失败。
    NotChanged,
    /// rules_swap=1：触碰到 live 后已按 meta 完整回滚并校验旧组。
    RolledBack,
    /// rules_swap=1：live 状态未知/回滚中途失败/无法确认完整组。
    RollbackIncomplete,
}

impl RulesRestoreOutcome {
    /// 稳定小写串（日志/诊断/测试序列化）。
    pub const fn as_str(self) -> &'static str {
        match self {
            RulesRestoreOutcome::NotApplicable => "not_applicable",
            RulesRestoreOutcome::Committed => "committed",
            RulesRestoreOutcome::NotChanged => "not_changed",
            RulesRestoreOutcome::RolledBack => "rolled_back",
            RulesRestoreOutcome::RollbackIncomplete => "rollback_incomplete",
        }
    }
}

/// 提交尝试：保留原始结果与可判别规则结果。
#[derive(Debug)]
pub struct RestoreAttempt {
    /// 原始恢复结果。
    pub result: Result<RestoreOutcome, StorageError>,
    /// 规则组结果判别。
    pub rules_outcome: RulesRestoreOutcome,
}

/// 启动收敛结果。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct RecoveryOutcome {
    /// 是否执行了恢复动作。
    pub recovered: bool,
    /// 规则组结果判别。
    pub rules_outcome: RulesRestoreOutcome,
    /// 是否存在待救援标记（桥层须拒绝重建并保持失效）。
    pub rescue_blocked: bool,
}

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
    /// 包是否 AES-256 加密（v2/v4 明文包 false）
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
    /// 是否需要旧版本迁移确认（`< SCHEMA_VERSION`）
    pub migration_required: bool,
    /// 迁移预览（`< SCHEMA_VERSION` 时存在；v1..v11 为清理形状，v12 为零删除结构升级）
    pub migration_preview: Option<crate::legacy_v12::MigrationPreview>,
    /// 迁移确认令牌（仅 migration_required）
    pub confirm_token: Option<String>,
    /// 目标当前摘要（用于 token 绑定）
    pub target_digest: Option<String>,
    /// 包格式版本（旧包 1-4；v5 由 [`crate::restore_v5`] 填充 5）。
    pub format_version: u32,
    /// 包内是否携带规则段（v3/v4）。
    pub rules_in_backup: bool,
    /// 包内是否包含覆盖文件。
    pub rule_override_present: bool,
    /// 包内受管订阅数。
    pub rule_subscription_count: usize,
    /// 规则恢复模式。
    pub rules_restore_mode: RuleRestoreMode,
    /// 包内可选域（旧包仅默认全选语义 `[Ledger]`；v5 取 manifest.domains）。
    pub domains: Vec<V5Domain>,
    /// 照片模式（旧包默认 Embedded）。
    pub photos_mode: V5PhotosMode,
    /// 照片范围（旧包默认 DetailsAndAvatars）。
    pub photo_scope: V5PhotoScope,
    /// 照片清单版本（旧包 0）。
    pub photo_manifest_version: i64,
    /// 包内照片键集摘要（旧包空串）。
    pub photo_key_set_sha256: String,
    /// v5 manifest 可空设备名。
    pub device_name: Option<String>,
    /// v5 manifest 可空安装标识。
    pub install_id: Option<String>,
    /// external_sync 票据私有暂存根目录（旧包/embedded 为 None）。
    pub external_staging_dir: Option<String>,
    /// 是否支持按域选择恢复（v5 true，旧包 false）。
    pub domain_selection_supported: bool,
    /// 是否需要外部共享照片 manifest 挂载（仅 v5 external_sync）。
    pub external_photo_manifest_required: bool,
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
    /// 规则安全副本目录（仅 rules_swap=1）。
    pub rules_safety_copy: Option<PathBuf>,
    /// 包格式版本。
    pub format_version: u32,
    /// 包内是否携带规则段。
    pub rules_in_backup: bool,
    /// 包内是否包含覆盖文件。
    pub rule_override_present: bool,
    /// 包内受管订阅数。
    pub rule_subscription_count: usize,
}

#[derive(Clone)]
struct TicketEntry {
    staging: PathBuf,
    db_digest: String,
    target_fingerprint: Option<String>,
    target_digest: Option<String>,
    expires_ms: i64,
    migration_required: bool,
    source_schema_version: i32,
    logical_state_digest: String,
    expected_deleted_ids: Vec<i64>,
    preview_digest: String,
    confirm_token: Option<String>,
    migration_confirmed: bool,
    precreated_safety: Option<PathBuf>,
    epoch_reason: &'static str,
    rules_swap: bool,
    target_rules_fingerprint: Option<String>,
    manifest_version: u32,
    rule_override: Option<backup_package::RuleFileEntry>,
    rule_subscriptions: Vec<backup_package::RuleFileEntry>,
}

static TICKETS: Mutex<Option<HashMap<String, TicketEntry>>> = Mutex::new(None);
/// 同一进程一次只允许一个恢复提交（库/图/日志是单实例资源）。
static RESTORE_LOCK: Mutex<()> = Mutex::new(());

/// 恢复提交/确认/挂载共用互斥锁（旧包票据与 v5 票据串行）。
pub(crate) fn lock_restore() -> std::sync::MutexGuard<'static, ()> {
    RESTORE_LOCK
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

fn tickets() -> std::sync::MutexGuard<'static, Option<HashMap<String, TicketEntry>>> {
    TICKETS
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

/// 预检 `.rstar`：完整验证包，解出 DB/照片/规则到 `staging_root` 下的私有目录，
/// 只读校验并签发票据。失败删除暂存，不触碰活库。
///
/// `rules_root=None` 仅允许旧 v1/v2 包与 v5 预览；旧 v3/v4 必须显式提供规则根，
/// v5 提交选中 rules 时也必须提供。
pub fn inspect_bundle(
    bundle: &Path,
    password: Option<&str>,
    staging_root: &Path,
    target: Option<&Connection>,
    rules_root: Option<&Path>,
    now_ms: i64,
) -> Result<RestorePreview, StorageError> {
    if !bundle.is_file() {
        return Err(StorageError::Invalid("备份文件不存在".into()));
    }
    if backup_v5::package_is_v5(bundle, password)? {
        return crate::restore_v5::inspect_v5_bundle(
            bundle,
            password,
            staging_root,
            target,
            rules_root,
            now_ms,
        );
    }
    let source_digest = file_digest(bundle)?;
    let staging = unique_dir(staging_root, "rstar-inspect")?;
    let result = inspect_inner(
        bundle,
        password,
        &staging,
        source_digest,
        target,
        rules_root,
        now_ms,
    );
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
    rules_root: Option<&Path>,
    now_ms: i64,
) -> Result<RestorePreview, StorageError> {
    let staged_db = staging.join("db.sqlite");
    // 同一包只在此处完整校验一次；后续解 DB/照片/规则复用已验证清单并逐条目
    // 校验大小与 SHA-256，避免预检对同一包重复验三遍。
    let manifest = backup_package::verify_package(bundle, password)?;
    backup_package::extract_database_verified(bundle, password, &staged_db, &manifest)?;
    let photos_dir = staging.join("photos");
    let photos = backup_package::extract_photos_verified(bundle, password, &photos_dir, &manifest)?;
    if photos != manifest.photos {
        return Err(StorageError::Invalid("照片清单不一致".into()));
    }
    let rules_swap = backup_package::is_rules_version(manifest.version);
    if rules_swap && rules_root.is_none() {
        return Err(StorageError::Invalid(
            "rules_root_required: rules_swap=1 需要 rules_root".into(),
        ));
    }
    if rules_swap {
        let staged_rules = staging.join("rules");
        backup_package::extract_rules_verified(bundle, password, &staged_rules, &manifest)?;
    }
    let target_rules_fingerprint = match (rules_swap, rules_root) {
        (true, Some(root)) => Some(rules_target_fingerprint(root)?),
        _ => None,
    };
    let db_digest = file_digest(&staged_db)?;
    backup::validate_snapshot(&staged_db)?;
    // 只读读取原包口径；不在暂存候选上原地 migrate。
    let (schema_version, detail_count, amount_sum_cents, book_count, current_book_id) = {
        let conn = Connection::open_with_flags(&staged_db, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
        let schema_version: i64 = conn.query_row("PRAGMA user_version", [], |r| r.get(0))?;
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
        (
            schema_version,
            detail_count,
            amount_sum_cents,
            book_count,
            current_book_id,
        )
    };
    let (migration_required, migration_preview, logical_state_digest, expected_deleted_ids) =
        if schema_version < i64::from(crate::migrate::SCHEMA_VERSION) {
            if schema_version <= 0 {
                return Err(StorageError::Invalid(format!(
                    "备份 schema 版本不支持：{schema_version}"
                )));
            }
            let sandbox = staging.join("sandbox");
            let insp = backup::inspect_legacy_snapshot(&staged_db, &sandbox)?;
            let _ = fs::remove_dir_all(&sandbox);
            (
                true,
                insp.migration_preview,
                insp.logical_state_digest.unwrap_or_default(),
                insp.expected_deleted_ids,
            )
        } else if schema_version == i64::from(crate::migrate::SCHEMA_VERSION) {
            (false, None, String::new(), Vec::new())
        } else {
            return Err(StorageError::Invalid(format!(
                "MIGRATION_ERR:future_version: 备份 schema v{schema_version} 高于当前支持"
            )));
        };

    let (target_exists, target_detail_count, target_book_count, target_fp, target_digest) =
        match target {
            Some(c) => (
                true,
                c.query_row("SELECT COUNT(*) FROM details WHERE deleted = 0", [], |r| {
                    r.get::<_, i64>(0)
                })?,
                c.query_row("SELECT COUNT(*) FROM books", [], |r| r.get::<_, i64>(0))?,
                Some(target_fingerprint(c)?),
                Some(target_digest(c)?),
            ),
            None => (false, 0, 0, None, None),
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

    let preview_digest = preview_digest_for(
        "rstar_restore",
        &db_digest,
        i32::try_from(schema_version).unwrap_or(0),
        &logical_state_digest,
        &expected_deleted_ids,
    );
    let confirm_token = if migration_required {
        Some(confirm_token_for(
            "rstar_restore",
            &db_digest,
            i32::try_from(schema_version).unwrap_or(0),
            &logical_state_digest,
            &expected_deleted_ids,
            target_fp.as_deref().unwrap_or(""),
            target_digest.as_deref().unwrap_or(""),
        ))
    } else {
        None
    };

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
        migration_required,
        migration_preview,
        confirm_token: confirm_token.clone(),
        target_digest: target_digest.clone(),
        format_version: manifest.version,
        rules_in_backup: rules_swap,
        rule_override_present: manifest.rule_override_present(),
        rule_subscription_count: manifest.rule_subscription_count(),
        rules_restore_mode: if rules_swap {
            RuleRestoreMode::Replace
        } else {
            RuleRestoreMode::KeepLocalLegacy
        },
        domains: vec![V5Domain::Ledger],
        photos_mode: V5PhotosMode::Embedded,
        photo_scope: V5PhotoScope::DetailsAndAvatars,
        photo_manifest_version: 0,
        photo_key_set_sha256: String::new(),
        device_name: None,
        install_id: None,
        external_staging_dir: None,
        domain_selection_supported: false,
        external_photo_manifest_required: false,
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
            target_fingerprint: target_fp,
            target_digest,
            expires_ms: now_ms + TICKET_TTL_MS,
            migration_required,
            source_schema_version: i32::try_from(schema_version).unwrap_or(0),
            logical_state_digest,
            expected_deleted_ids,
            preview_digest,
            confirm_token,
            migration_confirmed: false,
            precreated_safety: None,
            epoch_reason: "rstar_restore",
            rules_swap,
            target_rules_fingerprint,
            manifest_version: manifest.version,
            rule_override: manifest.rule_override.clone(),
            rule_subscriptions: manifest.rule_subscriptions.clone(),
        },
    );
    Ok(preview)
}

/// 取消预检：删除暂存；票据立即失效。
pub fn cancel_restore(ticket: &str) -> Result<(), StorageError> {
    let removed = tickets().as_mut().and_then(|m| m.remove(ticket));
    if let Some(entry) = removed {
        let _ = fs::remove_dir_all(entry.staging);
        return Ok(());
    }
    crate::restore_v5::cancel_v5_ticket(ticket)
}

/// 确认 `.rstar` 恢复中的 v12 迁移预览：校验票据/token/暂存库摘要后放行提交。
pub fn confirm_restore(ticket: &str, confirm_token: &str) -> Result<(), StorageError> {
    let _guard = lock_restore();
    let old_present = tickets().as_ref().is_some_and(|m| m.contains_key(ticket));
    if !old_present {
        return crate::restore_v5::confirm_v5_restore_locked(ticket, confirm_token);
    }
    let mut map = tickets();
    let Some(entry) = map.as_mut().and_then(|m| m.get_mut(ticket)) else {
        return Err(confirmation_required("恢复票据不存在或已失效"));
    };
    if !entry.migration_required {
        return Ok(());
    }
    let recomputed_preview = preview_digest_for(
        "rstar_restore",
        &entry.db_digest,
        entry.source_schema_version,
        &entry.logical_state_digest,
        &entry.expected_deleted_ids,
    );
    if recomputed_preview != entry.preview_digest {
        let staging = entry.staging.clone();
        if let Some(m) = map.as_mut() {
            m.remove(ticket);
        }
        let _ = fs::remove_dir_all(staging);
        return Err(preview_changed());
    }
    let token_ok = entry
        .confirm_token
        .as_deref()
        .map(|expected| expected == confirm_token)
        .unwrap_or(false);
    if !token_ok {
        return Err(confirmation_required("确认令牌无效"));
    }
    let staged_db = entry.staging.join("db.sqlite");
    if !staged_db.is_file() || file_digest(&staged_db)? != entry.db_digest {
        let staging = entry.staging.clone();
        if let Some(m) = map.as_mut() {
            m.remove(ticket);
        }
        let _ = fs::remove_dir_all(staging);
        return Err(preview_changed());
    }
    entry.migration_confirmed = true;
    Ok(())
}

/// 只读查询票据的 `rules_swap`（恢复提交前由桥层在写门内调用）。
///
/// 无效/过期票据返回 storage 错误，不修改票据/暂存状态。
pub fn ticket_rules_swap(ticket: &str, now_ms: i64) -> Result<bool, StorageError> {
    let _guard = lock_restore();
    let old_present = tickets().as_ref().is_some_and(|m| m.contains_key(ticket));
    if !old_present {
        return crate::restore_v5::ticket_rules_swap_v5_locked(ticket, now_ms);
    }
    let map = tickets();
    let Some(entry) = map.as_ref().and_then(|m| m.get(ticket)) else {
        return Err(confirmation_required("恢复票据不存在或已失效"));
    };
    if entry.expires_ms <= now_ms {
        return Err(confirmation_required("恢复票据已过期，请重新预检"));
    }
    Ok(entry.rules_swap)
}

/// 提交恢复。`staging_root` 必须与主库同文件系统（库 rename 原子）；
/// `photo_root` 为照片代根；`rules_root` 为规则目录（v3/v4 必填）；
/// `safety_dir` 保存旧库/旧照片/旧规则副本。
#[allow(clippy::too_many_arguments)]
pub fn commit_restore<F>(
    slot: &mut Option<Connection>,
    db_path: &Path,
    photo_root: &Path,
    rules_root: Option<&Path>,
    safety_dir: &Path,
    ticket: &str,
    now_ms: i64,
    reopen: F,
) -> RestoreAttempt
where
    F: Fn(&Path) -> Result<Connection, StorageError>,
{
    let _guard = lock_restore();
    if crate::restore_v5::has_v5_ticket(ticket) {
        return crate::restore_v5::commit_restore_default_locked(
            slot, db_path, photo_root, rules_root, safety_dir, ticket, now_ms, &reopen,
        );
    }
    commit_restore_inner(
        slot, db_path, photo_root, rules_root, safety_dir, ticket, now_ms, &reopen, None,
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
    let (target_fp, target_digest) = match slot.as_ref() {
        Some(conn) => (Some(target_fingerprint(conn)?), Some(target_digest(conn)?)),
        None if db_path.exists() => {
            let conn = Connection::open_with_flags(db_path, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
            (
                Some(target_fingerprint(&conn)?),
                Some(target_digest(&conn)?),
            )
        }
        None => (None, None),
    };
    let ticket = new_ticket_id("paired-ledger", &db_digest, now_ms);
    {
        let mut map = tickets();
        map.get_or_insert_with(HashMap::new).insert(
            ticket.clone(),
            TicketEntry {
                staging: staging.to_path_buf(),
                db_digest,
                target_fingerprint: target_fp,
                target_digest,
                expires_ms: now_ms + TICKET_TTL_MS,
                migration_required: false,
                source_schema_version: crate::migrate::SCHEMA_VERSION,
                logical_state_digest: String::new(),
                expected_deleted_ids: Vec::new(),
                preview_digest: String::new(),
                confirm_token: None,
                migration_confirmed: true,
                precreated_safety: None,
                epoch_reason: "rstar_restore",
                rules_swap: false,
                target_rules_fingerprint: None,
                manifest_version: backup_package::PACKAGE_VERSION_PLAIN,
                rule_override: None,
                rule_subscriptions: Vec::new(),
            },
        );
    }
    let attempt = commit_restore_inner(
        slot, db_path, photo_root, None, safety_dir, &ticket, now_ms, &reopen, None,
    );
    let restore = attempt.result?;
    Ok(LedgerRestoreOutcome {
        restore,
        missing_photo_keys,
    })
}

/// 配对恢复（已由 bridge 校验 token/target 后调用）：安全备份 → 候选迁移 → 换库。
#[allow(clippy::too_many_arguments)]
pub fn commit_ledger_restore_confirmed<F>(
    slot: &mut Option<Connection>,
    db_path: &Path,
    photo_root: &Path,
    safety_dir: &Path,
    staging: &Path,
    now_ms: i64,
    allow_missing: bool,
    expected: Option<&crate::migrate::MigrationExpectation>,
    reopen: F,
) -> Result<LedgerRestoreOutcome, StorageError>
where
    F: Fn(&Path) -> Result<Connection, StorageError>,
{
    let _guard = RESTORE_LOCK
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    let staged_db = staging.join("db.sqlite");
    if !staged_db.is_file() {
        return Err(StorageError::Invalid("配对恢复缺少暂存库 db.sqlite".into()));
    }
    backup::validate_snapshot(&staged_db)?;
    let missing_photo_keys = {
        let conn = Connection::open_with_flags(&staged_db, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
        let refs = crate::photo_sync::referenced_keys(&conn)?;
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
    let safety = if let Some(conn) = slot.as_ref() {
        backup::create_safety_copy(conn, safety_dir, now_ms)?
    } else if db_path.exists() {
        let conn = Connection::open_with_flags(db_path, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
        backup::create_safety_copy(&conn, safety_dir, now_ms)?
    } else {
        return Err(StorageError::Invalid("数据库未打开".into()));
    };
    if let Some(exp) = expected {
        remove_sidecars(&staged_db);
        let result = (|| -> Result<(), StorageError> {
            let conn = Connection::open(&staged_db)?;
            crate::apply_pragmas(&conn, false)?;
            crate::migrate::migrate_candidate_with_expected(&conn, exp)?;
            backup::validate_open_connection(&conn)?;
            Ok(())
        })();
        if result.is_err() {
            let _ = fs::remove_file(&safety);
            return Err(preview_changed());
        }
    } else {
        let conn = Connection::open(&staged_db)?;
        let version = crate::migrate::current_version(&conn)?;
        backup::validate_open_connection(&conn)?;
        drop(conn);
        if version != crate::migrate::SCHEMA_VERSION {
            let _ = fs::remove_file(&safety);
            return Err(preview_changed());
        }
    }
    let db_digest = file_digest(&staged_db)?;
    let (target_fp, target_digest) = match slot.as_ref() {
        Some(conn) => (Some(target_fingerprint(conn)?), Some(target_digest(conn)?)),
        None if db_path.exists() => {
            let conn = Connection::open_with_flags(db_path, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
            (
                Some(target_fingerprint(&conn)?),
                Some(target_digest(&conn)?),
            )
        }
        None => (None, None),
    };
    let ticket = new_ticket_id("paired-ledger", &db_digest, now_ms);
    {
        let mut map = tickets();
        map.get_or_insert_with(HashMap::new).insert(
            ticket.clone(),
            TicketEntry {
                staging: staging.to_path_buf(),
                db_digest,
                target_fingerprint: target_fp,
                target_digest,
                expires_ms: now_ms + TICKET_TTL_MS,
                migration_required: false,
                source_schema_version: crate::migrate::SCHEMA_VERSION,
                logical_state_digest: String::new(),
                expected_deleted_ids: Vec::new(),
                preview_digest: String::new(),
                confirm_token: None,
                migration_confirmed: true,
                precreated_safety: Some(safety),
                epoch_reason: "db_restore",
                rules_swap: false,
                target_rules_fingerprint: None,
                manifest_version: backup_package::PACKAGE_VERSION_PLAIN,
                rule_override: None,
                rule_subscriptions: Vec::new(),
            },
        );
    }
    let attempt = commit_restore_inner(
        slot, db_path, photo_root, None, safety_dir, &ticket, now_ms, &reopen, None,
    );
    let restore = attempt.result?;
    Ok(LedgerRestoreOutcome {
        restore,
        missing_photo_keys,
    })
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum FailPoint {
    Prepare,
    DbSwap,
    RulesSwap,
}

pub(crate) struct RulesPrepared {
    pub(crate) new_dir: PathBuf,
    pub(crate) rollback_dir: PathBuf,
    pub(crate) rollback_name: String,
    pub(crate) safety_copy: PathBuf,
    pub(crate) op_id: String,
    pub(crate) rules_root: PathBuf,
}

fn attempt_err(err: StorageError, rules_outcome: RulesRestoreOutcome) -> RestoreAttempt {
    RestoreAttempt {
        result: Err(err),
        rules_outcome,
    }
}

fn attempt_ok(outcome: RestoreOutcome, rules_outcome: RulesRestoreOutcome) -> RestoreAttempt {
    RestoreAttempt {
        result: Ok(outcome),
        rules_outcome,
    }
}

pub(crate) fn current_target_digests(
    slot: Option<&Connection>,
    db_path: &Path,
) -> Result<(Option<String>, Option<String>), StorageError> {
    match slot {
        Some(conn) => Ok((Some(target_fingerprint(conn)?), Some(target_digest(conn)?))),
        None if db_path.exists() => {
            let conn = Connection::open_with_flags(db_path, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
            Ok((
                Some(target_fingerprint(&conn)?),
                Some(target_digest(&conn)?),
            ))
        }
        None => Ok((None, None)),
    }
}

#[allow(clippy::too_many_arguments)]
fn commit_restore_inner<F>(
    slot: &mut Option<Connection>,
    db_path: &Path,
    photo_root: &Path,
    rules_root: Option<&Path>,
    safety_dir: &Path,
    ticket: &str,
    now_ms: i64,
    reopen: &F,
    crash_at: Option<FailPoint>,
) -> RestoreAttempt
where
    F: Fn(&Path) -> Result<Connection, StorageError>,
{
    let entry = {
        let mut map = tickets();
        let Some(entry_ref) = map.as_ref().and_then(|m| m.get(ticket)).cloned() else {
            return attempt_err(
                confirmation_required("恢复票据不存在或已失效"),
                RulesRestoreOutcome::NotApplicable,
            );
        };
        let outcome_now = if entry_ref.rules_swap {
            RulesRestoreOutcome::NotChanged
        } else {
            RulesRestoreOutcome::NotApplicable
        };
        if entry_ref.expires_ms <= now_ms {
            if let Some(m) = map.as_mut() {
                m.remove(ticket);
            }
            let _ = fs::remove_dir_all(&entry_ref.staging);
            return attempt_err(
                confirmation_required("恢复票据已过期，请重新预检"),
                outcome_now,
            );
        }
        let staged_db = entry_ref.staging.join("db.sqlite");
        if !staged_db.is_file()
            || file_digest(&staged_db).ok().as_deref() != Some(entry_ref.db_digest.as_str())
        {
            if let Some(m) = map.as_mut() {
                m.remove(ticket);
            }
            let _ = fs::remove_dir_all(&entry_ref.staging);
            return attempt_err(preview_changed(), outcome_now);
        }
        let (current_fp, current_digest) = match current_target_digests(slot.as_ref(), db_path) {
            Ok(v) => v,
            Err(e) => return attempt_err(e, outcome_now),
        };
        if current_fp != entry_ref.target_fingerprint || current_digest != entry_ref.target_digest {
            if let Some(m) = map.as_mut() {
                m.remove(ticket);
            }
            let _ = fs::remove_dir_all(&entry_ref.staging);
            return attempt_err(preview_changed(), outcome_now);
        }
        if entry_ref.migration_required && !entry_ref.migration_confirmed {
            return attempt_err(
                confirmation_required("恢复包含待迁移旧库，需先确认迁移预览"),
                outcome_now,
            );
        }
        if let Some(m) = map.as_mut() {
            m.remove(ticket);
        }
        entry_ref
    };

    let rules_swap = entry.rules_swap;
    let pre_outcome = if rules_swap {
        RulesRestoreOutcome::NotChanged
    } else {
        RulesRestoreOutcome::NotApplicable
    };
    macro_rules! try_pre {
        ($e:expr) => {
            match $e {
                Ok(v) => v,
                Err(e) => return attempt_err(e.into(), pre_outcome),
            }
        };
    }

    let live_rules_root: Option<&Path> = if rules_swap {
        let Some(root) = rules_root else {
            let _ = fs::remove_dir_all(&entry.staging);
            return attempt_err(
                StorageError::Invalid("rules_root_required: rules_swap=1 需要 rules_root".into()),
                RulesRestoreOutcome::NotChanged,
            );
        };
        let current = match rules_target_fingerprint(root) {
            Ok(fp) => fp,
            Err(e) => {
                let _ = fs::remove_dir_all(&entry.staging);
                return attempt_err(e, RulesRestoreOutcome::NotChanged);
            }
        };
        if entry.target_rules_fingerprint.as_deref() != Some(current.as_str()) {
            let _ = fs::remove_dir_all(&entry.staging);
            return attempt_err(
                rules_err(
                    "rules_target_changed",
                    "预检后目标规则已变化，请重新预检并确认",
                ),
                RulesRestoreOutcome::NotChanged,
            );
        }
        Some(root)
    } else {
        None
    };

    let staged_db = entry.staging.join("db.sqlite");
    try_pre!(backup::validate_snapshot(&staged_db));
    // 本机排除键快照：恢复只认本机值，旧包/外来包里的凭据与隐私开关不生效。
    // slot 缺失但主库文件仍在（重新打开前的恢复）时只读打开主库捕获，避免清空。
    let local_credentials = match slot.as_ref() {
        Some(conn) => try_pre!(backup::capture_excluded_configs(conn)),
        None if db_path.is_file() => {
            let conn = match Connection::open_with_flags(db_path, OpenFlags::SQLITE_OPEN_READ_ONLY)
            {
                Ok(c) => c,
                Err(e) => return attempt_err(e.into(), pre_outcome),
            };
            match backup::capture_excluded_configs(&conn) {
                Ok(v) => v,
                Err(e) => return attempt_err(e, pre_outcome),
            }
        }
        None => Vec::new(),
    };

    let db_dir = try_pre!(db_path
        .parent()
        .ok_or_else(|| StorageError::Invalid("主库路径缺少父目录".into())));
    let op_id = short(ticket);
    let rollback = db_dir.join(format!(".ledger.db.rollback-{op_id}"));
    let new_gen_name = format!("gen-{}-{}", now_ms, op_id);
    try_pre!(fs::create_dir_all(photo_root));
    let new_gen = photo_root.join(&new_gen_name);
    if new_gen.exists() {
        let _ = fs::remove_dir_all(&entry.staging);
        return attempt_err(
            StorageError::Invalid("照片代目录已存在".into()),
            pre_outcome,
        );
    }
    let old_gen = try_pre!(read_current(photo_root));

    // 1) 安全副本（库 + 旧照片代），失败即停，不交换。
    let safety_copy = if let Some(p) = entry.precreated_safety.clone() {
        Some(p)
    } else if db_path.exists() {
        let copy = match slot.as_ref() {
            Some(conn) => match backup::create_safety_copy(conn, safety_dir, now_ms) {
                Ok(p) => p,
                Err(e) => {
                    let _ = fs::remove_dir_all(&entry.staging);
                    return attempt_err(e, pre_outcome);
                }
            },
            None => {
                let r = (|| -> Result<PathBuf, StorageError> {
                    let conn =
                        Connection::open_with_flags(db_path, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
                    let p = backup::create_safety_copy(&conn, safety_dir, now_ms)?;
                    drop(conn);
                    Ok(p)
                })();
                match r {
                    Ok(p) => p,
                    Err(e) => {
                        let _ = fs::remove_dir_all(&entry.staging);
                        return attempt_err(e, pre_outcome);
                    }
                }
            }
        };
        try_pre!(backup::validate_snapshot(&copy));
        Some(copy)
    } else {
        None
    };
    if entry.migration_required {
        let expected = if entry.source_schema_version == 12 {
            crate::migrate::MigrationExpectation::new_v12_to_v13(
                entry.db_digest.clone(),
                entry.logical_state_digest.clone(),
            )
        } else {
            crate::migrate::MigrationExpectation::new(
                entry.source_schema_version,
                entry.db_digest.clone(),
                entry.logical_state_digest.clone(),
                entry.expected_deleted_ids.clone(),
            )
        };
        remove_sidecars(&staged_db);
        let result = (|| -> Result<(), StorageError> {
            let conn = Connection::open(&staged_db)?;
            crate::apply_pragmas(&conn, false)?;
            crate::migrate::migrate_candidate_with_expected(&conn, &expected)?;
            backup::validate_open_connection(&conn)?;
            Ok(())
        })();
        if let Err(e) = result {
            if let Some(p) = safety_copy.as_ref() {
                let _ = fs::remove_file(p);
            }
            let _ = fs::remove_dir_all(&entry.staging);
            return attempt_err(e, pre_outcome);
        }
    }
    // 本机排除键在不可逆换库前写入候选库：此后任意崩溃点，落盘的库都已是本机值，
    // 不会残留包内凭据/隐私开关或因尚未写回而丢失本机现值。
    let local_applied = (|| -> Result<(), StorageError> {
        let conn = Connection::open(&staged_db)?;
        backup::restore_excluded_configs(&conn, &local_credentials)
    })();
    if let Err(e) = local_applied {
        if let Some(p) = safety_copy.as_ref() {
            let _ = fs::remove_file(p);
        }
        let _ = fs::remove_dir_all(&entry.staging);
        return attempt_err(e, pre_outcome);
    }
    let mut safety_photos = None;
    if let Some(old) = old_gen.as_deref() {
        let dst = safety_dir.join(format!("rstar-before-restore-{now_ms}-photos"));
        if dst.exists() {
            let _ = fs::remove_dir_all(&entry.staging);
            return attempt_err(
                StorageError::Invalid("照片安全副本目录已存在".into()),
                pre_outcome,
            );
        }
        if let Err(e) = copy_dir(&photo_root.join(old), &dst) {
            let _ = fs::remove_dir_all(&entry.staging);
            return attempt_err(e, pre_outcome);
        }
        safety_photos = Some(dst);
    }

    // 2) 照片先进新代（不可见），写持久日志（PREPARED）。
    let staged_photos = entry.staging.join("photos");
    if let Err(e) = if staged_photos.is_dir() {
        // staging/photos 里是按逻辑键排好的内容；代目录下再套一层 photos/，
        // 与 `current_photos`/Flutter 的 `<gen>/photos/<key>` 口径一致。
        fs::create_dir_all(&new_gen)
            .and_then(|_| fs::rename(&staged_photos, new_gen.join("photos")))
    } else {
        fs::create_dir_all(&new_gen)
    } {
        let _ = fs::remove_dir_all(&new_gen);
        let _ = fs::remove_dir_all(&entry.staging);
        return attempt_err(e.into(), pre_outcome);
    }

    // 2b) v3/v4：准备 live 外规则材料（新暂存 + 总是 rollback meta/副本 + 安全副本）。
    let prepared_rules: Option<RulesPrepared> = if rules_swap {
        let Some(root) = live_rules_root else {
            let _ = fs::remove_dir_all(&new_gen);
            let _ = fs::remove_dir_all(&entry.staging);
            return attempt_err(
                StorageError::Invalid("rules_root_required: rules_swap=1 需要 rules_root".into()),
                pre_outcome,
            );
        };
        match prepare_rules_restore(
            root,
            &entry.staging.join("rules"),
            entry.rule_override.as_ref(),
            &entry.rule_subscriptions,
            &op_id,
            now_ms,
            safety_dir,
        ) {
            Ok(p) => Some(p),
            Err(e) => {
                let _ = fs::remove_dir_all(&new_gen);
                let _ = fs::remove_dir_all(&entry.staging);
                return attempt_err(e, pre_outcome);
            }
        }
    } else {
        None
    };

    let journal_path = db_dir.join(JOURNAL_FILE);
    let mut journal = Journal::swap(
        op_id.clone(),
        rollback
            .file_name()
            .map(|n| n.to_string_lossy().to_string())
            .unwrap_or_default(),
        Some(new_gen_name.clone()),
        old_gen.clone(),
        safety_copy
            .as_ref()
            .and_then(|p| p.file_name())
            .map(|n| n.to_string_lossy().to_string()),
        rules_swap,
        prepared_rules.as_ref().map(|p| p.rollback_name.clone()),
    );
    if let Err(e) = journal.write(&journal_path) {
        let _ = fs::remove_dir_all(&new_gen);
        let _ = fs::remove_dir_all(&entry.staging);
        if let Some(p) = prepared_rules.as_ref() {
            cleanup_rules_prepared_dirs(p);
        }
        return attempt_err(e, pre_outcome);
    }
    if crash_at == Some(FailPoint::Prepare) {
        return attempt_err(
            StorageError::Invalid("TEST_CRASH_AFTER_PREPARE".into()),
            pre_outcome,
        );
    }

    // 迁移/确认/安全副本/候选校验均通过后、实际换库前写同步 epoch。
    if let Err(e) = crate::photo_sync::bump_db_epoch(db_path, entry.epoch_reason, now_ms) {
        cleanup_prepared(photo_root, &new_gen, &journal_path, &entry.staging, true);
        if let Some(p) = prepared_rules.as_ref() {
            cleanup_rules_prepared_dirs(p);
        }
        return attempt_err(e, pre_outcome);
    }
    // 3) 交换库并重开复验；rollback 保留到照片切换/复验之后。
    if slot.is_some() {
        *slot = None;
    }
    remove_sidecars(db_path);
    let had_old_db = db_path.exists();
    if had_old_db {
        if let Err(e) = fs::rename(db_path, &rollback) {
            cleanup_prepared(photo_root, &new_gen, &journal_path, &entry.staging, true);
            if let Some(p) = prepared_rules.as_ref() {
                cleanup_rules_prepared_dirs(p);
            }
            restore_connection(slot, db_path, reopen);
            return attempt_err(
                StorageError::Invalid(format!("准备替换主库失败: {e}")),
                pre_outcome,
            );
        }
    }
    if let Err(e) = fs::rename(&staged_db, db_path) {
        if had_old_db {
            let _ = fs::rename(&rollback, db_path);
        }
        cleanup_prepared(photo_root, &new_gen, &journal_path, &entry.staging, true);
        if let Some(p) = prepared_rules.as_ref() {
            cleanup_rules_prepared_dirs(p);
        }
        restore_connection(slot, db_path, reopen);
        return attempt_err(
            StorageError::Invalid(format!("安装候选库失败: {e}")),
            pre_outcome,
        );
    }
    match reopen(db_path).and_then(|conn| {
        backup::validate_open_connection(&conn)?;
        let _: i64 = conn.query_row("SELECT COUNT(*) FROM books", [], |r| r.get(0))?;
        Ok(conn)
    }) {
        Ok(conn) => {
            // 换库前已把本机排除键写进候选库；重开后幂等复核，失败回滚。
            if let Err(e) = backup::restore_excluded_configs(&conn, &local_credentials) {
                let _ = fs::remove_file(db_path);
                if had_old_db {
                    let _ = fs::rename(&rollback, db_path);
                }
                cleanup_prepared(photo_root, &new_gen, &journal_path, &entry.staging, true);
                if let Some(p) = prepared_rules.as_ref() {
                    cleanup_rules_prepared_dirs(p);
                }
                restore_connection(slot, db_path, reopen);
                return attempt_err(
                    StorageError::Invalid(format!("恢复后写回本机会话失败，已回滚: {e}")),
                    pre_outcome,
                );
            }
            *slot = Some(conn)
        }
        Err(e) => {
            let _ = fs::remove_file(db_path);
            if had_old_db {
                let _ = fs::rename(&rollback, db_path);
            }
            cleanup_prepared(photo_root, &new_gen, &journal_path, &entry.staging, true);
            if let Some(p) = prepared_rules.as_ref() {
                cleanup_rules_prepared_dirs(p);
            }
            restore_connection(slot, db_path, reopen);
            return attempt_err(
                StorageError::Invalid(format!("恢复后校验失败，已回滚: {e}")),
                pre_outcome,
            );
        }
    }
    journal.phase = Phase::DbSwapped;
    if let Err(e) = journal.write(&journal_path) {
        let cause = rollback_swapped(
            slot,
            db_path,
            photo_root,
            &rollback,
            &new_gen,
            old_gen.as_deref(),
            &journal_path,
            &entry.staging,
            reopen,
            format!("写恢复日志失败: {e}"),
        );
        if let Some(p) = prepared_rules.as_ref() {
            cleanup_rules_prepared_dirs(p);
        }
        return attempt_err(cause, pre_outcome);
    }
    if crash_at == Some(FailPoint::DbSwap) {
        return attempt_err(
            StorageError::Invalid("TEST_CRASH_AFTER_DB_SWAP".into()),
            pre_outcome,
        );
    }

    // 4) 切换照片代（唯一可见性开关）。
    if let Err(e) = write_current(photo_root, &new_gen_name) {
        let cause = rollback_swapped(
            slot,
            db_path,
            photo_root,
            &rollback,
            &new_gen,
            old_gen.as_deref(),
            &journal_path,
            &entry.staging,
            reopen,
            format!("切换照片代失败: {e}"),
        );
        if let Some(p) = prepared_rules.as_ref() {
            cleanup_rules_prepared_dirs(p);
        }
        return attempt_err(cause, pre_outcome);
    }

    // 5) v3/v4：修改 live 规则前推进 journal `rules_phase=installing_new` 并 fsync。
    if let Some(prep) = prepared_rules.as_ref() {
        journal.rules_phase = RulesPhase::InstallingNew;
        if let Err(e) = journal.write(&journal_path) {
            let cause = rollback_swapped(
                slot,
                db_path,
                photo_root,
                &rollback,
                &new_gen,
                old_gen.as_deref(),
                &journal_path,
                &entry.staging,
                reopen,
                format!("写规则安装阶段日志失败: {e}"),
            );
            cleanup_rules_prepared_dirs(prep);
            return attempt_err(cause, pre_outcome);
        }
        // 6) 安装新规则（live）；失败进入整组回滚。
        if let Err(e) = install_new_rules(
            &prep.rules_root,
            &prep.new_dir,
            entry.rule_override.as_ref(),
            &entry.rule_subscriptions,
            &prep.op_id,
        ) {
            let (cause, outcome) = rollback_after_rules_touched(
                slot,
                db_path,
                photo_root,
                &rollback,
                &new_gen,
                old_gen.as_deref(),
                &journal_path,
                &entry.staging,
                reopen,
                prep,
                e.to_string(),
                now_ms,
            );
            return attempt_err(cause, outcome);
        }
        if crash_at == Some(FailPoint::RulesSwap) {
            return attempt_err(
                StorageError::Invalid("TEST_CRASH_AFTER_RULES_SWAP".into()),
                RulesRestoreOutcome::RollbackIncomplete,
            );
        }
    }

    // 7) 写 COMMITTED；v3/v4 同一日志写落 `rules_phase=committed`。
    journal.phase = Phase::Committed;
    if rules_swap {
        journal.rules_phase = RulesPhase::Committed;
    }
    if let Err(e) = journal.write(&journal_path) {
        if let Some(prep) = prepared_rules.as_ref() {
            let (cause, outcome) = rollback_after_rules_touched(
                slot,
                db_path,
                photo_root,
                &rollback,
                &new_gen,
                old_gen.as_deref(),
                &journal_path,
                &entry.staging,
                reopen,
                prep,
                format!("写提交标记失败: {e}"),
                now_ms,
            );
            return attempt_err(cause, outcome);
        }
        let cause = rollback_swapped(
            slot,
            db_path,
            photo_root,
            &rollback,
            &new_gen,
            old_gen.as_deref(),
            &journal_path,
            &entry.staging,
            reopen,
            format!("写提交标记失败: {e}"),
        );
        return attempt_err(cause, pre_outcome);
    }

    if let Some(prep) = prepared_rules.as_ref() {
        // 清除待救援标记（若存在）；失败按 RollbackIncomplete 严重错误处理。
        if let Err(e) = clear_rollback_incomplete_marker(&prep.rules_root) {
            return attempt_err(
                StorageError::Invalid(format!(
                    "回滚不完整，请使用安全副本救援并停止写入: 清除待救援标记失败: {e}"
                )),
                RulesRestoreOutcome::RollbackIncomplete,
            );
        }
    }

    // 8) 清理：旧代、rollback、日志、暂存、规则暂存/回滚目录。
    if let Some(old) = old_gen.as_deref() {
        if old != new_gen_name {
            let _ = fs::remove_dir_all(photo_root.join(old));
        }
    }
    let _ = fs::remove_file(&rollback);
    remove_sidecars(&rollback);
    let _ = fs::remove_file(&journal_path);
    let _ = fs::remove_dir_all(&entry.staging);
    if let Some(prep) = prepared_rules.as_ref() {
        cleanup_rules_prepared_dirs(prep);
    }

    let rules_outcome = if rules_swap {
        RulesRestoreOutcome::Committed
    } else {
        RulesRestoreOutcome::NotApplicable
    };
    attempt_ok(
        RestoreOutcome {
            safety_copy,
            safety_photos,
            photos_generation: Some(new_gen_name),
            replaced: had_old_db,
            rules_safety_copy: prepared_rules.map(|p| p.safety_copy),
            format_version: entry.manifest_version,
            rules_in_backup: rules_swap,
            rule_override_present: entry.rule_override.is_some(),
            rule_subscription_count: entry.rule_subscriptions.len(),
        },
        rules_outcome,
    )
}

#[allow(clippy::too_many_arguments)]
fn rollback_swapped_preserve<F>(
    slot: &mut Option<Connection>,
    db_path: &Path,
    photo_root: &Path,
    rollback: &Path,
    new_gen: &Path,
    old_gen: Option<&str>,
    journal: &Path,
    staging: &Path,
    reopen: &F,
    preserve_journal: bool,
) -> bool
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
    if db_path.is_file() {
        match reopen(db_path) {
            Ok(conn) => match backup::validate_open_connection(&conn) {
                Ok(()) => *slot = Some(conn),
                Err(_) => complete = false,
            },
            Err(_) => complete = false,
        }
    }
    if !preserve_journal && complete {
        let _ = fs::remove_file(journal);
        let _ = fs::remove_dir_all(staging);
    }
    complete
}

#[allow(clippy::too_many_arguments)]
pub(crate) fn rollback_swapped<F>(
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
    let complete = rollback_swapped_preserve(
        slot, db_path, photo_root, rollback, new_gen, old_gen, journal, staging, reopen, false,
    );
    if complete {
        StorageError::Invalid(format!("{cause}；已整组回滚到恢复前状态"))
    } else {
        StorageError::Invalid(format!("{cause}；回滚不完整，请使用安全副本救援并停止写入"))
    }
}

#[allow(clippy::too_many_arguments)]
pub(crate) fn rollback_after_rules_touched<F>(
    slot: &mut Option<Connection>,
    db_path: &Path,
    photo_root: &Path,
    rollback: &Path,
    new_gen: &Path,
    old_gen: Option<&str>,
    journal_path: &Path,
    staging: &Path,
    reopen: &F,
    prep: &RulesPrepared,
    cause: String,
    now_ms: i64,
) -> (StorageError, RulesRestoreOutcome)
where
    F: Fn(&Path) -> Result<Connection, StorageError>,
{
    let rules_result =
        restore_rules_from_rollback(&prep.rules_root, &prep.rollback_name, &prep.op_id, now_ms);
    let (rules_outcome, preserve) = match rules_result {
        Ok(()) => (RulesRestoreOutcome::RolledBack, false),
        Err(_e) => {
            let _ = write_rollback_incomplete_marker(&prep.rules_root, &prep.op_id, now_ms);
            (RulesRestoreOutcome::RollbackIncomplete, true)
        }
    };
    let db_complete = rollback_swapped_preserve(
        slot,
        db_path,
        photo_root,
        rollback,
        new_gen,
        old_gen,
        journal_path,
        staging,
        reopen,
        preserve,
    );
    if preserve {
        return (
            StorageError::Invalid(format!("{cause}；回滚不完整，请使用安全副本救援并停止写入")),
            RulesRestoreOutcome::RollbackIncomplete,
        );
    }
    if db_complete {
        cleanup_rules_prepared_dirs(prep);
        (
            StorageError::Invalid(format!("{cause}；已整组回滚到恢复前状态")),
            rules_outcome,
        )
    } else {
        let _ = write_rollback_incomplete_marker(&prep.rules_root, &prep.op_id, now_ms);
        (
            StorageError::Invalid(format!("{cause}；回滚不完整，请使用安全副本救援并停止写入")),
            RulesRestoreOutcome::RollbackIncomplete,
        )
    }
}

// ---------- 规则恢复辅助 ----------

pub(crate) fn rules_err(code: &str, msg: impl AsRef<str>) -> StorageError {
    StorageError::Invalid(format!("{code}: {}", msg.as_ref()))
}

fn bytes_sha(bytes: &[u8]) -> (u64, String) {
    let mut h = Sha256::new();
    h.update(bytes);
    (bytes.len() as u64, format!("{:x}", h.finalize()))
}

enum FileSlot {
    Missing,
    Regular(Vec<u8>),
    Symlink,
    Other,
}

fn classify_regular_file(path: &Path, limit: u64, code: &str) -> Result<FileSlot, StorageError> {
    let meta = match fs::symlink_metadata(path) {
        Ok(m) => m,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(FileSlot::Missing),
        Err(e) => return Err(e.into()),
    };
    if meta.file_type().is_symlink() {
        return Ok(FileSlot::Symlink);
    }
    if !meta.is_file() {
        return Ok(FileSlot::Other);
    }
    if meta.len() > limit {
        return Err(rules_err(code, "文件大小超限"));
    }
    let mut f = File::open(path)?;
    let before = f.metadata()?;
    if !before.is_file() {
        return Err(rules_err(code, "文件类型变化"));
    }
    let mut bytes = Vec::new();
    std::io::Read::by_ref(&mut f)
        .take(limit.saturating_add(1))
        .read_to_end(&mut bytes)?;
    if bytes.len() as u64 > limit {
        return Err(rules_err(code, "文件大小超限"));
    }
    if before.len() != meta.len() || before.len() != bytes.len() as u64 {
        return Err(rules_err(code, "文件在读取中被修改"));
    }
    let after = fs::symlink_metadata(path)?;
    if after.file_type().is_symlink() || !after.is_file() || after.len() != bytes.len() as u64 {
        return Err(rules_err(code, "文件在读取中被修改"));
    }
    Ok(FileSlot::Regular(bytes))
}

fn encode_slot(h: &mut Sha256, slot: &FileSlot) {
    match slot {
        FileSlot::Missing => h.update(b"0"),
        FileSlot::Regular(bytes) => {
            h.update(b"1");
            h.update((bytes.len() as u64).to_le_bytes());
            let (_, sha) = bytes_sha(bytes);
            h.update(sha.as_bytes());
        }
        FileSlot::Symlink => h.update(b"2"),
        FileSlot::Other => h.update(b"3"),
    }
}

pub(crate) fn rules_target_fingerprint(rules_root: &Path) -> Result<String, StorageError> {
    let mut h = Sha256::new();
    h.update(b"rstar-rules-target-fingerprint-v1");
    match fs::symlink_metadata(rules_root) {
        Ok(m) if m.file_type().is_symlink() => {
            h.update(b"root-symlink");
            return Ok(format!("{:x}", h.finalize()));
        }
        Ok(m) if !m.is_dir() => {
            h.update(b"root-other");
            return Ok(format!("{:x}", h.finalize()));
        }
        Ok(_) => h.update(b"root-dir"),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            h.update(b"root-missing");
            return Ok(format!("{:x}", h.finalize()));
        }
        Err(e) => return Err(e.into()),
    }
    let override_slot = classify_regular_file(
        &rules_root.join("auto_overrides.ini"),
        backup_package::MAX_RULE_OVERRIDE_BYTES,
        "rules_backup_too_large",
    )?;
    h.update(b"override");
    encode_slot(&mut h, &override_slot);
    let subs_dir = rules_root.join("subscriptions");
    match fs::symlink_metadata(&subs_dir) {
        Ok(m) if m.file_type().is_symlink() => h.update(b"subs-symlink"),
        Ok(m) if !m.is_dir() => h.update(b"subs-other"),
        Ok(_) => {
            h.update(b"subs-dir");
            let mut names = Vec::new();
            for entry in fs::read_dir(&subs_dir)? {
                let entry = entry?;
                let name = entry.file_name();
                if let Some(s) = name.to_str() {
                    if backup_package::is_valid_subscription_file_name(s) {
                        names.push(s.to_string());
                    }
                }
            }
            names.sort();
            h.update((names.len() as u64).to_le_bytes());
            for name in names {
                let slot = classify_regular_file(
                    &subs_dir.join(&name),
                    backup_package::MAX_RULE_SUB_BYTES,
                    "rules_backup_too_large",
                )?;
                let nb = name.as_bytes();
                h.update((nb.len() as u64).to_le_bytes());
                h.update(nb);
                encode_slot(&mut h, &slot);
            }
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => h.update(b"subs-missing"),
        Err(e) => return Err(e.into()),
    }
    Ok(format!("{:x}", h.finalize()))
}

fn write_new_file_synced(path: &Path, bytes: &[u8], what: &str) -> Result<(), StorageError> {
    match fs::symlink_metadata(path) {
        Ok(_) => {
            return Err(rules_err(
                "rules_backup_entry_invalid",
                format!("{what}目标已存在或不是普通文件"),
            ))
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(e) => return Err(e.into()),
    }
    let mut f = fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(path)?;
    f.write_all(bytes)?;
    f.flush()?;
    f.sync_all()?;
    Ok(())
}

fn verify_written_file(path: &Path, expected: &[u8], what: &str) -> Result<(), StorageError> {
    let got = fs::read(path)?;
    if got != expected {
        return Err(rules_err(
            "rules_backup_corrupt",
            format!("{what}读回校验失败"),
        ));
    }
    Ok(())
}

fn write_file_atomic(dir: &Path, file_name: &str, bytes: &[u8]) -> Result<(), StorageError> {
    let target = dir.join(file_name);
    if fs::symlink_metadata(&target).is_ok() {
        return Err(rules_err("rules_backup_entry_invalid", "目标路径已存在"));
    }
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let tmp = dir.join(format!(".rstar-rule-tmp-{}-{nanos}", std::process::id()));
    let result = (|| -> Result<(), StorageError> {
        let mut f = fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&tmp)?;
        f.write_all(bytes)?;
        f.flush()?;
        f.sync_all()?;
        Ok(())
    })();
    if let Err(e) = result {
        let _ = fs::remove_file(&tmp);
        return Err(e);
    }
    if let Err(e) = fs::rename(&tmp, &target) {
        let _ = fs::remove_file(&tmp);
        return Err(e.into());
    }
    sync_dir(dir);
    Ok(())
}

pub(crate) fn sync_dir(path: &Path) {
    if let Ok(f) = File::open(path) {
        let _ = f.sync_all();
    }
}

fn cleanup_dir_if_real(path: &Path) -> bool {
    match fs::symlink_metadata(path) {
        Ok(m) if !m.file_type().is_symlink() && m.is_dir() => fs::remove_dir_all(path).is_ok(),
        _ => false,
    }
}

pub(crate) fn cleanup_rules_prepared_dirs(prep: &RulesPrepared) {
    let _ = cleanup_dir_if_real(&prep.new_dir);
    let _ = cleanup_dir_if_real(&prep.rollback_dir);
}

fn escape_json_str(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for c in s.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            c if c.is_control() => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out
}

fn rollback_meta_json(
    op_id: &str,
    created_ms: i64,
    old_override: Option<&[u8]>,
    old_subs: &[(String, Vec<u8>)],
) -> String {
    let mut s = String::new();
    s.push_str("{\"schema\":1");
    s.push_str(&format!(",\"opid\":\"{}\"", escape_json_str(op_id)));
    s.push_str(&format!(",\"created_ms\":{created_ms}"));
    match old_override {
        Some(bytes) => {
            let (size, sha) = bytes_sha(bytes);
            s.push_str(",\"old_override_present\":true");
            s.push_str(&format!(",\"old_override_size\":{size}"));
            s.push_str(&format!(",\"old_override_sha256\":\"{sha}\""));
        }
        None => s.push_str(",\"old_override_present\":false"),
    }
    let mut sorted: Vec<&(String, Vec<u8>)> = old_subs.iter().collect();
    sorted.sort_by(|a, b| a.0.cmp(&b.0));
    s.push_str(",\"old_subscription_ids\":[");
    for (i, (name, _)) in sorted.iter().enumerate() {
        if i > 0 {
            s.push(',');
        }
        let id = name.strip_suffix(".json").unwrap_or(name);
        s.push_str(&format!("\"{}\"", escape_json_str(id)));
    }
    s.push_str("],\"old_subscription_files\":[");
    for (i, (name, bytes)) in sorted.iter().enumerate() {
        if i > 0 {
            s.push(',');
        }
        let (size, sha) = bytes_sha(bytes);
        s.push_str(&format!(
            "{{\"name\":\"{}\",\"size\":{size},\"sha256\":\"{sha}\"}}",
            escape_json_str(name)
        ));
    }
    s.push_str("]}");
    s
}

struct RollbackMeta {
    opid: String,
    old_override: Option<(u64, String)>,
    old_subscription_files: Vec<(String, u64, String)>,
}

fn meta_err(msg: &str) -> StorageError {
    rules_err("rules_backup_corrupt", format!("回滚元数据非法：{msg}"))
}

fn validate_meta_hash(sha: &str) -> Result<(), StorageError> {
    if sha.len() != 64
        || !sha
            .bytes()
            .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
    {
        return Err(meta_err("哈希格式非法"));
    }
    Ok(())
}

fn parse_rollback_meta(text: &str) -> Result<RollbackMeta, StorageError> {
    let Some(crate::legacy_v12::Json::Obj(fields)) = crate::legacy_v12::parse_json(text) else {
        return Err(meta_err("不是 JSON 对象"));
    };
    let mut map: HashMap<&str, &crate::legacy_v12::Json> = HashMap::new();
    for (k, v) in &fields {
        if map.insert(k.as_str(), v).is_some() {
            return Err(meta_err("键重复"));
        }
    }
    for k in map.keys() {
        if !matches!(
            *k,
            "schema"
                | "opid"
                | "created_ms"
                | "old_override_present"
                | "old_override_size"
                | "old_override_sha256"
                | "old_subscription_ids"
                | "old_subscription_files"
        ) {
            return Err(meta_err("未知键"));
        }
    }
    match map.get("schema") {
        Some(crate::legacy_v12::Json::Int(1)) => {}
        _ => return Err(meta_err("schema 非法")),
    }
    let opid = match map.get("opid") {
        Some(crate::legacy_v12::Json::Str(s))
            if !s.is_empty()
                && s.len() <= 128
                && s.bytes()
                    .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-')) =>
        {
            s.clone()
        }
        _ => return Err(meta_err("opid 非法")),
    };
    match map.get("created_ms") {
        Some(crate::legacy_v12::Json::Int(_)) => {}
        _ => return Err(meta_err("created_ms 非法")),
    }
    let present = match map.get("old_override_present") {
        Some(crate::legacy_v12::Json::Bool(b)) => *b,
        _ => return Err(meta_err("old_override_present 非法")),
    };
    let old_override = if present {
        let size = match map.get("old_override_size") {
            Some(crate::legacy_v12::Json::Int(n)) if *n >= 0 => *n as u64,
            _ => return Err(meta_err("old_override_size 非法")),
        };
        if size > backup_package::MAX_RULE_OVERRIDE_BYTES {
            return Err(meta_err("覆盖大小超限"));
        }
        let sha = match map.get("old_override_sha256") {
            Some(crate::legacy_v12::Json::Str(s)) => s.clone(),
            _ => return Err(meta_err("old_override_sha256 非法")),
        };
        validate_meta_hash(&sha)?;
        Some((size, sha))
    } else {
        if map.contains_key("old_override_size") || map.contains_key("old_override_sha256") {
            return Err(meta_err("present=false 不应有大小/哈希"));
        }
        None
    };
    let ids: Vec<String> = match map.get("old_subscription_ids") {
        Some(crate::legacy_v12::Json::Arr(items)) => {
            let mut out = Vec::new();
            for item in items {
                let crate::legacy_v12::Json::Str(s) = item else {
                    return Err(meta_err("订阅 id 非法"));
                };
                if s.len() != 64
                    || !s
                        .bytes()
                        .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
                {
                    return Err(meta_err("订阅 id 非法"));
                }
                out.push(s.clone());
            }
            out
        }
        _ => return Err(meta_err("old_subscription_ids 非法")),
    };
    if ids.windows(2).any(|w| w[0] >= w[1]) {
        return Err(meta_err("订阅 id 未排序或重复"));
    }
    let files: Vec<(String, u64, String)> = match map.get("old_subscription_files") {
        Some(crate::legacy_v12::Json::Arr(items)) => {
            let mut out = Vec::new();
            for item in items {
                let crate::legacy_v12::Json::Obj(ff) = item else {
                    return Err(meta_err("订阅文件项非法"));
                };
                let mut fm: HashMap<&str, &crate::legacy_v12::Json> = HashMap::new();
                for (k, v) in ff {
                    if fm.insert(k.as_str(), v).is_some() {
                        return Err(meta_err("订阅文件键重复"));
                    }
                }
                if fm.len() != 3 {
                    return Err(meta_err("订阅文件字段非法"));
                }
                let name = match fm.get("name") {
                    Some(crate::legacy_v12::Json::Str(s)) => s.clone(),
                    _ => return Err(meta_err("订阅文件 name 非法")),
                };
                if !backup_package::is_valid_subscription_file_name(&name) {
                    return Err(meta_err("订阅文件名非法"));
                }
                let size = match fm.get("size") {
                    Some(crate::legacy_v12::Json::Int(n)) if *n >= 0 => *n as u64,
                    _ => return Err(meta_err("订阅文件 size 非法")),
                };
                if size > backup_package::MAX_RULE_SUB_BYTES {
                    return Err(meta_err("订阅大小超限"));
                }
                let sha = match fm.get("sha256") {
                    Some(crate::legacy_v12::Json::Str(s)) => s.clone(),
                    _ => return Err(meta_err("订阅文件 sha256 非法")),
                };
                validate_meta_hash(&sha)?;
                out.push((name, size, sha));
            }
            out
        }
        _ => return Err(meta_err("old_subscription_files 非法")),
    };
    if files.len() != ids.len() {
        return Err(meta_err("ids 与 files 数量不一致"));
    }
    for (id, (name, _, _)) in ids.iter().zip(files.iter()) {
        if name != &format!("{id}.json") {
            return Err(meta_err("ids 与 files 不对应"));
        }
    }
    let total = old_override
        .as_ref()
        .map(|(s, _)| *s)
        .unwrap_or(0)
        .checked_add(files.iter().map(|f| f.1).sum::<u64>());
    if total.is_none_or(|t| t > backup_package::MAX_RULES_TOTAL_BYTES) {
        return Err(meta_err("规则总体积超限"));
    }
    Ok(RollbackMeta {
        opid,
        old_override,
        old_subscription_files: files,
    })
}

fn validate_restore_rollback_name(name: &str) -> bool {
    let Some(rest) = name.strip_prefix(RESTORE_ROLLBACK_PREFIX) else {
        return false;
    };
    !rest.is_empty()
        && rest.len() <= 128
        && !name.contains('/')
        && !name.contains('\\')
        && !name.contains("..")
        && rest
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
}

/// rules_only 日志 op_id 限定为字母数字与 `-`/`_`（覆盖 `short(ticket)`
/// 的 `v5`+hex 形态），从字符集上排除路径分隔符与 `.`，供恢复清理前二次校验。
fn valid_restore_op_id(op_id: &str) -> bool {
    !op_id.is_empty()
        && op_id.len() <= 16
        && op_id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
}

fn delete_managed_live(rules_root: &Path) -> Result<(), StorageError> {
    let override_path = rules_root.join("auto_overrides.ini");
    match fs::symlink_metadata(&override_path) {
        Ok(m) => {
            if m.is_dir() && !m.file_type().is_symlink() {
                return Err(StorageError::Invalid("受管覆盖路径是目录".into()));
            }
            fs::remove_file(&override_path)?;
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(e) => return Err(e.into()),
    }
    let subs_dir = rules_root.join("subscriptions");
    match fs::symlink_metadata(&subs_dir) {
        Ok(m) => {
            if m.file_type().is_symlink() || !m.is_dir() {
                return Err(StorageError::Invalid("subscriptions 不是真实目录".into()));
            }
            let entries: Vec<_> = fs::read_dir(&subs_dir)?.collect::<Result<Vec<_>, _>>()?;
            for entry in entries {
                let name_os = entry.file_name();
                let Some(name) = name_os.to_str() else {
                    continue;
                };
                if !backup_package::is_valid_subscription_file_name(name) {
                    continue;
                }
                let path = entry.path();
                let m = fs::symlink_metadata(&path)?;
                if m.is_dir() && !m.file_type().is_symlink() {
                    return Err(StorageError::Invalid("受管订阅路径是目录".into()));
                }
                fs::remove_file(&path)?;
            }
            sync_dir(&subs_dir);
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(e) => return Err(e.into()),
    }
    sync_dir(rules_root);
    Ok(())
}

fn ensure_real_dir_or_create(path: &Path) -> Result<(), StorageError> {
    match fs::symlink_metadata(path) {
        Ok(m) if m.file_type().is_symlink() || !m.is_dir() => {
            Err(StorageError::Invalid("规则目录不是真实目录".into()))
        }
        Ok(_) => Ok(()),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            fs::create_dir_all(path)?;
            Ok(())
        }
        Err(e) => Err(e.into()),
    }
}

pub(crate) fn remove_or_stale_watched_snapshot(
    rules_root: &Path,
    opid: &str,
) -> Result<(), StorageError> {
    let path = rules_root.join(RULES_SNAPSHOT_FILE);
    if fs::symlink_metadata(&path).is_err() {
        return Ok(());
    }
    if fs::remove_file(&path).is_ok() {
        sync_dir(rules_root);
        return Ok(());
    }
    let safe: String = opid
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-'))
        .collect();
    let safe = if safe.is_empty() {
        "recovery".to_string()
    } else {
        safe
    };
    let stale = rules_root.join(format!(".watched_snapshot.stale-{safe}"));
    if fs::rename(&path, &stale).is_ok() {
        sync_dir(rules_root);
        return Ok(());
    }
    Err(StorageError::Invalid(
        "删除/改名旧 watched_snapshot 失败".into(),
    ))
}

/// 原子写待救援标记（`schema=1`/`opid`/`created_ms`/`reason=rollback_incomplete`）。
///
/// 标记路径已存在（即使损坏/符号链接/不可读）视为待救援已存在，不跟随不覆盖；
/// 写入失败返回错误且调用方仍须按严重错误处理、置进程内 `rescue_blocked`。
pub fn write_rollback_incomplete_marker(
    rules_root: &Path,
    opid: &str,
    now_ms: i64,
) -> Result<(), StorageError> {
    let marker = rules_root.join(ROLLBACK_INCOMPLETE_MARKER);
    if fs::symlink_metadata(&marker).is_ok() {
        return Ok(());
    }
    ensure_real_dir_or_create(rules_root)?;
    if fs::symlink_metadata(&marker).is_ok() {
        return Ok(());
    }
    let safe: String = opid
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-'))
        .collect();
    let safe = if safe.is_empty() {
        "recovery".to_string()
    } else {
        safe
    };
    let text = format!("schema=1\nopid={safe}\ncreated_ms={now_ms}\nreason=rollback_incomplete\n");
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let tmp = rules_root.join(format!(
        ".rollback-incomplete.tmp-{}-{nanos}",
        std::process::id()
    ));
    let result = (|| -> Result<(), StorageError> {
        let mut f = fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&tmp)?;
        f.write_all(text.as_bytes())?;
        f.flush()?;
        f.sync_all()?;
        Ok(())
    })();
    if let Err(e) = result {
        let _ = fs::remove_file(&tmp);
        return Err(e);
    }
    if let Err(e) = fs::rename(&tmp, &marker) {
        let _ = fs::remove_file(&tmp);
        return Err(e.into());
    }
    sync_dir(rules_root);
    Ok(())
}

/// 待救援标记是否存在于路径（不跟随、不解析内容、不清除）。
pub fn rollback_incomplete_marker_present(rules_root: &Path) -> bool {
    fs::symlink_metadata(rules_root.join(ROLLBACK_INCOMPLETE_MARKER)).is_ok()
}

pub(crate) fn clear_rollback_incomplete_marker(rules_root: &Path) -> Result<(), StorageError> {
    let marker = rules_root.join(ROLLBACK_INCOMPLETE_MARKER);
    match fs::symlink_metadata(&marker) {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(()),
        Err(e) => return Err(e.into()),
        Ok(meta) => {
            if meta.file_type().is_symlink() || !meta.is_file() {
                return Err(StorageError::Invalid(
                    "rollback_incomplete: 待救援标记不是普通文件，无法原子删除".into(),
                ));
            }
        }
    }
    fs::remove_file(&marker)?;
    sync_dir(rules_root);
    Ok(())
}

fn is_restore_tmp_dir_name(name: &str) -> bool {
    let Some(rest) = name
        .strip_prefix(RESTORE_NEW_PREFIX)
        .or_else(|| name.strip_prefix(RESTORE_ROLLBACK_PREFIX))
    else {
        return false;
    };
    !rest.is_empty()
        && rest
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
}

/// 清理规则目录顶层合法孤立 `.restore-*` 临时目录；非法条目跳过并告警，不阻断。
pub fn cleanup_orphan_restore_dirs(rules_root: &Path) {
    let entries = match fs::read_dir(rules_root) {
        Ok(e) => e,
        Err(e) => {
            if e.kind() != std::io::ErrorKind::NotFound {
                eprintln!("[rstar] 扫描规则暂存目录失败: {e}");
            }
            return;
        }
    };
    for entry in entries {
        let entry = match entry {
            Ok(e) => e,
            Err(e) => {
                eprintln!("[rstar] 读取规则暂存目录项失败: {e}");
                continue;
            }
        };
        let name_os = entry.file_name();
        let Some(name) = name_os.to_str() else {
            continue;
        };
        if !is_restore_tmp_dir_name(name) {
            continue;
        }
        let path = entry.path();
        let meta = match fs::symlink_metadata(&path) {
            Ok(m) => m,
            Err(e) => {
                eprintln!("[rstar] 检查规则暂存目录失败: {name}: {e}");
                continue;
            }
        };
        if meta.file_type().is_symlink() || !meta.is_dir() {
            eprintln!("[rstar] 跳过非真实目录的规则暂存项: {name}");
            continue;
        }
        if let Err(e) = fs::remove_dir_all(&path) {
            eprintln!("[rstar] 清理规则暂存目录失败: {name}: {e}");
        }
    }
}

pub(crate) fn cleanup_rules_staged(rules_root: &Path, op_id: &str) {
    let new_dir = rules_root.join(format!("{RESTORE_NEW_PREFIX}{op_id}"));
    let rollback_dir = rules_root.join(format!("{RESTORE_ROLLBACK_PREFIX}{op_id}"));
    let _ = cleanup_dir_if_real(&new_dir);
    let _ = cleanup_dir_if_real(&rollback_dir);
}

#[allow(clippy::too_many_arguments)]
pub(crate) fn prepare_rules_restore(
    rules_root: &Path,
    staging_rules: &Path,
    rule_override: Option<&backup_package::RuleFileEntry>,
    rule_subs: &[backup_package::RuleFileEntry],
    op_id: &str,
    now_ms: i64,
    safety_dir: &Path,
) -> Result<RulesPrepared, StorageError> {
    ensure_real_dir_or_create(rules_root)?;
    let new_dir = rules_root.join(format!("{RESTORE_NEW_PREFIX}{op_id}"));
    let rollback_name = format!("{RESTORE_ROLLBACK_PREFIX}{op_id}");
    let rollback_dir = rules_root.join(&rollback_name);
    let mut created_new_dir = false;
    let mut created_rollback_dir = false;
    let setup = (|| -> Result<RulesPrepared, StorageError> {
        fs::create_dir(&new_dir)?;
        created_new_dir = true;
        fs::create_dir(&rollback_dir)?;
        created_rollback_dir = true;
        let old_override = match classify_regular_file(
            &rules_root.join("auto_overrides.ini"),
            backup_package::MAX_RULE_OVERRIDE_BYTES,
            "rules_backup_too_large",
        )? {
            FileSlot::Missing => None,
            FileSlot::Regular(b) => Some(b),
            FileSlot::Symlink | FileSlot::Other => {
                return Err(rules_err(
                    "rules_backup_entry_invalid",
                    "本机受管路径不是普通文件",
                ))
            }
        };
        let subs_dir = rules_root.join("subscriptions");
        let mut old_subs: Vec<(String, Vec<u8>)> = Vec::new();
        match fs::symlink_metadata(&subs_dir) {
            Ok(m) if m.file_type().is_symlink() || !m.is_dir() => {
                return Err(rules_err(
                    "rules_backup_entry_invalid",
                    "subscriptions 不是真实目录",
                ))
            }
            Ok(_) => {
                let mut names = Vec::new();
                for entry in fs::read_dir(&subs_dir)? {
                    let entry = entry?;
                    let name = entry.file_name();
                    if let Some(s) = name.to_str() {
                        if backup_package::is_valid_subscription_file_name(s) {
                            names.push(s.to_string());
                        }
                    }
                }
                names.sort();
                for name in names {
                    match classify_regular_file(
                        &subs_dir.join(&name),
                        backup_package::MAX_RULE_SUB_BYTES,
                        "rules_backup_too_large",
                    )? {
                        FileSlot::Regular(b) => old_subs.push((name, b)),
                        _ => {
                            return Err(rules_err(
                                "rules_backup_entry_invalid",
                                "本机受管订阅不是普通文件",
                            ))
                        }
                    }
                }
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => return Err(e.into()),
        }
        let old_total = old_override
            .as_ref()
            .map(|b| b.len() as u64)
            .unwrap_or(0)
            .checked_add(old_subs.iter().map(|(_, b)| b.len() as u64).sum::<u64>());
        if old_total.is_none_or(|t| t > backup_package::MAX_RULES_TOTAL_BYTES) {
            return Err(rules_err("rules_backup_too_large", "本机规则总体积超限"));
        }
        if let Some(bytes) = old_override.as_ref() {
            let p = rollback_dir.join("auto_overrides.ini");
            write_new_file_synced(&p, bytes, "回滚覆盖副本")?;
            verify_written_file(&p, bytes, "回滚覆盖副本")?;
        }
        for (name, bytes) in &old_subs {
            let p = rollback_dir.join(name);
            write_new_file_synced(&p, bytes, "回滚订阅副本")?;
            verify_written_file(&p, bytes, "回滚订阅副本")?;
        }
        let meta_text = rollback_meta_json(op_id, now_ms, old_override.as_deref(), &old_subs);
        let meta_path = rollback_dir.join(ROLLBACK_META_FILE);
        write_new_file_synced(&meta_path, meta_text.as_bytes(), "回滚元数据")?;
        verify_written_file(&meta_path, meta_text.as_bytes(), "回滚元数据")?;
        sync_dir(&rollback_dir);
        sync_dir(rules_root);

        if let Some(ov) = rule_override {
            let src = staging_rules.join("auto_overrides.ini");
            let bytes = match classify_regular_file(
                &src,
                backup_package::MAX_RULE_OVERRIDE_BYTES,
                "rules_backup_corrupt",
            )? {
                FileSlot::Regular(b) => b,
                _ => {
                    return Err(rules_err(
                        "rules_backup_corrupt",
                        "暂存覆盖文件缺失或类型非法",
                    ))
                }
            };
            let (size, sha) = bytes_sha(&bytes);
            if size != ov.size || sha != ov.sha256 {
                return Err(rules_err("rules_backup_corrupt", "暂存覆盖文件校验失败"));
            }
            let dest = new_dir.join("auto_overrides.ini");
            write_new_file_synced(&dest, &bytes, "新覆盖暂存")?;
            verify_written_file(&dest, &bytes, "新覆盖暂存")?;
        }
        if !rule_subs.is_empty() {
            let staged_subs = staging_rules.join("subscriptions");
            let dest_subs = new_dir.join("subscriptions");
            fs::create_dir(&dest_subs)?;
            for entry in rule_subs {
                let Some(name) = backup_package::subscription_file_name(&entry.entry) else {
                    return Err(rules_err("rules_backup_entry_invalid", "订阅条目名非法"));
                };
                let src = staged_subs.join(name);
                let bytes = match classify_regular_file(
                    &src,
                    backup_package::MAX_RULE_SUB_BYTES,
                    "rules_backup_corrupt",
                )? {
                    FileSlot::Regular(b) => b,
                    _ => {
                        return Err(rules_err(
                            "rules_backup_corrupt",
                            "暂存订阅文件缺失或类型非法",
                        ))
                    }
                };
                let (size, sha) = bytes_sha(&bytes);
                if size != entry.size || sha != entry.sha256 {
                    return Err(rules_err("rules_backup_corrupt", "暂存订阅文件校验失败"));
                }
                let dest = dest_subs.join(name);
                write_new_file_synced(&dest, &bytes, "新订阅暂存")?;
                verify_written_file(&dest, &bytes, "新订阅暂存")?;
            }
            sync_dir(&dest_subs);
        }
        sync_dir(&new_dir);

        fs::create_dir_all(safety_dir)?;
        let base = format!("rstar-before-restore-{now_ms}-rules");
        let mut safety_path: Option<PathBuf> = None;
        for n in 0u32.. {
            let candidate = if n == 0 {
                safety_dir.join(&base)
            } else {
                safety_dir.join(format!("{base}-{n}"))
            };
            match fs::create_dir(&candidate) {
                Ok(()) => {
                    safety_path = Some(candidate);
                    break;
                }
                Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
                Err(e) => return Err(e.into()),
            }
        }
        let Some(safety_copy) = safety_path else {
            return Err(StorageError::Invalid("无法创建规则安全副本目录".into()));
        };
        if let Some(bytes) = old_override.as_ref() {
            write_new_file_synced(
                &safety_copy.join("auto_overrides.ini"),
                bytes,
                "安全副本覆盖",
            )?;
        }
        for (name, bytes) in &old_subs {
            write_new_file_synced(&safety_copy.join(name), bytes, "安全副本订阅")?;
        }
        write_new_file_synced(
            &safety_copy.join(ROLLBACK_META_FILE),
            meta_text.as_bytes(),
            "安全副本元数据",
        )?;
        sync_dir(&safety_copy);
        Ok(RulesPrepared {
            new_dir: new_dir.clone(),
            rollback_dir: rollback_dir.clone(),
            rollback_name: rollback_name.clone(),
            safety_copy,
            op_id: op_id.to_string(),
            rules_root: rules_root.to_path_buf(),
        })
    })();
    match setup {
        Ok(p) => Ok(p),
        Err(e) => {
            if created_new_dir {
                let _ = cleanup_dir_if_real(&new_dir);
            }
            if created_rollback_dir {
                let _ = cleanup_dir_if_real(&rollback_dir);
            }
            Err(e)
        }
    }
}

pub(crate) fn validate_live_managed_regular(rules_root: &Path) -> Result<(), StorageError> {
    match classify_regular_file(
        &rules_root.join("auto_overrides.ini"),
        backup_package::MAX_RULE_OVERRIDE_BYTES,
        "rules_backup_too_large",
    )? {
        FileSlot::Missing | FileSlot::Regular(_) => {}
        FileSlot::Symlink | FileSlot::Other => {
            return Err(rules_err(
                "rules_backup_entry_invalid",
                "本机受管路径不是普通文件",
            ))
        }
    }
    let subs_dir = rules_root.join("subscriptions");
    match fs::symlink_metadata(&subs_dir) {
        Ok(m) if m.file_type().is_symlink() || !m.is_dir() => {
            return Err(rules_err(
                "rules_backup_entry_invalid",
                "subscriptions 不是真实目录",
            ))
        }
        Ok(_) => {
            for entry in fs::read_dir(&subs_dir)? {
                let entry = entry?;
                let name = entry.file_name();
                let Some(name) = name.to_str() else {
                    continue;
                };
                if !backup_package::is_valid_subscription_file_name(name) {
                    continue;
                }
                match classify_regular_file(
                    &entry.path(),
                    backup_package::MAX_RULE_SUB_BYTES,
                    "rules_backup_too_large",
                )? {
                    FileSlot::Regular(_) => {}
                    _ => {
                        return Err(rules_err(
                            "rules_backup_entry_invalid",
                            "本机受管订阅不是普通文件",
                        ))
                    }
                }
            }
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(e) => return Err(e.into()),
    }
    Ok(())
}

pub(crate) fn install_new_rules(
    rules_root: &Path,
    new_dir: &Path,
    rule_override: Option<&backup_package::RuleFileEntry>,
    rule_subs: &[backup_package::RuleFileEntry],
    op_id: &str,
) -> Result<(), StorageError> {
    ensure_real_dir_or_create(rules_root)?;
    validate_live_managed_regular(rules_root)?;
    let new_override = match rule_override {
        Some(ov) => match classify_regular_file(
            &new_dir.join("auto_overrides.ini"),
            backup_package::MAX_RULE_OVERRIDE_BYTES,
            "rules_backup_corrupt",
        )? {
            FileSlot::Regular(b) => {
                let (size, sha) = bytes_sha(&b);
                if size != ov.size || sha != ov.sha256 {
                    return Err(rules_err("rules_backup_corrupt", "新覆盖暂存校验失败"));
                }
                Some(b)
            }
            _ => {
                return Err(rules_err(
                    "rules_backup_corrupt",
                    "新覆盖暂存缺失或类型非法",
                ))
            }
        },
        None => None,
    };
    let mut new_subs: Vec<(String, Vec<u8>)> = Vec::with_capacity(rule_subs.len());
    for entry in rule_subs {
        let Some(name) = backup_package::subscription_file_name(&entry.entry) else {
            return Err(rules_err("rules_backup_entry_invalid", "订阅条目名非法"));
        };
        let src = new_dir.join("subscriptions").join(name);
        match classify_regular_file(
            &src,
            backup_package::MAX_RULE_SUB_BYTES,
            "rules_backup_corrupt",
        )? {
            FileSlot::Regular(b) => {
                let (size, sha) = bytes_sha(&b);
                if size != entry.size || sha != entry.sha256 {
                    return Err(rules_err("rules_backup_corrupt", "新订阅暂存校验失败"));
                }
                new_subs.push((name.to_string(), b));
            }
            _ => {
                return Err(rules_err(
                    "rules_backup_corrupt",
                    "新订阅暂存缺失或类型非法",
                ))
            }
        }
    }
    delete_managed_live(rules_root)?;
    if let Some(bytes) = new_override.as_ref() {
        write_file_atomic(rules_root, "auto_overrides.ini", bytes)?;
    }
    if !new_subs.is_empty() {
        let subs_dir = rules_root.join("subscriptions");
        ensure_real_dir_or_create(&subs_dir)?;
        for (name, bytes) in &new_subs {
            write_file_atomic(&subs_dir, name, bytes)?;
        }
        sync_dir(&subs_dir);
    }
    remove_or_stale_watched_snapshot(rules_root, op_id)?;
    // 读回校验：新写入文件字节数/SHA-256 与票据一致。
    if let Some(ov) = rule_override {
        match classify_regular_file(
            &rules_root.join("auto_overrides.ini"),
            backup_package::MAX_RULE_OVERRIDE_BYTES,
            "rules_backup_corrupt",
        )? {
            FileSlot::Regular(b) => {
                let (size, sha) = bytes_sha(&b);
                if size != ov.size || sha != ov.sha256 {
                    return Err(rules_err("rules_backup_corrupt", "新覆盖读回校验失败"));
                }
            }
            _ => return Err(rules_err("rules_backup_corrupt", "新覆盖读回缺失")),
        }
    }
    if !new_subs.is_empty() {
        let subs_dir = rules_root.join("subscriptions");
        for entry in rule_subs {
            let Some(name) = backup_package::subscription_file_name(&entry.entry) else {
                return Err(rules_err("rules_backup_entry_invalid", "订阅条目名非法"));
            };
            match classify_regular_file(
                &subs_dir.join(name),
                backup_package::MAX_RULE_SUB_BYTES,
                "rules_backup_corrupt",
            )? {
                FileSlot::Regular(b) => {
                    let (size, sha) = bytes_sha(&b);
                    if size != entry.size || sha != entry.sha256 {
                        return Err(rules_err("rules_backup_corrupt", "新订阅读回校验失败"));
                    }
                }
                _ => return Err(rules_err("rules_backup_corrupt", "新订阅读回缺失")),
            }
        }
    }
    sync_dir(rules_root);
    Ok(())
}

pub(crate) fn restore_rules_from_rollback(
    rules_root: &Path,
    rollback_name: &str,
    expected_opid: &str,
    _now_ms: i64,
) -> Result<(), StorageError> {
    if !validate_restore_rollback_name(rollback_name) {
        return Err(meta_err("rollback 目录名非法"));
    }
    let rollback_dir = rules_root.join(rollback_name);
    match fs::symlink_metadata(&rollback_dir) {
        Ok(m) if m.file_type().is_symlink() || !m.is_dir() => {
            return Err(meta_err("rollback 目录不是真实目录"))
        }
        Ok(_) => {}
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            return Err(meta_err("rollback 目录缺失"))
        }
        Err(e) => return Err(e.into()),
    }
    let meta_bytes = match classify_regular_file(
        &rollback_dir.join(ROLLBACK_META_FILE),
        128 * 1024,
        "rules_backup_corrupt",
    )? {
        FileSlot::Regular(b) => b,
        _ => return Err(meta_err("meta.json 缺失或类型非法")),
    };
    let meta_text = String::from_utf8(meta_bytes).map_err(|_| meta_err("meta.json 非 UTF-8"))?;
    let meta = parse_rollback_meta(&meta_text)?;
    if meta.opid != expected_opid {
        return Err(meta_err("opid 不符"));
    }
    let override_bytes = match meta.old_override.as_ref() {
        Some((size, sha)) => match classify_regular_file(
            &rollback_dir.join("auto_overrides.ini"),
            backup_package::MAX_RULE_OVERRIDE_BYTES,
            "rules_backup_corrupt",
        )? {
            FileSlot::Regular(b) => {
                let (got_size, got_sha) = bytes_sha(&b);
                if got_size != *size || got_sha != *sha {
                    return Err(meta_err("覆盖副本大小/哈希不符"));
                }
                Some(b)
            }
            _ => return Err(meta_err("覆盖副本缺失或类型非法")),
        },
        None => None,
    };
    let mut sub_bytes: Vec<(String, Vec<u8>)> = Vec::new();
    for (name, size, sha) in &meta.old_subscription_files {
        match classify_regular_file(
            &rollback_dir.join(name),
            backup_package::MAX_RULE_SUB_BYTES,
            "rules_backup_corrupt",
        )? {
            FileSlot::Regular(b) => {
                let (got_size, got_sha) = bytes_sha(&b);
                if got_size != *size || got_sha != *sha {
                    return Err(meta_err("订阅副本大小/哈希不符"));
                }
                sub_bytes.push((name.clone(), b));
            }
            _ => return Err(meta_err("订阅副本缺失或类型非法")),
        }
    }

    ensure_real_dir_or_create(rules_root)?;
    delete_managed_live(rules_root)?;
    if let Some(bytes) = override_bytes.as_ref() {
        write_file_atomic(rules_root, "auto_overrides.ini", bytes)?;
    }
    if !sub_bytes.is_empty() {
        let subs_dir = rules_root.join("subscriptions");
        ensure_real_dir_or_create(&subs_dir)?;
        for (name, bytes) in &sub_bytes {
            write_file_atomic(&subs_dir, name, bytes)?;
        }
        sync_dir(&subs_dir);
    }
    remove_or_stale_watched_snapshot(rules_root, expected_opid)?;
    // 读回校验 size/SHA-256。
    if let Some((size, sha)) = meta.old_override.as_ref() {
        match classify_regular_file(
            &rules_root.join("auto_overrides.ini"),
            backup_package::MAX_RULE_OVERRIDE_BYTES,
            "rules_backup_corrupt",
        )? {
            FileSlot::Regular(b) => {
                let (got_size, got_sha) = bytes_sha(&b);
                if got_size != *size || got_sha != *sha {
                    return Err(StorageError::Invalid("回滚后覆盖读回校验失败".into()));
                }
            }
            _ => return Err(StorageError::Invalid("回滚后覆盖缺失".into())),
        }
    }
    if !sub_bytes.is_empty() {
        let subs_dir = rules_root.join("subscriptions");
        for (name, size, sha) in &meta.old_subscription_files {
            match classify_regular_file(
                &subs_dir.join(name),
                backup_package::MAX_RULE_SUB_BYTES,
                "rules_backup_corrupt",
            )? {
                FileSlot::Regular(b) => {
                    let (got_size, got_sha) = bytes_sha(&b);
                    if got_size != *size || got_sha != *sha {
                        return Err(StorageError::Invalid("回滚后订阅读回校验失败".into()));
                    }
                }
                _ => return Err(StorageError::Invalid("回滚后订阅缺失".into())),
            }
        }
    }
    sync_dir(rules_root);
    Ok(())
}

pub(crate) fn clock_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

fn recover_db_photo_committed<F>(
    db_path: &Path,
    photo_root: &Path,
    journal: &Journal,
    reopen: &F,
    cleanup: bool,
) -> Result<bool, StorageError>
where
    F: Fn(&Path) -> Result<Connection, StorageError>,
{
    let db_dir = db_path
        .parent()
        .ok_or_else(|| StorageError::Invalid("主库路径缺少父目录".into()))?;
    let journal_path = db_dir.join(JOURNAL_FILE);
    let rollback = db_dir.join(&journal.rollback);
    if cleanup {
        let _ = fs::remove_file(&rollback);
        remove_sidecars(&rollback);
        if let Some(old) = journal.old_gen.as_deref() {
            if journal.new_gen.as_deref() != Some(old) {
                let _ = fs::remove_dir_all(photo_root.join(old));
            }
        }
        let _ = fs::remove_file(&journal_path);
    }
    if !db_path.is_file() {
        return Err(StorageError::Invalid(
            "恢复日志标记已提交但主库缺失；请使用安全副本救援".into(),
        ));
    }
    let conn = reopen(db_path)?;
    backup::validate_open_connection(&conn)?;
    drop(conn);
    Ok(true)
}

fn recover_db_photo_uncommitted<F>(
    db_path: &Path,
    photo_root: &Path,
    journal: &Journal,
    reopen: &F,
    preserve_journal: bool,
) -> Result<bool, StorageError>
where
    F: Fn(&Path) -> Result<Connection, StorageError>,
{
    let db_dir = db_path
        .parent()
        .ok_or_else(|| StorageError::Invalid("主库路径缺少父目录".into()))?;
    let journal_path = db_dir.join(JOURNAL_FILE);
    let rollback = db_dir.join(&journal.rollback);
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
    if !preserve_journal {
        let _ = fs::remove_file(&journal_path);
    }
    if db_path.is_file() {
        let conn = reopen(db_path)?;
        backup::validate_open_connection(&conn)?;
    } else if journal.safety.is_some() {
        return Err(StorageError::Invalid(
            "恢复中断且主库缺失；请使用安全副本救援".into(),
        ));
    }
    Ok(true)
}

/// 启动收敛：把库与照片代收敛到整组 A 或 B，并按 journal v1-v3 处理规则组。
pub fn recover_pending_restore_status<F>(
    db_path: &Path,
    photo_root: &Path,
    rules_root: Option<&Path>,
    reopen: F,
) -> Result<RecoveryOutcome, StorageError>
where
    F: Fn(&Path) -> Result<Connection, StorageError>,
{
    let db_dir = db_path
        .parent()
        .ok_or_else(|| StorageError::Invalid("主库路径缺少父目录".into()))?;
    let journal_path = db_dir.join(JOURNAL_FILE);
    if !journal_path.is_file() {
        if let Some(root) = rules_root {
            cleanup_orphan_restore_dirs(root);
            if rollback_incomplete_marker_present(root) {
                let _ = remove_or_stale_watched_snapshot(root, "recovery");
                return Ok(RecoveryOutcome {
                    recovered: false,
                    rules_outcome: RulesRestoreOutcome::NotApplicable,
                    rescue_blocked: true,
                });
            }
        }
        return Ok(RecoveryOutcome {
            recovered: false,
            rules_outcome: RulesRestoreOutcome::NotApplicable,
            rescue_blocked: false,
        });
    }
    let journal = match Journal::read(&journal_path) {
        Ok(j) => j,
        Err(je) => {
            if je.unsupported {
                return Err(StorageError::Invalid(je.message));
            }
            if let Some(root) = rules_root {
                if je.rules_swap.unwrap_or(true) {
                    let _ = write_rollback_incomplete_marker(root, "corrupt", clock_ms());
                    let _ = remove_or_stale_watched_snapshot(root, "corrupt");
                    return Err(StorageError::Invalid(format!(
                        "rollback_incomplete: 恢复日志损坏: {}",
                        je.message
                    )));
                }
            }
            return Err(StorageError::Invalid(je.message));
        }
    };
    if journal.mode == JournalMode::RulesOnly {
        let Some(root) = rules_root else {
            return Err(StorageError::Invalid(
                "rules_root_required: journal mode=rules_only 需要 rules_root".into(),
            ));
        };
        return recover_rules_only_journal(db_path, root, &journal_path, &journal);
    }
    if journal.rules_swap && rules_root.is_none() {
        return Err(StorageError::Invalid(
            "rules_root_required: journal rules_swap=1 需要 rules_root".into(),
        ));
    }
    let marker = rules_root.is_some_and(rollback_incomplete_marker_present);
    if marker {
        let Some(root) = rules_root else {
            return Err(StorageError::Invalid(
                "rules_root_required: 待救援标记需要 rules_root".into(),
            ));
        };
        if journal.version >= 3 && journal.phase == Phase::Committed && journal.rules_swap {
            return recover_swap_v3_committed(db_path, photo_root, root, &journal, &reopen);
        }
        // 待救援优先：不扫描残 live、不清除标记、不重建；确保旧快照移出。
        let _ = remove_or_stale_watched_snapshot(root, &journal.op_id);
        if journal.phase == Phase::Committed {
            let _ = recover_db_photo_committed(db_path, photo_root, &journal, &reopen, false)?;
        } else {
            let _ = recover_db_photo_uncommitted(db_path, photo_root, &journal, &reopen, true)?;
        }
        let rules_outcome = if journal.rules_swap {
            RulesRestoreOutcome::RollbackIncomplete
        } else {
            RulesRestoreOutcome::NotApplicable
        };
        return Ok(RecoveryOutcome {
            recovered: true,
            rules_outcome,
            rescue_blocked: true,
        });
    }
    if journal.phase == Phase::Committed {
        if journal.version >= 3 && journal.rules_swap {
            let Some(root) = rules_root else {
                return Err(StorageError::Invalid(
                    "rules_root_required: journal rules_swap=1 需要 rules_root".into(),
                ));
            };
            return recover_swap_v3_committed(db_path, photo_root, root, &journal, &reopen);
        }
        let recovered = recover_db_photo_committed(db_path, photo_root, &journal, &reopen, true)?;
        if journal.rules_swap {
            let Some(root) = rules_root else {
                return Err(StorageError::Invalid(
                    "rules_root_required: journal rules_swap=1 需要 rules_root".into(),
                ));
            };
            if let Some(rb) = journal.rules_rollback.as_deref() {
                let _ = cleanup_dir_if_real(&root.join(rb));
            }
            let _ =
                cleanup_dir_if_real(&root.join(format!("{RESTORE_NEW_PREFIX}{}", journal.op_id)));
            let _ = remove_or_stale_watched_snapshot(root, &journal.op_id);
            return Ok(RecoveryOutcome {
                recovered,
                rules_outcome: RulesRestoreOutcome::Committed,
                rescue_blocked: false,
            });
        }
        return Ok(RecoveryOutcome {
            recovered,
            rules_outcome: RulesRestoreOutcome::NotApplicable,
            rescue_blocked: false,
        });
    }

    // 未提交
    if !journal.rules_swap || journal.rules_phase == RulesPhase::None {
        let recovered =
            recover_db_photo_uncommitted(db_path, photo_root, &journal, &reopen, false)?;
        return Ok(RecoveryOutcome {
            recovered,
            rules_outcome: RulesRestoreOutcome::NotApplicable,
            rescue_blocked: false,
        });
    }
    let Some(root) = rules_root else {
        return Err(StorageError::Invalid(
            "rules_root_required: journal rules_swap=1 需要 rules_root".into(),
        ));
    };
    match journal.rules_phase {
        RulesPhase::OldSnapshotReady => {
            // journal 停在 old_snapshot_ready：live 规则从未被恢复协议触碰。
            let recovered =
                recover_db_photo_uncommitted(db_path, photo_root, &journal, &reopen, false)?;
            cleanup_rules_staged(root, &journal.op_id);
            Ok(RecoveryOutcome {
                recovered,
                rules_outcome: RulesRestoreOutcome::NotChanged,
                rescue_blocked: false,
            })
        }
        RulesPhase::InstallingNew => {
            let rollback_name = journal.rules_rollback.clone().unwrap_or_default();
            let rules_result =
                restore_rules_from_rollback(root, &rollback_name, &journal.op_id, clock_ms());
            if let Err(e) = rules_result {
                let _ = write_rollback_incomplete_marker(root, &journal.op_id, clock_ms());
                let _ = remove_or_stale_watched_snapshot(root, &journal.op_id);
                // 仍尝试收敛与残 live 规则无关的库/照片，但保留 journal/rollback 现场。
                let _ = recover_db_photo_uncommitted(db_path, photo_root, &journal, &reopen, true);
                return Err(StorageError::Invalid(format!(
                    "rollback_incomplete: 回滚不完整，请使用安全副本救援并停止写入: {e}"
                )));
            }
            let recovered =
                recover_db_photo_uncommitted(db_path, photo_root, &journal, &reopen, false)?;
            cleanup_rules_staged(root, &journal.op_id);
            Ok(RecoveryOutcome {
                recovered,
                rules_outcome: RulesRestoreOutcome::RolledBack,
                rescue_blocked: false,
            })
        }
        RulesPhase::None | RulesPhase::Committed => {
            Err(StorageError::Invalid("恢复日志阶段组合非法".into()))
        }
    }
}

fn cleanup_rules_journal_dirs(root: &Path, journal: &Journal) {
    if valid_restore_op_id(&journal.op_id) {
        let _ = cleanup_dir_if_real(&root.join(format!("{RESTORE_NEW_PREFIX}{}", journal.op_id)));
    }
    if let Some(rb) = journal.rules_rollback.as_deref() {
        if validate_restore_rollback_name(rb) {
            let _ = cleanup_dir_if_real(&root.join(rb));
        }
    }
}

fn remove_rules_journal_checked(journal_path: &Path) -> Result<(), StorageError> {
    match fs::remove_file(journal_path) {
        Ok(()) => {
            sync_parent(journal_path);
            Ok(())
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(e) => Err(StorageError::Invalid(format!(
            "rollback_incomplete: 删除恢复日志失败，保留现场待恢复: {e}"
        ))),
    }
}

fn finish_committed_rules(root: &Path, op_id: &str) -> Result<(), StorageError> {
    validate_live_managed_regular(root)?;
    remove_or_stale_watched_snapshot(root, op_id)?;
    clear_rollback_incomplete_marker(root)
}

fn block_rules_incomplete(root: &Path, op_id: &str, cause: impl AsRef<str>) -> StorageError {
    let _ = write_rollback_incomplete_marker(root, op_id, clock_ms());
    let _ = remove_or_stale_watched_snapshot(root, op_id);
    StorageError::Invalid(format!(
        "rollback_incomplete: 规则提交/清除待救援标记未完成，保持阻断，请使用安全副本救援并停止写入: {}",
        cause.as_ref()
    ))
}

/// 提交/恢复进入 committed 后：校验 live 受管规则为普通文件、移出旧快照、原子删
/// `.rollback-incomplete`。失败写回标记并返回含 `rollback_incomplete` 的严重错误。
pub(crate) fn verify_live_and_clear_marker(root: &Path, op_id: &str) -> Result<(), StorageError> {
    match finish_committed_rules(root, op_id) {
        Ok(()) => Ok(()),
        Err(e) => Err(block_rules_incomplete(root, op_id, e.to_string())),
    }
}

/// 读取并校验 journal 记录的 staged prefs 路径/摘要（严格 prefs 解析）。
pub(crate) fn validate_staged_prefs_file(
    journal: &Journal,
) -> Result<(PathBuf, BTreeMap<String, String>), StorageError> {
    let path_text = journal
        .staged_prefs
        .as_deref()
        .ok_or_else(|| StorageError::Invalid("staged_prefs 未记录".into()))?;
    let expected_sha = journal
        .staged_prefs_sha256
        .as_deref()
        .ok_or_else(|| StorageError::Invalid("staged_prefs_sha256 未记录".into()))?;
    let path = PathBuf::from(path_text);
    let meta = fs::symlink_metadata(&path)
        .map_err(|e| StorageError::Invalid(format!("staged prefs 不可读: {e}")))?;
    if meta.file_type().is_symlink() || !meta.is_file() {
        return Err(StorageError::Invalid("staged prefs 不是普通文件".into()));
    }
    if meta.len() > crate::config_domain::MAX_PREFS_BYTES {
        return Err(StorageError::Invalid(
            "backup_settings_too_large: staged prefs 超过 1 MiB".into(),
        ));
    }
    let bytes = fs::read(&path)?;
    let sha = format!("{:x}", Sha256::digest(&bytes));
    if sha != expected_sha {
        return Err(StorageError::Invalid("staged prefs 摘要不符".into()));
    }
    let prefs = crate::config_domain::parse_settings_prefs_bytes(&bytes)?;
    Ok((path, prefs))
}

/// 前滚设置：直接在目标库上执行单 SQLite 事务 upsert（重复执行幂等）。
pub(crate) fn apply_forward_settings(
    db_path: &Path,
    prefs: &BTreeMap<String, String>,
) -> Result<(), StorageError> {
    match fs::symlink_metadata(db_path) {
        Ok(meta) if meta.is_file() && !meta.file_type().is_symlink() => {}
        Ok(_) => {
            return Err(StorageError::Invalid(
                "live DB 不是普通文件，拒绝前滚设置".into(),
            ))
        }
        Err(e) => {
            return Err(StorageError::Invalid(format!(
                "live DB 不可读，拒绝前滚设置: {e}"
            )))
        }
    }
    let conn = Connection::open(db_path)?;
    crate::apply_pragmas(&conn, false)?;
    let result = crate::config_domain::apply_settings_upsert(&conn, prefs);
    drop(conn);
    result
}

fn remove_staged_prefs_best_effort(journal: &Journal) {
    let Some(path_text) = journal.staged_prefs.as_deref() else {
        return;
    };
    let path = Path::new(path_text);
    if let Ok(meta) = fs::symlink_metadata(path) {
        if !meta.file_type().is_symlink() && meta.is_file() {
            let _ = fs::remove_file(path);
            sync_parent(path);
        }
    }
}

fn recover_rules_only_journal(
    db_path: &Path,
    root: &Path,
    journal_path: &Path,
    journal: &Journal,
) -> Result<RecoveryOutcome, StorageError> {
    let marker = rollback_incomplete_marker_present(root);
    match journal.rules_only_phase {
        RulesOnlyPhase::Prepared => {
            if marker {
                let _ = remove_or_stale_watched_snapshot(root, &journal.op_id);
                return Ok(RecoveryOutcome {
                    recovered: false,
                    rules_outcome: RulesRestoreOutcome::RollbackIncomplete,
                    rescue_blocked: true,
                });
            }
            remove_rules_journal_checked(journal_path)?;
            cleanup_rules_journal_dirs(root, journal);
            Ok(RecoveryOutcome {
                recovered: true,
                rules_outcome: RulesRestoreOutcome::NotChanged,
                rescue_blocked: false,
            })
        }
        RulesOnlyPhase::Installing => {
            if marker {
                let _ = remove_or_stale_watched_snapshot(root, &journal.op_id);
                return Ok(RecoveryOutcome {
                    recovered: false,
                    rules_outcome: RulesRestoreOutcome::RollbackIncomplete,
                    rescue_blocked: true,
                });
            }
            let rollback_name = journal.rules_rollback.clone().unwrap_or_default();
            match restore_rules_from_rollback(root, &rollback_name, &journal.op_id, clock_ms()) {
                Err(e) => Err(block_rules_incomplete(root, &journal.op_id, e.to_string())),
                Ok(()) => {
                    // 先删日志再删回滚目录：删除失败时保留回滚副本，下次启动仍可重试回滚。
                    remove_rules_journal_checked(journal_path)?;
                    cleanup_rules_journal_dirs(root, journal);
                    Ok(RecoveryOutcome {
                        recovered: true,
                        rules_outcome: RulesRestoreOutcome::RolledBack,
                        rescue_blocked: false,
                    })
                }
            }
        }
        RulesOnlyPhase::RulesDone => {
            let (_, prefs) = match validate_staged_prefs_file(journal) {
                Ok(value) => value,
                Err(e) => {
                    return Err(block_rules_incomplete(
                        root,
                        &journal.op_id,
                        format!("staged prefs 不可用: {e}"),
                    ));
                }
            };
            if let Err(e) = apply_forward_settings(db_path, &prefs) {
                return Err(block_rules_incomplete(
                    root,
                    &journal.op_id,
                    format!("settings 前滚失败: {e}"),
                ));
            }
            let mut committed = journal.clone();
            committed.rules_only_phase = RulesOnlyPhase::Committed;
            if let Err(e) = committed.write(journal_path) {
                return Err(block_rules_incomplete(
                    root,
                    &journal.op_id,
                    format!("写 committed 日志失败: {e}"),
                ));
            }
            verify_live_and_clear_marker(root, &journal.op_id)?;
            remove_rules_journal_checked(journal_path)?;
            cleanup_rules_journal_dirs(root, &committed);
            remove_staged_prefs_best_effort(&committed);
            Ok(RecoveryOutcome {
                recovered: true,
                rules_outcome: RulesRestoreOutcome::Committed,
                rescue_blocked: false,
            })
        }
        RulesOnlyPhase::Committed => {
            verify_live_and_clear_marker(root, &journal.op_id)?;
            remove_rules_journal_checked(journal_path)?;
            cleanup_rules_journal_dirs(root, journal);
            remove_staged_prefs_best_effort(journal);
            Ok(RecoveryOutcome {
                recovered: true,
                rules_outcome: RulesRestoreOutcome::Committed,
                rescue_blocked: false,
            })
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn recover_swap_v3_committed<F>(
    db_path: &Path,
    photo_root: &Path,
    root: &Path,
    journal: &Journal,
    reopen: &F,
) -> Result<RecoveryOutcome, StorageError>
where
    F: Fn(&Path) -> Result<Connection, StorageError>,
{
    let _ = recover_db_photo_committed(db_path, photo_root, journal, reopen, false)?;
    verify_live_and_clear_marker(root, &journal.op_id)?;
    let recovered = recover_db_photo_committed(db_path, photo_root, journal, reopen, true)?;
    cleanup_rules_journal_dirs(root, journal);
    let _ = remove_or_stale_watched_snapshot(root, &journal.op_id);
    Ok(RecoveryOutcome {
        recovered,
        rules_outcome: RulesRestoreOutcome::Committed,
        rescue_blocked: false,
    })
}

/// 旧签名兼容包装：返回是否执行了恢复动作。
pub fn recover_pending_restore<F>(
    db_path: &Path,
    photo_root: &Path,
    rules_root: Option<&Path>,
    reopen: F,
) -> Result<bool, StorageError>
where
    F: Fn(&Path) -> Result<Connection, StorageError>,
{
    recover_pending_restore_status(db_path, photo_root, rules_root, reopen).map(|o| o.recovered)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Phase {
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

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum RulesPhase {
    None,
    OldSnapshotReady,
    InstallingNew,
    Committed,
}

impl RulesPhase {
    fn as_str(self) -> &'static str {
        match self {
            RulesPhase::None => "none",
            RulesPhase::OldSnapshotReady => "old_snapshot_ready",
            RulesPhase::InstallingNew => "installing_new",
            RulesPhase::Committed => "committed",
        }
    }
    fn parse(s: &str) -> Option<Self> {
        match s {
            "none" => Some(RulesPhase::None),
            "old_snapshot_ready" => Some(RulesPhase::OldSnapshotReady),
            "installing_new" => Some(RulesPhase::InstallingNew),
            "committed" => Some(RulesPhase::Committed),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum JournalMode {
    Swap,
    RulesOnly,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum RulesOnlyPhase {
    Prepared,
    Installing,
    RulesDone,
    Committed,
}

impl RulesOnlyPhase {
    fn as_str(self) -> &'static str {
        match self {
            RulesOnlyPhase::Prepared => "prepared",
            RulesOnlyPhase::Installing => "installing",
            RulesOnlyPhase::RulesDone => "rules_done",
            RulesOnlyPhase::Committed => "committed",
        }
    }
    fn parse(s: &str) -> Option<Self> {
        match s {
            "prepared" => Some(RulesOnlyPhase::Prepared),
            "installing" => Some(RulesOnlyPhase::Installing),
            "rules_done" => Some(RulesOnlyPhase::RulesDone),
            "committed" => Some(RulesOnlyPhase::Committed),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Journal {
    pub(crate) version: u32,
    pub(crate) mode: JournalMode,
    pub(crate) op_id: String,
    pub(crate) phase: Phase,
    pub(crate) rollback: String,
    pub(crate) new_gen: Option<String>,
    pub(crate) old_gen: Option<String>,
    pub(crate) safety: Option<String>,
    pub(crate) rules_swap: bool,
    pub(crate) rules_phase: RulesPhase,
    pub(crate) rules_rollback: Option<String>,
    pub(crate) rules_only_phase: RulesOnlyPhase,
    pub(crate) settings_ticket: Option<String>,
    pub(crate) staged_prefs: Option<String>,
    pub(crate) staged_prefs_sha256: Option<String>,
}

#[derive(Debug)]
pub(crate) struct JournalReadError {
    pub(crate) message: String,
    pub(crate) rules_swap: Option<bool>,
    pub(crate) unsupported: bool,
}

impl JournalReadError {
    fn new(message: impl Into<String>, rules_swap: Option<bool>) -> Self {
        JournalReadError {
            message: message.into(),
            rules_swap,
            unsupported: false,
        }
    }
}

impl Journal {
    pub(crate) fn swap(
        op_id: String,
        rollback: String,
        new_gen: Option<String>,
        old_gen: Option<String>,
        safety: Option<String>,
        rules_swap: bool,
        rules_rollback: Option<String>,
    ) -> Self {
        Journal {
            version: JOURNAL_VERSION,
            mode: JournalMode::Swap,
            op_id,
            phase: Phase::Prepared,
            rollback,
            new_gen,
            old_gen,
            safety,
            rules_swap,
            rules_phase: if rules_swap {
                RulesPhase::OldSnapshotReady
            } else {
                RulesPhase::None
            },
            rules_rollback,
            rules_only_phase: RulesOnlyPhase::Prepared,
            settings_ticket: None,
            staged_prefs: None,
            staged_prefs_sha256: None,
        }
    }

    pub(crate) fn rules_only(
        op_id: String,
        phase: RulesOnlyPhase,
        rules_rollback: String,
        settings: Option<(&str, &Path, &str)>,
    ) -> Result<Self, StorageError> {
        if !valid_restore_op_id(&op_id) || !validate_restore_rollback_name(&rules_rollback) {
            return Err(StorageError::Invalid(
                "rules_only 恢复日志 op_id/rules_rollback 非法".into(),
            ));
        }
        let (settings_ticket, staged_prefs, staged_prefs_sha256) = match settings {
            Some((ticket, path, sha)) => {
                let path_text = path
                    .to_str()
                    .ok_or_else(|| StorageError::Invalid("staged prefs 路径不是 UTF-8".into()))?;
                if path_text
                    .chars()
                    .any(|c| c == '\n' || c == '\r' || c.is_control())
                {
                    return Err(StorageError::Invalid("staged prefs 路径含控制字符".into()));
                }
                (
                    Some(ticket.to_string()),
                    Some(path_text.to_string()),
                    Some(sha.to_string()),
                )
            }
            None => (None, None, None),
        };
        Ok(Journal {
            version: JOURNAL_VERSION,
            mode: JournalMode::RulesOnly,
            op_id,
            phase: Phase::Prepared,
            rollback: String::new(),
            new_gen: None,
            old_gen: None,
            safety: None,
            rules_swap: true,
            rules_phase: RulesPhase::None,
            rules_rollback: Some(rules_rollback),
            rules_only_phase: phase,
            settings_ticket,
            staged_prefs,
            staged_prefs_sha256,
        })
    }

    pub(crate) fn write(&self, path: &Path) -> Result<(), StorageError> {
        let text = match self.mode {
            JournalMode::Swap => format!(
                "rstar-restore-journal\nversion={JOURNAL_VERSION}\nmode=swap\nop_id={}\nphase={}\n\
                 rollback={}\nnew_gen={}\nold_gen={}\nsafety={}\n\
                 rules_swap={}\nrules_phase={}\nrules_rollback={}\n",
                self.op_id,
                self.phase.as_str(),
                self.rollback,
                self.new_gen.as_deref().unwrap_or(""),
                self.old_gen.as_deref().unwrap_or(""),
                self.safety.as_deref().unwrap_or(""),
                if self.rules_swap { "1" } else { "0" },
                self.rules_phase.as_str(),
                self.rules_rollback.as_deref().unwrap_or(""),
            ),
            JournalMode::RulesOnly => format!(
                "rstar-restore-journal\nversion={JOURNAL_VERSION}\nmode=rules_only\nop_id={}\n\
                 phase={}\nrules_rollback={}\nsettings_ticket={}\nstaged_prefs={}\n\
                 staged_prefs_sha256={}\n",
                self.op_id,
                self.rules_only_phase.as_str(),
                self.rules_rollback.as_deref().unwrap_or(""),
                self.settings_ticket.as_deref().unwrap_or(""),
                self.staged_prefs.as_deref().unwrap_or(""),
                self.staged_prefs_sha256.as_deref().unwrap_or(""),
            ),
        };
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

    pub(crate) fn read(path: &Path) -> Result<Self, JournalReadError> {
        let text = fs::read_to_string(path)
            .map_err(|e| JournalReadError::new(format!("读取恢复日志失败: {e}"), None))?;
        let mut lines = text.lines();
        if lines.next() != Some("rstar-restore-journal") {
            return Err(JournalReadError::new("恢复日志格式未知", None));
        }
        let mut raw: Vec<(&str, &str)> = Vec::new();
        for line in lines {
            if line.is_empty() {
                continue;
            }
            let Some((k, v)) = line.split_once('=') else {
                return Err(JournalReadError::new("恢复日志行格式非法", None));
            };
            raw.push((k, v));
        }
        let declared_v1 = raw.iter().any(|(k, v)| *k == "version" && *v == "1");
        let hint = if declared_v1 {
            Some(false)
        } else {
            raw.iter()
                .find(|(k, _)| *k == "rules_swap")
                .map(|(_, v)| *v != "0")
        };
        let mut kv: HashMap<&str, &str> = HashMap::new();
        for (k, v) in &raw {
            if kv.insert(*k, *v).is_some() {
                return Err(JournalReadError::new("恢复日志键重复", hint));
            }
        }
        let Some(version) = kv.get("version").and_then(|v| v.parse::<u32>().ok()) else {
            return Err(JournalReadError::new("恢复日志版本不支持", hint));
        };
        if version != 1 && version != 2 && version != 3 {
            return Err(JournalReadError {
                message: "restore_journal_unsupported: 恢复日志版本不支持".into(),
                rules_swap: hint,
                unsupported: true,
            });
        }
        if version == 3 {
            match kv.get("mode").copied() {
                Some("swap") => {
                    kv.remove("mode");
                }
                Some("rules_only") => return parse_rules_only_journal(&kv, hint),
                _ => return Err(JournalReadError::new("恢复日志 mode 非法", Some(true))),
            }
        }
        let get = |k: &str| kv.get(k).copied();
        let strict_hint = match get("rules_swap") {
            Some("0") => Some(false),
            _ => Some(true),
        };
        let nonempty = |k: &str| get(k).filter(|s| !s.is_empty()).map(str::to_string);
        let phase = match get("phase").and_then(Phase::parse) {
            Some(p) => p,
            None => return Err(JournalReadError::new("恢复日志阶段非法", hint)),
        };
        let rollback = nonempty("rollback").unwrap_or_default();
        if !rollback.starts_with(".ledger.db.rollback-")
            || rollback.contains(['/', '\\'])
            || rollback.contains("..")
        {
            return Err(JournalReadError::new("恢复日志回滚名非法", hint));
        }
        let new_gen = nonempty("new_gen");
        let old_gen = nonempty("old_gen");
        if let Some(g) = new_gen.as_deref() {
            if validate_gen_name(g).is_err() {
                return Err(JournalReadError::new("恢复日志照片代名非法", hint));
            }
        }
        if let Some(g) = old_gen.as_deref() {
            if validate_gen_name(g).is_err() {
                return Err(JournalReadError::new("恢复日志照片代名非法", hint));
            }
        }
        if version == 1 {
            for k in kv.keys() {
                if matches!(*k, "rules_swap" | "rules_phase" | "rules_rollback") {
                    return Err(JournalReadError::new(
                        "v1 恢复日志不接受规则字段",
                        Some(false),
                    ));
                }
            }
            return Ok(Self {
                version: 1,
                mode: JournalMode::Swap,
                op_id: get("op_id").unwrap_or_default().to_string(),
                phase,
                rollback,
                new_gen,
                old_gen,
                safety: nonempty("safety"),
                rules_swap: false,
                rules_phase: RulesPhase::None,
                rules_rollback: None,
                rules_only_phase: RulesOnlyPhase::Prepared,
                settings_ticket: None,
                staged_prefs: None,
                staged_prefs_sha256: None,
            });
        }
        // v2：严格字段集合（缺一不可）。
        const V2_KEYS: [&str; 10] = [
            "version",
            "op_id",
            "phase",
            "rollback",
            "new_gen",
            "old_gen",
            "safety",
            "rules_swap",
            "rules_phase",
            "rules_rollback",
        ];
        for k in kv.keys() {
            if !V2_KEYS.contains(k) {
                return Err(JournalReadError::new("恢复日志未知键", strict_hint));
            }
        }
        for required in V2_KEYS {
            if !kv.contains_key(required) {
                return Err(JournalReadError::new(
                    format!("恢复日志缺 {required}"),
                    strict_hint,
                ));
            }
        }
        let rules_swap = match get("rules_swap") {
            Some("0") => false,
            Some("1") => true,
            _ => {
                return Err(JournalReadError::new(
                    "恢复日志 rules_swap 非法",
                    Some(true),
                ))
            }
        };
        let phase_hint = Some(rules_swap);
        let rules_phase = match get("rules_phase").and_then(RulesPhase::parse) {
            Some(p) => p,
            None => {
                return Err(JournalReadError::new(
                    "恢复日志 rules_phase 非法",
                    phase_hint,
                ))
            }
        };
        let Some(rules_rollback_field) = kv.get("rules_rollback").copied() else {
            return Err(JournalReadError::new(
                "恢复日志缺 rules_rollback",
                Some(rules_swap),
            ));
        };
        if rules_swap {
            if matches!(rules_phase, RulesPhase::None) {
                return Err(JournalReadError::new(
                    "rules_swap=1 需要规则阶段",
                    phase_hint,
                ));
            }
            if rules_rollback_field.is_empty()
                || !validate_restore_rollback_name(rules_rollback_field)
            {
                return Err(JournalReadError::new(
                    "恢复日志 rules_rollback 非法",
                    phase_hint,
                ));
            }
            if (phase == Phase::Committed) != (rules_phase == RulesPhase::Committed) {
                return Err(JournalReadError::new("恢复日志阶段组合非法", phase_hint));
            }
            Ok(Self {
                version,
                mode: JournalMode::Swap,
                op_id: get("op_id").unwrap_or_default().to_string(),
                phase,
                rollback,
                new_gen,
                old_gen,
                safety: nonempty("safety"),
                rules_swap,
                rules_phase,
                rules_rollback: Some(rules_rollback_field.to_string()),
                rules_only_phase: RulesOnlyPhase::Prepared,
                settings_ticket: None,
                staged_prefs: None,
                staged_prefs_sha256: None,
            })
        } else {
            if rules_phase != RulesPhase::None || !rules_rollback_field.is_empty() {
                return Err(JournalReadError::new(
                    "rules_swap=0 不应带规则阶段/回滚名",
                    phase_hint,
                ));
            }
            Ok(Self {
                version,
                mode: JournalMode::Swap,
                op_id: get("op_id").unwrap_or_default().to_string(),
                phase,
                rollback,
                new_gen,
                old_gen,
                safety: nonempty("safety"),
                rules_swap,
                rules_phase: RulesPhase::None,
                rules_rollback: None,
                rules_only_phase: RulesOnlyPhase::Prepared,
                settings_ticket: None,
                staged_prefs: None,
                staged_prefs_sha256: None,
            })
        }
    }
}

fn parse_rules_only_journal(
    kv: &HashMap<&str, &str>,
    _hint: Option<bool>,
) -> Result<Journal, JournalReadError> {
    const KEYS: [&str; 8] = [
        "version",
        "mode",
        "op_id",
        "phase",
        "rules_rollback",
        "settings_ticket",
        "staged_prefs",
        "staged_prefs_sha256",
    ];
    for k in kv.keys() {
        if !KEYS.contains(k) {
            return Err(JournalReadError::new(
                "rules_only 恢复日志含换库/未知键",
                Some(true),
            ));
        }
    }
    for required in KEYS {
        if !kv.contains_key(required) {
            return Err(JournalReadError::new(
                format!("恢复日志缺 {required}"),
                Some(true),
            ));
        }
    }
    let get = |k: &str| kv.get(k).copied().unwrap_or("");
    let phase = RulesOnlyPhase::parse(get("phase"))
        .ok_or_else(|| JournalReadError::new("rules_only 恢复日志阶段非法", Some(true)))?;
    let rollback = get("rules_rollback");
    if !validate_restore_rollback_name(rollback) {
        return Err(JournalReadError::new(
            "恢复日志 rules_rollback 非法",
            Some(true),
        ));
    }
    let settings_ticket = get("settings_ticket");
    let staged_prefs = get("staged_prefs");
    let staged_sha = get("staged_prefs_sha256");
    let all_empty = settings_ticket.is_empty() && staged_prefs.is_empty() && staged_sha.is_empty();
    let all_present =
        !settings_ticket.is_empty() && !staged_prefs.is_empty() && !staged_sha.is_empty();
    if !all_empty && !all_present {
        return Err(JournalReadError::new(
            "rules_only settings 字段不完整",
            Some(true),
        ));
    }
    if all_present {
        if staged_sha.len() != 64
            || !staged_sha
                .bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
        {
            return Err(JournalReadError::new(
                "staged_prefs_sha256 非法",
                Some(true),
            ));
        }
        if staged_prefs
            .chars()
            .any(|c| c == '\n' || c == '\r' || c.is_control())
        {
            return Err(JournalReadError::new("staged_prefs 路径非法", Some(true)));
        }
    }
    match phase {
        RulesOnlyPhase::Prepared | RulesOnlyPhase::Installing => {
            if !all_empty {
                return Err(JournalReadError::new(
                    "prepared/installing 阶段不应带 settings 字段",
                    Some(true),
                ));
            }
        }
        RulesOnlyPhase::RulesDone => {
            if !all_present {
                return Err(JournalReadError::new(
                    "rules_done 阶段缺 settings 票据/摘要",
                    Some(true),
                ));
            }
        }
        RulesOnlyPhase::Committed => {}
    }
    let op_id = get("op_id");
    if !valid_restore_op_id(op_id) {
        return Err(JournalReadError::new(
            "rules_only 恢复日志 op_id 非法",
            Some(true),
        ));
    }
    Ok(Journal {
        version: 3,
        mode: JournalMode::RulesOnly,
        op_id: op_id.to_string(),
        phase: Phase::Prepared,
        rollback: String::new(),
        new_gen: None,
        old_gen: None,
        safety: None,
        rules_swap: true,
        rules_phase: RulesPhase::None,
        rules_rollback: Some(rollback.to_string()),
        rules_only_phase: phase,
        settings_ticket: all_present.then(|| settings_ticket.to_string()),
        staged_prefs: all_present.then(|| staged_prefs.to_string()),
        staged_prefs_sha256: all_present.then(|| staged_sha.to_string()),
    })
}

// ---------- 辅助 ----------

pub(crate) fn new_ticket_id(source_digest: &str, db_digest: &str, now_ms: i64) -> String {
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

pub(crate) fn short(digest: &str) -> String {
    digest.chars().take(16).collect()
}

pub(crate) fn unique_dir(root: &Path, tag: &str) -> Result<PathBuf, StorageError> {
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

pub(crate) fn confirmation_required(msg: &str) -> StorageError {
    StorageError::Invalid(format!("MIGRATION_ERR:confirmation_required: {msg}"))
}

pub(crate) fn preview_changed() -> StorageError {
    StorageError::PreviewChanged
}

/// 目标库当前的 `(fingerprint_v3, target_digest)`（bridge 预检/恢复共用）。
pub fn target_digests(conn: &Connection) -> Result<(String, String), StorageError> {
    Ok((target_fingerprint(conn)?, target_digest(conn)?))
}

/// 预览摘要（hex）：绑定操作、来源摘要、版本、逻辑状态摘要与删除集合。
pub fn preview_digest_for(
    op: &str,
    source_digest: &str,
    schema_version: i32,
    logical_state_digest: &str,
    deleted_ids: &[i64],
) -> String {
    let mut h = Sha256::new();
    h.update(b"rstar-preview-digest-v1");
    let version = schema_version.to_string();
    for part in [op, source_digest, version.as_str(), logical_state_digest] {
        let bytes = part.as_bytes();
        h.update((bytes.len() as u64).to_le_bytes());
        h.update(bytes);
    }
    let ids = deleted_ids
        .iter()
        .map(|v| v.to_string())
        .collect::<Vec<_>>()
        .join(",");
    h.update((ids.len() as u64).to_le_bytes());
    h.update(ids.as_bytes());
    format!("{:x}", h.finalize())
}

/// 确认令牌：服务端生成/校验，绑定操作/来源/预览/目标摘要（不接受孤立 bool）。
pub fn confirm_token_for(
    op: &str,
    source_digest: &str,
    schema_version: i32,
    logical_state_digest: &str,
    deleted_ids: &[i64],
    target_fingerprint: &str,
    target_digest: &str,
) -> String {
    let mut h = Sha256::new();
    h.update(b"rstar-confirm-token-v1");
    let preview = preview_digest_for(
        op,
        source_digest,
        schema_version,
        logical_state_digest,
        deleted_ids,
    );
    let version = schema_version.to_string();
    for part in [
        op,
        source_digest,
        version.as_str(),
        logical_state_digest,
        preview.as_str(),
        target_fingerprint,
        target_digest,
    ] {
        let bytes = part.as_bytes();
        h.update((bytes.len() as u64).to_le_bytes());
        h.update(bytes);
    }
    let ids = deleted_ids
        .iter()
        .map(|v| v.to_string())
        .collect::<Vec<_>>()
        .join(",");
    h.update((ids.len() as u64).to_le_bytes());
    h.update(ids.as_bytes());
    format!("{op}:{:x}", h.finalize())
}

/// 目标指纹 v3：仅流式摘要 `detail_members(detail_id, member_id)` 有序对。
fn target_fingerprint(conn: &Connection) -> Result<String, StorageError> {
    let mut h = Sha256::new();
    h.update(b"rstar-restore-target-v3");
    let has: i64 = conn.query_row(
        "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='detail_members'",
        [],
        |r| r.get(0),
    )?;
    if has > 0 {
        let mut stmt = conn.prepare(
            "SELECT detail_id, member_id FROM detail_members ORDER BY detail_id, member_id",
        )?;
        let mut rows = stmt.query([])?;
        while let Some(row) = rows.next()? {
            let detail_id: i64 = row.get(0)?;
            let member_id: i64 = row.get(1)?;
            h.update(detail_id.to_le_bytes());
            h.update(member_id.to_le_bytes());
        }
    }
    Ok(format!("{:x}", h.finalize()))
}

/// 目标逻辑摘要：明细计数/金额、账户、配置与指纹 v3。
fn target_digest(conn: &Connection) -> Result<String, StorageError> {
    let mut h = Sha256::new();
    h.update(b"rstar-restore-target-digest-v1");
    let version = crate::migrate::current_version(conn)?;
    h.update(version.to_le_bytes());
    let (count, sum): (i64, i64) = conn.query_row(
        "SELECT COUNT(*), COALESCE(SUM(amount_cents), 0) FROM details WHERE deleted = 0",
        [],
        |r| Ok((r.get(0)?, r.get(1)?)),
    )?;
    let books: i64 = conn.query_row("SELECT COUNT(*) FROM books", [], |r| r.get(0))?;
    for v in [count, sum, books] {
        h.update(v.to_le_bytes());
    }
    {
        let mut stmt = conn.prepare(
            "SELECT id, book_id, balance_cents, opening_balance_cents, deleted FROM accounts ORDER BY id",
        )?;
        let mut rows = stmt.query([])?;
        while let Some(row) = rows.next()? {
            for i in 0..5 {
                let v: i64 = row.get(i)?;
                h.update(v.to_le_bytes());
            }
        }
    }
    {
        let mut stmt = conn.prepare("SELECT key, value FROM configs ORDER BY key")?;
        let mut rows = stmt.query([])?;
        while let Some(row) = rows.next()? {
            let key: String = row.get(0)?;
            let value: String = row.get(1)?;
            for text in [key, value] {
                let bytes = text.as_bytes();
                h.update((bytes.len() as u64).to_le_bytes());
                h.update(bytes);
            }
        }
    }
    let fp = target_fingerprint(conn)?;
    h.update(fp.as_bytes());
    Ok(format!("{:x}", h.finalize()))
}

pub(crate) fn file_digest(path: &Path) -> Result<String, StorageError> {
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

pub(crate) fn read_current(photo_root: &Path) -> Result<Option<String>, StorageError> {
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

pub(crate) fn write_current(photo_root: &Path, gen: &str) -> Result<(), StorageError> {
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

pub(crate) fn validate_gen_name(name: &str) -> Result<(), StorageError> {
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

pub(crate) fn copy_dir(src: &Path, dst: &Path) -> Result<(), StorageError> {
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

pub(crate) fn cleanup_prepared(
    photo_root: &Path,
    new_gen: &Path,
    journal: &Path,
    staging: &Path,
    remove_journal: bool,
) {
    // 防御：只删除 photo_root 直接子目录。
    if new_gen.parent() == Some(photo_root) {
        let _ = fs::remove_dir_all(new_gen);
    }
    if remove_journal {
        let _ = fs::remove_file(journal);
    }
    let _ = fs::remove_dir_all(staging);
}

pub(crate) fn restore_connection<F>(slot: &mut Option<Connection>, db_path: &Path, reopen: &F)
where
    F: Fn(&Path) -> Result<Connection, StorageError>,
{
    if db_path.is_file() {
        *slot = reopen(db_path).ok();
    }
}

pub(crate) fn remove_sidecars(db_path: &Path) {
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
    use crate::backup_package::{write_package, PhotoInput, RuleInput};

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
        let conn = crate::testutil::test_open(path).unwrap();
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
        let _ = fs::remove_file(&out);
        let photo_dir = dir.join("photo-inputs");
        fs::create_dir_all(&photo_dir).unwrap();
        let inputs: Vec<PhotoInput> = photos
            .iter()
            .enumerate()
            .map(|(i, (k, b))| {
                let path = photo_dir.join(format!("{i}.bin"));
                fs::write(&path, b).unwrap();
                PhotoInput {
                    key: (*k).to_string(),
                    path,
                }
            })
            .collect();
        write_package(
            b_db,
            &inputs,
            &RuleInput::empty(),
            &out,
            Some(PW),
            1_700_000_500_000,
        )
        .unwrap();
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

    /// 预览后目标 counterparty（detail_members）变化使 v3 指纹失效，且保留用户修改。
    #[test]
    fn ticket_invalidated_by_detail_member_edit() {
        let dir = TempDir::new("ticket_member");
        let (db, photos, safety, mut slot) = setup_a(dir.path());
        let b_db = dir.path().join("b.db");
        make_db(&b_db, 9, 2500, 0);
        let pkg = build_package(dir.path(), &b_db, &[]);
        let preview = inspect_bundle(
            &pkg,
            Some(PW),
            &dir.path().join("stage"),
            slot.as_ref(),
            Some(&dir.path().join("rules")),
            1_700_000_600_000,
        )
        .unwrap();
        {
            let conn = slot.as_ref().unwrap();
            conn.execute(
                "INSERT INTO members(id, book_id, name) VALUES (1, 1, 'member')",
                [],
            )
            .unwrap();
            conn.execute(
                "INSERT INTO detail_members(detail_id, member_id) VALUES (100, 1)",
                [],
            )
            .unwrap();
        }
        let err = commit_restore(
            &mut slot,
            &db,
            &photos,
            Some(&dir.path().join("rules")),
            &safety,
            &preview.ticket,
            1_700_000_700_000,
            reopen,
        )
        .result
        .unwrap_err()
        .to_string();
        assert!(err.contains("preview_changed"), "{err}");
        let conn = reopen(&db).unwrap();
        let member: i64 = conn
            .query_row(
                "SELECT member_id FROM detail_members WHERE detail_id = 100",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(member, 1, "用户刚改的 counterparty 必须保留");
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
            Some(&dir.path().join("rules")),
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
            Some(&dir.path().join("rules")),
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
            Some(&dir.path().join("rules")),
            &safety,
            &preview.ticket,
            1_700_000_700_000,
            reopen,
        )
        .result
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
            Some(&dir.path().join("rules")),
            &safety,
            &preview.ticket,
            1_700_000_800_000,
            reopen
        )
        .result
        .is_err());
        // 再次启动无待恢复日志
        assert!(
            !recover_pending_restore(&db, &photos, Some(&dir.path().join("rules")), reopen)
                .unwrap()
        );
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
            Some(&dir.path().join("rules")),
            1
        )
        .is_err());

        let preview = inspect_bundle(
            &pkg,
            Some(PW),
            &dir.path().join("stage"),
            slot.as_ref(),
            Some(&dir.path().join("rules")),
            2,
        )
        .unwrap();
        cancel_restore(&preview.ticket).unwrap();
        assert!(commit_restore(
            &mut slot,
            &db,
            &photos,
            Some(&dir.path().join("rules")),
            &dir.path().join("safety"),
            &preview.ticket,
            3,
            reopen
        )
        .result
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
            Some(&dir.path().join("rules")),
            1_700_000_600_000,
        )
        .unwrap();
        let err = commit_restore_inner(
            &mut slot,
            &db,
            &photos,
            Some(&dir.path().join("rules")),
            &safety,
            &preview.ticket,
            1_700_000_700_000,
            &reopen,
            Some(FailPoint::DbSwap),
        )
        .result
        .unwrap_err();
        assert!(err.to_string().contains("TEST_CRASH"));
        // 模拟进程退出：连接消失，只剩磁盘状态。
        drop(slot);
        assert!(
            recover_pending_restore(&db, &photos, Some(&dir.path().join("rules")), reopen).unwrap()
        );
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
        let preview = inspect_bundle(
            &pkg,
            Some(PW),
            &dir.path().join("stage"),
            slot.as_ref(),
            Some(&dir.path().join("rules")),
            10,
        )
        .unwrap();
        let err = commit_restore_inner(
            &mut slot,
            &db,
            &photos,
            Some(&dir.path().join("rules")),
            &safety,
            &preview.ticket,
            11,
            &reopen,
            Some(FailPoint::Prepare),
        )
        .result
        .unwrap_err();
        assert!(err.to_string().contains("TEST_CRASH"));
        // 崩溃点保留了新代（尚未切换 CURRENT）；重放应删除半套新代。
        assert!(fs::read_dir(&photos).unwrap().count() >= 3);
        drop(slot);
        assert!(
            recover_pending_restore(&db, &photos, Some(&dir.path().join("rules")), reopen).unwrap()
        );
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
        let preview = inspect_bundle(
            &pkg,
            Some(PW),
            &dir.path().join("stage"),
            slot.as_ref(),
            Some(&dir.path().join("rules")),
            40,
        )
        .unwrap();
        let err = commit_restore(
            &mut slot,
            &db,
            &photos,
            Some(&dir.path().join("rules")),
            &safety,
            &preview.ticket,
            41,
            reopen,
        )
        .result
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
        let preview = inspect_bundle(
            &pkg,
            Some(PW),
            &dir.path().join("stage"),
            slot.as_ref(),
            Some(&dir.path().join("rules")),
            50,
        )
        .unwrap();
        assert_eq!(preview.photo_count, 100);
        let out = commit_restore(
            &mut slot,
            &db,
            &photos,
            Some(&dir.path().join("rules")),
            &safety,
            &preview.ticket,
            51,
            reopen,
        )
        .result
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
        let preview = inspect_bundle(
            &pkg,
            Some(PW),
            &dir.path().join("stage"),
            slot.as_ref(),
            Some(&dir.path().join("rules")),
            30,
        )
        .unwrap();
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
            Some(&dir.path().join("rules")),
            &safety,
            &preview.ticket,
            31,
            reopen_fail,
        )
        .result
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
        let preview = inspect_bundle(
            &pkg,
            Some(PW),
            &dir.path().join("stage"),
            slot.as_ref(),
            Some(&dir.path().join("rules")),
            20,
        )
        .unwrap();
        commit_restore(
            &mut slot,
            &db,
            &photos,
            Some(&dir.path().join("rules")),
            &safety,
            &preview.ticket,
            21,
            reopen,
        )
        .result
        .unwrap();
        // 手工重建“已提交但未清理”的日志状态：rollback/旧代已删，日志残留。
        let op = "committed-test";
        let journal = Journal {
            version: 3,
            mode: JournalMode::Swap,
            op_id: op.into(),
            phase: Phase::Committed,
            rollback: format!(".ledger.db.rollback-{op}"),
            new_gen: read_current(&photos).unwrap(),
            old_gen: None,
            safety: None,
            rules_swap: false,
            rules_phase: RulesPhase::None,
            rules_rollback: None,
            rules_only_phase: RulesOnlyPhase::Prepared,
            settings_ticket: None,
            staged_prefs: None,
            staged_prefs_sha256: None,
        };
        journal
            .write(&db.parent().unwrap().join(JOURNAL_FILE))
            .unwrap();
        drop(slot);
        assert!(
            recover_pending_restore(&db, &photos, Some(&dir.path().join("rules")), reopen).unwrap()
        );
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
            conn.execute_batch(
                "INSERT OR REPLACE INTO configs(key, value) VALUES ('network_enabled', '0');
                 INSERT OR REPLACE INTO configs(key, value) VALUES ('backup_last_ms', '111');
                 INSERT OR REPLACE INTO configs(key, value) VALUES ('alipan_auto', 'local-auto');",
            )
            .unwrap();
        }
        let b_db = dir.path().join("b.db");
        make_db(&b_db, 9, 2500, 0);
        {
            let conn = Connection::open(&b_db).unwrap();
            conn.execute_batch(
                "INSERT OR REPLACE INTO configs(key, value) VALUES ('network_enabled', '1');
                 INSERT OR REPLACE INTO configs(key, value) VALUES ('backup_last_ms', '999');
                 INSERT OR REPLACE INTO configs(key, value) VALUES ('alipan_auto', '1');",
            )
            .unwrap();
        }
        let pkg = build_package(dir.path(), &b_db, &[]);
        let preview = inspect_bundle(
            &pkg,
            Some(PW),
            &dir.path().join("stage"),
            slot.as_ref(),
            Some(&dir.path().join("rules")),
            40,
        )
        .unwrap();
        // 首次 reopen 发生在换库 rename 后、函数尾部幂等复核前：此时候选库必须
        // 已带本机排除值，崩溃窗口内落盘的也不会是包内凭据/隐私开关。
        let probe_reopen = |path: &Path| -> Result<Connection, StorageError> {
            {
                let probe = Connection::open_with_flags(path, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
                let read = |key: &str| -> Option<String> {
                    probe
                        .query_row("SELECT value FROM configs WHERE key = ?1", [key], |r| {
                            r.get(0)
                        })
                        .ok()
                };
                assert_eq!(read("network_enabled").as_deref(), Some("0"));
                assert_eq!(
                    read("alipan_token_bundle").as_deref(),
                    Some("{\"refresh\":\"LOCAL_BUNDLE\"}")
                );
            }
            reopen(path)
        };
        commit_restore(
            &mut slot,
            &db,
            &photos,
            Some(&dir.path().join("rules")),
            &safety,
            &preview.ticket,
            41,
            probe_reopen,
        )
        .result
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
        let local_only = |key: &str| -> Option<String> {
            conn.query_row("SELECT value FROM configs WHERE key = ?1", [key], |r| {
                r.get(0)
            })
            .ok()
        };
        assert_eq!(local_only("network_enabled").as_deref(), Some("0"));
        assert_eq!(local_only("backup_last_ms").as_deref(), Some("111"));
        assert_eq!(local_only("alipan_auto").as_deref(), Some("1"));
    }

    #[test]
    fn rstar_v10_preview_warns_migration_to_v12() {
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
            Some(&dir.path().join("rules")),
            1_700_000_600_000,
        )
        .unwrap();
        assert_eq!(preview.schema_version, 10);
        assert!(
            preview
                .warnings
                .iter()
                .any(|w| w.contains("v10") && w.contains("v13")),
            "v10 包预览应提示迁移 v13：{:?}",
            preview.warnings
        );
    }

    use std::collections::BTreeMap;
    use std::io::BufWriter;
    use zip::write::SimpleFileOptions;
    use zip::{AesMode, CompressionMethod, ZipWriter};

    fn sub_name(ch: char) -> String {
        format!("{}.json", std::iter::repeat_n(ch, 64).collect::<String>())
    }

    fn managed_files(root: &Path) -> BTreeMap<String, Vec<u8>> {
        let mut out = BTreeMap::new();
        if let Ok(b) = fs::read(root.join("auto_overrides.ini")) {
            out.insert("auto_overrides.ini".to_string(), b);
        }
        if let Ok(rd) = fs::read_dir(root.join("subscriptions")) {
            for e in rd.flatten() {
                let name = e.file_name().to_string_lossy().to_string();
                if backup_package::is_valid_subscription_file_name(&name) {
                    if let Ok(b) = fs::read(e.path()) {
                        out.insert(format!("subscriptions/{name}"), b);
                    }
                }
            }
        }
        out
    }

    fn make_rules(root: &Path, ov: Option<&[u8]>, subs: &[(&str, &[u8])]) {
        fs::create_dir_all(root).unwrap();
        if let Some(b) = ov {
            fs::write(root.join("auto_overrides.ini"), b).unwrap();
        }
        if !subs.is_empty() {
            fs::create_dir_all(root.join("subscriptions")).unwrap();
            for (n, b) in subs {
                fs::write(root.join("subscriptions").join(n), b).unwrap();
            }
        }
    }

    fn rules_package(
        dir: &Path,
        name: &str,
        b_db: &Path,
        ov: Option<&[u8]>,
        subs: &[(&str, &[u8])],
    ) -> PathBuf {
        let out = dir.join(name);
        let _ = fs::remove_file(&out);
        let input_dir = dir.join(format!("{name}.inputs"));
        fs::create_dir_all(input_dir.join("subs")).unwrap();
        let override_path = ov.map(|bytes| {
            let path = input_dir.join("auto_overrides.ini");
            fs::write(&path, bytes).unwrap();
            path
        });
        let inputs: Vec<backup_package::RuleSubscriptionInput> = subs
            .iter()
            .map(|(n, b)| {
                let path = input_dir.join("subs").join(n);
                fs::write(&path, b).unwrap();
                backup_package::RuleSubscriptionInput {
                    file_name: (*n).to_string(),
                    path,
                }
            })
            .collect();
        let input = backup_package::RuleInput {
            override_path,
            subscriptions: inputs,
        };
        write_package(b_db, &[], &input, &out, Some(PW), 1_700_000_500_000).unwrap();
        out
    }

    fn legacy_package(b_db: &Path, out: &Path, version: u32) {
        let db_bytes = fs::read(b_db).unwrap();
        let sha = format!("{:x}", Sha256::digest(&db_bytes));
        let enc = if version == 2 {
            "encryption=none\n"
        } else {
            ""
        };
        let text = format!(
            "rstar-backup\nversion={version}\n{enc}created_ms=1\ndb_entry=db.sqlite\n\
             db_size={}\ndb_sha256={sha}\nphoto_count=0\n",
            db_bytes.len()
        );
        let f = File::create(out).unwrap();
        let mut w = ZipWriter::new(BufWriter::new(f));
        let plain = || SimpleFileOptions::default().compression_method(CompressionMethod::Deflated);
        let enc_opts = || {
            SimpleFileOptions::default()
                .compression_method(CompressionMethod::Deflated)
                .with_aes_encryption(AesMode::Aes256, PW)
        };
        if version == 1 {
            w.start_file(MANIFEST_ENTRY, enc_opts()).unwrap();
            w.write_all(text.as_bytes()).unwrap();
            w.start_file(DB_ENTRY, enc_opts()).unwrap();
            w.write_all(&db_bytes).unwrap();
        } else {
            w.start_file(MANIFEST_ENTRY, plain()).unwrap();
            w.write_all(text.as_bytes()).unwrap();
            w.start_file(DB_ENTRY, plain()).unwrap();
            w.write_all(&db_bytes).unwrap();
        }
        w.finish().unwrap();
    }

    const MANIFEST_ENTRY: &str = "manifest.txt";
    const DB_ENTRY: &str = "db.sqlite";

    fn rollback_dirs(root: &Path) -> Vec<PathBuf> {
        fs::read_dir(root)
            .unwrap()
            .flatten()
            .map(|e| e.path())
            .filter(|p| {
                p.file_name()
                    .and_then(|n| n.to_str())
                    .is_some_and(|n| n.starts_with(RESTORE_ROLLBACK_PREFIX))
            })
            .collect()
    }

    fn new_watched_snapshot(root: &Path, content: &str) {
        fs::create_dir_all(root).unwrap();
        fs::write(root.join(RULES_SNAPSHOT_FILE), content).unwrap();
    }

    #[test]
    fn rules_v3_commit_replaces_managed_set_and_keeps_unknown() {
        let dir = TempDir::new("rules_commit");
        let (db, photos, safety, mut slot) = setup_a(dir.path());
        let root = dir.path().join("rules");
        let old_sub = sub_name('a');
        make_rules(&root, Some(b"old-override"), &[(&old_sub, b"old-sub")]);
        fs::write(root.join("keep.me"), b"unknown-top").unwrap();
        fs::write(
            root.join("subscriptions").join("unknown.tmp"),
            b"unknown-sub",
        )
        .unwrap();
        new_watched_snapshot(&root, "schema=1\nversion=1\nwatch=old\n");

        let b_db = dir.path().join("b.db");
        make_db(&b_db, 9, 2500, 0);
        let new_sub = sub_name('b');
        let pkg = rules_package(
            dir.path(),
            "rules.rstar",
            &b_db,
            Some(b"new-override"),
            &[(&new_sub, b"new-sub")],
        );
        let preview = inspect_bundle(
            &pkg,
            Some(PW),
            &dir.path().join("stage"),
            slot.as_ref(),
            Some(&root),
            1_700_000_600_000,
        )
        .unwrap();
        assert_eq!(preview.format_version, 3);
        assert!(preview.rules_in_backup);
        assert!(preview.rule_override_present);
        assert_eq!(preview.rule_subscription_count, 1);
        assert_eq!(preview.rules_restore_mode, RuleRestoreMode::Replace);

        let attempt = commit_restore(
            &mut slot,
            &db,
            &photos,
            Some(&root),
            &safety,
            &preview.ticket,
            1_700_000_700_000,
            reopen,
        );
        assert_eq!(attempt.rules_outcome, RulesRestoreOutcome::Committed);
        let out = attempt.result.unwrap();
        assert_eq!(out.format_version, 3);
        assert!(out.rules_in_backup);
        assert!(out.rule_override_present);
        assert_eq!(out.rule_subscription_count, 1);
        let safety_rules = out.rules_safety_copy.unwrap();
        assert!(safety_rules.is_dir());
        assert_eq!(
            fs::read(safety_rules.join("auto_overrides.ini")).unwrap(),
            b"old-override"
        );
        assert_eq!(fs::read(safety_rules.join(&old_sub)).unwrap(), b"old-sub");
        assert!(safety_rules.join("meta.json").is_file());

        let live = managed_files(&root);
        assert_eq!(
            live.get("auto_overrides.ini").map(Vec::as_slice),
            Some(&b"new-override"[..])
        );
        assert_eq!(
            live.get(&format!("subscriptions/{new_sub}"))
                .map(Vec::as_slice),
            Some(&b"new-sub"[..])
        );
        assert!(!root.join("subscriptions").join(&old_sub).exists());
        assert_eq!(fs::read(root.join("keep.me")).unwrap(), b"unknown-top");
        assert_eq!(
            fs::read(root.join("subscriptions").join("unknown.tmp")).unwrap(),
            b"unknown-sub"
        );
        assert!(!root.join(RULES_SNAPSHOT_FILE).exists(), "旧快照必须移出");
        assert!(!db.parent().unwrap().join(JOURNAL_FILE).exists());
        assert!(rollback_dirs(&root).is_empty());

        // 安全副本唯一后缀：预占 base 目录后使用 -1
        let base = safety.join("rstar-before-restore-1700000900000-rules");
        fs::create_dir_all(&base).unwrap();
        let b_db2 = dir.path().join("b2.db");
        make_db(&b_db2, 10, 3000, 0);
        let pkg2 = rules_package(
            dir.path(),
            "rules2.rstar",
            &b_db2,
            Some(b"newer"),
            &[(&new_sub, b"newer-sub")],
        );
        let preview2 = inspect_bundle(
            &pkg2,
            Some(PW),
            &dir.path().join("stage2"),
            slot.as_ref(),
            Some(&root),
            1_700_000_800_000,
        )
        .unwrap();
        let attempt2 = commit_restore(
            &mut slot,
            &db,
            &photos,
            Some(&root),
            &safety,
            &preview2.ticket,
            1_700_000_900_000,
            reopen,
        );
        assert_eq!(attempt2.rules_outcome, RulesRestoreOutcome::Committed);
        let out2 = attempt2.result.unwrap();
        let safety2 = out2.rules_safety_copy.unwrap();
        assert_eq!(
            safety2.file_name().and_then(|n| n.to_str()),
            Some("rstar-before-restore-1700000900000-rules-1")
        );
    }

    #[test]
    fn rules_commit_crash_matrix_and_prepare_failure() {
        // AfterPrepare / AfterDbSwap：live 规则未触碰
        for (fail, expected) in [
            (FailPoint::Prepare, RulesRestoreOutcome::NotChanged),
            (FailPoint::DbSwap, RulesRestoreOutcome::NotChanged),
        ] {
            let dir = TempDir::new("rules_crash_pre");
            let (db, photos, safety, mut slot) = setup_a(dir.path());
            let root = dir.path().join("rules");
            make_rules(&root, Some(b"old"), &[(&sub_name('a'), b"old-sub")]);
            new_watched_snapshot(&root, "old-snapshot");
            let old = managed_files(&root);
            let b_db = dir.path().join("b.db");
            make_db(&b_db, 9, 2500, 0);
            let pkg = rules_package(
                dir.path(),
                "rules.rstar",
                &b_db,
                Some(b"new"),
                &[(&sub_name('b'), b"new-sub")],
            );
            let preview = inspect_bundle(
                &pkg,
                Some(PW),
                &dir.path().join("stage"),
                slot.as_ref(),
                Some(&root),
                1_700_000_600_000,
            )
            .unwrap();
            let attempt = commit_restore_inner(
                &mut slot,
                &db,
                &photos,
                Some(&root),
                &safety,
                &preview.ticket,
                1_700_000_700_000,
                &reopen,
                Some(fail),
            );
            assert_eq!(attempt.rules_outcome, expected);
            assert!(attempt
                .result
                .unwrap_err()
                .to_string()
                .contains("TEST_CRASH"));
            assert_eq!(managed_files(&root), old);
            assert_eq!(
                fs::read_to_string(root.join(RULES_SNAPSHOT_FILE)).unwrap(),
                "old-snapshot"
            );
            drop(slot);
            let rec = recover_pending_restore_status(&db, &photos, Some(&root), reopen).unwrap();
            assert_eq!(rec.rules_outcome, RulesRestoreOutcome::NotChanged);
            assert!(!rec.rescue_blocked);
            assert_eq!(managed_files(&root), old);
            assert_eq!(
                fs::read_to_string(root.join(RULES_SNAPSHOT_FILE)).unwrap(),
                "old-snapshot"
            );
            assert!(!rollback_incomplete_marker_present(&root));
            assert!(!db.parent().unwrap().join(JOURNAL_FILE).exists());
            let conn = reopen(&db).unwrap();
            let book: i64 = conn
                .query_row("SELECT id FROM books", [], |r| r.get(0))
                .unwrap();
            assert_eq!(book, 1);
            assert_eq!(read_current(&photos).unwrap().as_deref(), Some("gen-old"));
        }

        // AfterRulesSwap：live 已换新，启动按 meta 回滚到旧组
        let dir = TempDir::new("rules_crash_swap");
        let (db, photos, safety, mut slot) = setup_a(dir.path());
        let root = dir.path().join("rules");
        let old_sub = sub_name('a');
        make_rules(&root, Some(b"old"), &[(&old_sub, b"old-sub")]);
        new_watched_snapshot(&root, "old-snapshot");
        let old = managed_files(&root);
        let b_db = dir.path().join("b.db");
        make_db(&b_db, 9, 2500, 0);
        let new_sub = sub_name('b');
        let pkg = rules_package(
            dir.path(),
            "rules.rstar",
            &b_db,
            Some(b"new"),
            &[(&new_sub, b"new-sub")],
        );
        let preview = inspect_bundle(
            &pkg,
            Some(PW),
            &dir.path().join("stage"),
            slot.as_ref(),
            Some(&root),
            1_700_000_600_000,
        )
        .unwrap();
        let attempt = commit_restore_inner(
            &mut slot,
            &db,
            &photos,
            Some(&root),
            &safety,
            &preview.ticket,
            1_700_000_700_000,
            &reopen,
            Some(FailPoint::RulesSwap),
        );
        assert_eq!(
            attempt.rules_outcome,
            RulesRestoreOutcome::RollbackIncomplete
        );
        assert!(attempt
            .result
            .unwrap_err()
            .to_string()
            .contains("TEST_CRASH"));
        // live 已是新组
        assert_eq!(
            managed_files(&root)
                .get("auto_overrides.ini")
                .map(Vec::as_slice),
            Some(&b"new"[..])
        );
        drop(slot);
        let rec = recover_pending_restore_status(&db, &photos, Some(&root), reopen).unwrap();
        assert_eq!(rec.rules_outcome, RulesRestoreOutcome::RolledBack);
        assert!(!rec.rescue_blocked);
        assert_eq!(managed_files(&root), old);
        assert!(!root.join(RULES_SNAPSHOT_FILE).exists());
        assert!(!rollback_incomplete_marker_present(&root));
        assert!(rollback_dirs(&root).is_empty());
        assert!(!db.parent().unwrap().join(JOURNAL_FILE).exists());
        let conn = reopen(&db).unwrap();
        let book: i64 = conn
            .query_row("SELECT id FROM books", [], |r| r.get(0))
            .unwrap();
        assert_eq!(book, 1);
        assert_eq!(read_current(&photos).unwrap().as_deref(), Some("gen-old"));

        // prepare 失败：live 路径不是普通文件 → NotChanged，不写 journal/marker/staging
        let dir = TempDir::new("rules_prep_fail");
        let (db, photos, safety, mut slot) = setup_a(dir.path());
        let root = dir.path().join("rules");
        fs::create_dir_all(root.join("auto_overrides.ini")).unwrap();
        new_watched_snapshot(&root, "keep-snapshot");
        let b_db = dir.path().join("b.db");
        make_db(&b_db, 9, 2500, 0);
        let pkg = rules_package(dir.path(), "rules.rstar", &b_db, Some(b"new"), &[]);
        let preview = inspect_bundle(
            &pkg,
            Some(PW),
            &dir.path().join("stage"),
            slot.as_ref(),
            Some(&root),
            1_700_000_600_000,
        )
        .unwrap();
        let attempt = commit_restore(
            &mut slot,
            &db,
            &photos,
            Some(&root),
            &safety,
            &preview.ticket,
            1_700_000_700_000,
            reopen,
        );
        assert_eq!(attempt.rules_outcome, RulesRestoreOutcome::NotChanged);
        let err = attempt.result.unwrap_err().to_string();
        assert!(err.contains("rules_backup_entry_invalid"), "{err}");
        assert!(root.join("auto_overrides.ini").is_dir());
        assert_eq!(
            fs::read_to_string(root.join(RULES_SNAPSHOT_FILE)).unwrap(),
            "keep-snapshot"
        );
        assert!(!db.parent().unwrap().join(JOURNAL_FILE).exists());
        assert!(!rollback_incomplete_marker_present(&root));
        let conn = reopen(&db).unwrap();
        let book: i64 = conn
            .query_row("SELECT id FROM books", [], |r| r.get(0))
            .unwrap();
        assert_eq!(book, 1);
    }

    #[test]
    fn rules_rollback_variants_and_validation_before_delete() {
        // 旧组为空 / 仅 override / 仅订阅
        type OldRules<'a> = (Option<&'a [u8]>, Vec<(&'a str, &'a [u8])>);
        let variants: Vec<OldRules<'_>> = vec![
            (None, vec![]),
            (Some(b"only-old"), vec![]),
            (None, vec![("a", b"only-old-sub".as_slice())]),
        ];
        for (old_ov, old_subs) in variants {
            let dir = TempDir::new("rules_rb_var");
            let (db, photos, safety, mut slot) = setup_a(dir.path());
            let root = dir.path().join("rules");
            let old_names: Vec<String> = old_subs
                .iter()
                .map(|(c, _)| sub_name(c.chars().next().unwrap()))
                .collect();
            let owned: Vec<(String, Vec<u8>)> = old_subs
                .iter()
                .enumerate()
                .map(|(i, (_, b))| (old_names[i].clone(), b.to_vec()))
                .collect();
            let sub_refs: Vec<(&str, &[u8])> = owned
                .iter()
                .map(|(n, b)| (n.as_str(), b.as_slice()))
                .collect();
            make_rules(&root, old_ov, &sub_refs);
            let old = managed_files(&root);
            let b_db = dir.path().join("b.db");
            make_db(&b_db, 9, 2500, 0);
            let pkg = rules_package(
                dir.path(),
                "rules.rstar",
                &b_db,
                Some(b"new"),
                &[(&sub_name('c'), b"new-sub")],
            );
            let preview = inspect_bundle(
                &pkg,
                Some(PW),
                &dir.path().join("stage"),
                slot.as_ref(),
                Some(&root),
                1_700_000_600_000,
            )
            .unwrap();
            let _ = commit_restore_inner(
                &mut slot,
                &db,
                &photos,
                Some(&root),
                &safety,
                &preview.ticket,
                1_700_000_700_000,
                &reopen,
                Some(FailPoint::RulesSwap),
            );
            drop(slot);
            let rec = recover_pending_restore_status(&db, &photos, Some(&root), reopen).unwrap();
            assert_eq!(rec.rules_outcome, RulesRestoreOutcome::RolledBack);
            assert_eq!(managed_files(&root), old);
            assert!(!rollback_incomplete_marker_present(&root));
        }

        // 验证先于删除 live：meta 缺失 / 副本被篡改 / 订阅副本缺失 → marker 且 live 新组不动
        for tamper in 0..3 {
            let dir = TempDir::new("rules_rb_bad");
            let (db, photos, safety, mut slot) = setup_a(dir.path());
            let root = dir.path().join("rules");
            let old_sub = sub_name('a');
            make_rules(&root, Some(b"old"), &[(&old_sub, b"old-sub")]);
            new_watched_snapshot(&root, "old-snapshot");
            let b_db = dir.path().join("b.db");
            make_db(&b_db, 9, 2500, 0);
            let pkg = rules_package(
                dir.path(),
                "rules.rstar",
                &b_db,
                Some(b"new"),
                &[(&sub_name('b'), b"new-sub")],
            );
            let preview = inspect_bundle(
                &pkg,
                Some(PW),
                &dir.path().join("stage"),
                slot.as_ref(),
                Some(&root),
                1_700_000_600_000,
            )
            .unwrap();
            let _ = commit_restore_inner(
                &mut slot,
                &db,
                &photos,
                Some(&root),
                &safety,
                &preview.ticket,
                1_700_000_700_000,
                &reopen,
                Some(FailPoint::RulesSwap),
            );
            drop(slot);
            let new_live = managed_files(&root);
            let rbs = rollback_dirs(&root);
            assert_eq!(rbs.len(), 1);
            let rb = &rbs[0];
            match tamper {
                0 => fs::remove_file(rb.join(ROLLBACK_META_FILE)).unwrap(),
                1 => fs::write(rb.join("auto_overrides.ini"), b"tampered-old").unwrap(),
                _ => fs::remove_file(rb.join(&old_sub)).unwrap(),
            }
            let err =
                recover_pending_restore_status(&db, &photos, Some(&root), reopen).unwrap_err();
            assert!(err.to_string().contains("rollback_incomplete"), "{err}");
            assert!(rollback_incomplete_marker_present(&root));
            assert_eq!(managed_files(&root), new_live, "校验失败前不得删除 live");
            assert_eq!(rollback_dirs(&root).len(), 1);
            assert!(db.parent().unwrap().join(JOURNAL_FILE).exists());
            assert!(!root.join(RULES_SNAPSHOT_FILE).exists());
        }
    }

    #[test]
    fn rules_target_changed_and_rules_root_required() {
        let dir = TempDir::new("rules_target");
        let (db, photos, safety, mut slot) = setup_a(dir.path());
        let root = dir.path().join("rules");
        make_rules(&root, Some(b"old1"), &[]);
        new_watched_snapshot(&root, "snap-keep");
        let b_db = dir.path().join("b.db");
        make_db(&b_db, 9, 2500, 0);
        let pkg = rules_package(dir.path(), "rules.rstar", &b_db, Some(b"new"), &[]);
        let preview = inspect_bundle(
            &pkg,
            Some(PW),
            &dir.path().join("stage"),
            slot.as_ref(),
            Some(&root),
            1_700_000_600_000,
        )
        .unwrap();
        // 同长度内容变化也改变指纹
        fs::write(root.join("auto_overrides.ini"), b"OLD1").unwrap();
        let attempt = commit_restore(
            &mut slot,
            &db,
            &photos,
            Some(&root),
            &safety,
            &preview.ticket,
            1_700_000_700_000,
            reopen,
        );
        assert_eq!(attempt.rules_outcome, RulesRestoreOutcome::NotChanged);
        let err = attempt.result.unwrap_err().to_string();
        assert!(err.contains("rules_target_changed"), "{err}");
        assert_eq!(fs::read(root.join("auto_overrides.ini")).unwrap(), b"OLD1");
        assert_eq!(
            fs::read_to_string(root.join(RULES_SNAPSHOT_FILE)).unwrap(),
            "snap-keep"
        );
        assert!(!db.parent().unwrap().join(JOURNAL_FILE).exists());
        let conn = reopen(&db).unwrap();
        let book: i64 = conn
            .query_row("SELECT id FROM books", [], |r| r.get(0))
            .unwrap();
        assert_eq!(book, 1);

        // 新增/删除受管文件也改变指纹
        for mutate in 0..2 {
            let p2 = inspect_bundle(
                &pkg,
                Some(PW),
                &dir.path().join(format!("stage-{mutate}")),
                slot.as_ref(),
                Some(&root),
                1_700_000_600_000 + i64::from(mutate),
            )
            .unwrap();
            if mutate == 0 {
                fs::create_dir_all(root.join("subscriptions")).unwrap();
                fs::write(root.join("subscriptions").join(sub_name('c')), b"x").unwrap();
            } else {
                fs::remove_file(root.join("auto_overrides.ini")).unwrap();
            }
            let a2 = commit_restore(
                &mut slot,
                &db,
                &photos,
                Some(&root),
                &safety,
                &p2.ticket,
                1_700_000_700_000 + i64::from(mutate),
                reopen,
            );
            assert_eq!(a2.rules_outcome, RulesRestoreOutcome::NotChanged);
            assert!(a2
                .result
                .unwrap_err()
                .to_string()
                .contains("rules_target_changed"));
        }

        // v3 必须提供 rules_root：预检与提交都拒绝
        let pkg3 = rules_package(dir.path(), "rules3.rstar", &b_db, Some(b"new"), &[]);
        let err = inspect_bundle(
            &pkg3,
            Some(PW),
            &dir.path().join("stage-no-root"),
            slot.as_ref(),
            None,
            1_700_000_600_000,
        )
        .unwrap_err()
        .to_string();
        assert!(err.contains("rules_root_required"), "{err}");
        let staging_root = dir.path().join("stage-no-root");
        assert!(
            fs::read_dir(&staging_root)
                .map(|mut r| r.next().is_none())
                .unwrap_or(true),
            "失败的暂存必须清理"
        );
        let p3 = inspect_bundle(
            &pkg3,
            Some(PW),
            &dir.path().join("stage-ok"),
            slot.as_ref(),
            Some(&root),
            1_700_000_600_000,
        )
        .unwrap();
        let before = managed_files(&root);
        let a3 = commit_restore(
            &mut slot,
            &db,
            &photos,
            None,
            &safety,
            &p3.ticket,
            1_700_000_700_000,
            reopen,
        );
        assert_eq!(a3.rules_outcome, RulesRestoreOutcome::NotChanged);
        assert!(a3
            .result
            .unwrap_err()
            .to_string()
            .contains("rules_root_required"));
        assert_eq!(managed_files(&root), before);
        // 票据已消费
        let again = commit_restore(
            &mut slot,
            &db,
            &photos,
            Some(&root),
            &safety,
            &p3.ticket,
            1_700_000_700_001,
            reopen,
        );
        assert_eq!(again.rules_outcome, RulesRestoreOutcome::NotApplicable);
        assert!(again.result.is_err());
    }

    #[test]
    fn legacy_v1_v2_keep_local_rules_untouched() {
        for version in [1u32, 2] {
            let dir = TempDir::new("legacy_rules");
            let (db, photos, safety, mut slot) = setup_a(dir.path());
            let root = dir.path().join("rules");
            make_rules(
                &root,
                Some(b"local-override"),
                &[(&sub_name('a'), b"local-sub")],
            );
            fs::write(root.join("local.tmp"), b"keep").unwrap();
            new_watched_snapshot(&root, "local-snapshot");
            let before = managed_files(&root);
            let b_db = dir.path().join("b.db");
            make_db(&b_db, 9, 2500, 0);
            let pkg = dir.path().join(format!("legacy-v{version}.rstar"));
            legacy_package(&b_db, &pkg, version);
            let password = if version == 1 { Some(PW) } else { None };
            let preview = inspect_bundle(
                &pkg,
                password,
                &dir.path().join("stage"),
                slot.as_ref(),
                Some(&root),
                1_700_000_600_000,
            )
            .unwrap();
            assert_eq!(preview.format_version, version);
            assert!(!preview.rules_in_backup);
            assert!(!preview.rule_override_present);
            assert_eq!(preview.rule_subscription_count, 0);
            assert_eq!(preview.rules_restore_mode, RuleRestoreMode::KeepLocalLegacy);
            let attempt = commit_restore(
                &mut slot,
                &db,
                &photos,
                Some(&root),
                &safety,
                &preview.ticket,
                1_700_000_700_000,
                reopen,
            );
            assert_eq!(attempt.rules_outcome, RulesRestoreOutcome::NotApplicable);
            let out = attempt.result.unwrap();
            assert_eq!(out.format_version, version);
            assert!(!out.rules_in_backup);
            assert!(!out.rule_override_present);
            assert_eq!(out.rule_subscription_count, 0);
            assert!(out.rules_safety_copy.is_none());
            assert_eq!(managed_files(&root), before);
            assert_eq!(fs::read(root.join("local.tmp")).unwrap(), b"keep");
            assert_eq!(
                fs::read_to_string(root.join(RULES_SNAPSHOT_FILE)).unwrap(),
                "local-snapshot"
            );
            assert!(rollback_dirs(&root).is_empty());
            let conn = reopen(&db).unwrap();
            let book: i64 = conn
                .query_row("SELECT id FROM books", [], |r| r.get(0))
                .unwrap();
            assert_eq!(book, 9);
        }
    }

    fn journal_text(
        version: u32,
        rules_swap: Option<&str>,
        rules_phase: Option<&str>,
        rules_rollback: Option<&str>,
        phase: &str,
    ) -> String {
        let mut s = format!(
            "rstar-restore-journal\nversion={version}\nop_id=op1\nphase={phase}\n\
             rollback=.ledger.db.rollback-op1\nnew_gen=gen-1\nold_gen=gen-0\nsafety=\n"
        );
        if let Some(v) = rules_swap {
            s.push_str(&format!("rules_swap={v}\n"));
        }
        if let Some(v) = rules_phase {
            s.push_str(&format!("rules_phase={v}\n"));
        }
        if let Some(v) = rules_rollback {
            s.push_str(&format!("rules_rollback={v}\n"));
        }
        s
    }

    #[test]
    fn journal_v2_validation_and_v1_compat() {
        let dir = TempDir::new("journal_parse");
        let path = dir.path().join("j.txt");
        // v2 合法（两条路径）
        let j = Journal {
            version: 3,
            mode: JournalMode::Swap,
            op_id: "op1".into(),
            phase: Phase::Prepared,
            rollback: ".ledger.db.rollback-op1".into(),
            new_gen: Some("gen-1".into()),
            old_gen: Some("gen-0".into()),
            safety: None,
            rules_swap: true,
            rules_phase: RulesPhase::OldSnapshotReady,
            rules_rollback: Some(".restore-rollback-op1".into()),
            rules_only_phase: RulesOnlyPhase::Prepared,
            settings_ticket: None,
            staged_prefs: None,
            staged_prefs_sha256: None,
        };
        j.write(&path).unwrap();
        let r = Journal::read(&path).unwrap();
        assert!(r.rules_swap);
        assert_eq!(r.rules_phase, RulesPhase::OldSnapshotReady);
        assert_eq!(r.rules_rollback.as_deref(), Some(".restore-rollback-op1"));
        let zero = journal_text(2, Some("0"), Some("none"), Some(""), "committed");
        fs::write(&path, &zero).unwrap();
        let r = Journal::read(&path).unwrap();
        assert!(!r.rules_swap);
        assert_eq!(r.rules_phase, RulesPhase::None);
        // v1 兼容
        let v1 = journal_text(1, None, None, None, "prepared");
        fs::write(&path, &v1).unwrap();
        let r = Journal::read(&path).unwrap();
        assert!(!r.rules_swap);
        assert_eq!(r.rules_phase, RulesPhase::None);
        // v1 带规则键拒绝，hint=false
        let v1_rule = journal_text(1, Some("1"), None, None, "prepared");
        fs::write(&path, &v1_rule).unwrap();
        let e = Journal::read(&path).unwrap_err();
        assert_eq!(e.rules_swap, Some(false));

        // v2 缺字段 / 重复 / 未知
        let missing = journal_text(2, Some("1"), Some("old_snapshot_ready"), None, "prepared");
        fs::write(&path, &missing).unwrap();
        let e = Journal::read(&path).unwrap_err();
        assert_eq!(e.rules_swap, Some(true));
        let mut dup = j_to_text(&path, &j);
        dup.push_str("rules_swap=1\n");
        fs::write(&path, &dup).unwrap();
        let e = Journal::read(&path).unwrap_err();
        assert_eq!(e.rules_swap, Some(true));
        let mut unknown0 = zero.clone();
        unknown0.push_str("evil=1\n");
        fs::write(&path, &unknown0).unwrap();
        let e = Journal::read(&path).unwrap_err();
        assert_eq!(e.rules_swap, Some(false));
        let missing_basic =
            journal_text(2, Some("0"), Some("none"), Some(""), "prepared").replace("safety=\n", "");
        fs::write(&path, &missing_basic).unwrap();
        let e = Journal::read(&path).unwrap_err();
        assert_eq!(e.rules_swap, Some(false));

        // 阶段组合非法
        let bad_cases = [
            journal_text(2, Some("1"), Some("none"), Some(""), "prepared"),
            journal_text(2, Some("0"), Some("old_snapshot_ready"), None, "prepared"),
            journal_text(
                2,
                Some("1"),
                Some("installing_new"),
                Some(".restore-rollback-op1"),
                "committed",
            ),
            journal_text(
                2,
                Some("1"),
                Some("committed"),
                Some(".restore-rollback-op1"),
                "prepared",
            ),
            journal_text(
                2,
                Some("1"),
                Some("old_snapshot_ready"),
                Some("bad/name"),
                "prepared",
            ),
            journal_text(
                2,
                Some("1"),
                Some("old_snapshot_ready"),
                Some(".restore-rollback-op1"),
                "bogus",
            ),
            journal_text(
                2,
                Some("1"),
                Some("bogus"),
                Some(".restore-rollback-op1"),
                "prepared",
            ),
        ];
        for text in bad_cases {
            fs::write(&path, &text).unwrap();
            assert!(Journal::read(&path).is_err(), "{text}");
        }
    }

    #[test]
    fn rules_journal_unlink_failure_is_surfaced_and_cleanup_validates_op_id() {
        let dir = TempDir::new("journal_unlink");
        let journal_path = dir.path().join(JOURNAL_FILE);
        fs::create_dir(&journal_path).unwrap();
        let err = remove_rules_journal_checked(&journal_path)
            .unwrap_err()
            .to_string();
        assert!(err.contains("rollback_incomplete"), "{err}");
        assert!(journal_path.is_dir());

        let root = dir.path().join("rules");
        fs::create_dir_all(&root).unwrap();
        let outside = dir.path().join(".restore-new-escape");
        fs::create_dir_all(&outside).unwrap();
        fs::write(outside.join("keep"), b"keep").unwrap();
        let bad = Journal {
            version: 3,
            mode: JournalMode::RulesOnly,
            op_id: "../escape".into(),
            phase: Phase::Prepared,
            rollback: String::new(),
            new_gen: None,
            old_gen: None,
            safety: None,
            rules_swap: true,
            rules_phase: RulesPhase::None,
            rules_rollback: Some(".restore-rollback-../../escape".into()),
            rules_only_phase: RulesOnlyPhase::Prepared,
            settings_ticket: None,
            staged_prefs: None,
            staged_prefs_sha256: None,
        };
        cleanup_rules_journal_dirs(&root, &bad);
        assert!(outside.join("keep").is_file());
        assert!(root.is_dir());
    }

    fn j_to_text(path: &Path, j: &Journal) -> String {
        j.write(path).unwrap();
        fs::read_to_string(path).unwrap()
    }

    #[test]
    fn orphan_cleanup_and_marker_priority() {
        let dir = TempDir::new("orphan_marker");
        let db = dir.path().join("ledger.db");
        let photos = dir.path().join("photos");
        make_db(&db, 1, 1000, 0);
        let root = dir.path().join("rules");
        make_rules(&root, Some(b"old"), &[(&sub_name('a'), b"old-sub")]);
        fs::write(root.join("keep.me"), b"keep").unwrap();
        new_watched_snapshot(&root, "snap");
        fs::create_dir_all(root.join(".restore-new-abc")).unwrap();
        fs::write(root.join(".restore-new-abc/x"), b"x").unwrap();
        fs::create_dir_all(root.join(".restore-rollback-def")).unwrap();
        fs::write(root.join(".restore-new-file"), b"not-dir").unwrap();
        fs::write(root.join(".restore-rollback-ok"), b"not-dir").unwrap();
        fs::write(root.join(".restore-bad!"), b"not-tmp").unwrap();

        let rec = recover_pending_restore_status(&db, &photos, Some(&root), reopen).unwrap();
        assert!(!rec.recovered);
        assert_eq!(rec.rules_outcome, RulesRestoreOutcome::NotApplicable);
        assert!(!rec.rescue_blocked);
        assert!(!root.join(".restore-new-abc").exists());
        assert!(!root.join(".restore-rollback-def").exists());
        assert!(root.join(".restore-new-file").is_file());
        assert!(root.join(".restore-rollback-ok").is_file());
        assert!(root.join(".restore-bad!").is_file());
        assert_eq!(fs::read(root.join("keep.me")).unwrap(), b"keep");
        assert_eq!(
            fs::read_to_string(root.join(RULES_SNAPSHOT_FILE)).unwrap(),
            "snap"
        );
        assert_eq!(managed_files(&root).len(), 2);

        // 标记存在且无 journal：优先待救援、不清理 live、移出快照、幂等写入
        write_rollback_incomplete_marker(&root, "op-mark", 1234).unwrap();
        let marker_before = fs::read(root.join(ROLLBACK_INCOMPLETE_MARKER)).unwrap();
        write_rollback_incomplete_marker(&root, "other", 9999).unwrap();
        assert_eq!(
            fs::read(root.join(ROLLBACK_INCOMPLETE_MARKER)).unwrap(),
            marker_before
        );
        let marker_text = String::from_utf8(marker_before).unwrap();
        assert!(marker_text.contains("schema=1\n"));
        assert!(marker_text.contains("opid=op-mark\n"));
        assert!(marker_text.contains("created_ms=1234\n"));
        assert!(marker_text.contains("reason=rollback_incomplete\n"));
        fs::create_dir_all(root.join(".restore-new-zzz")).unwrap();
        let rec = recover_pending_restore_status(&db, &photos, Some(&root), reopen).unwrap();
        assert!(rec.rescue_blocked);
        assert_eq!(rec.rules_outcome, RulesRestoreOutcome::NotApplicable);
        assert!(rollback_incomplete_marker_present(&root));
        assert!(!root.join(RULES_SNAPSHOT_FILE).exists());
        assert_eq!(managed_files(&root).len(), 2);
        assert!(!root.join(".restore-new-zzz").exists());
        assert_eq!(fs::read(root.join("keep.me")).unwrap(), b"keep");

        // 损坏 journal：rules_swap 不明/为 1 → 写标记并报 rollback_incomplete；rule_swap=0 → 不写标记
        let dir2 = TempDir::new("corrupt_journal");
        let db2 = dir2.path().join("ledger.db");
        let photos2 = dir2.path().join("photos");
        make_db(&db2, 1, 1000, 0);
        let root2 = dir2.path().join("rules");
        make_rules(&root2, Some(b"old"), &[]);
        new_watched_snapshot(&root2, "snap");
        let journal = dir2.path().join(JOURNAL_FILE);
        // rules_swap=1 但缺字段
        let bad = journal_text(2, Some("1"), None, Some(""), "prepared");
        fs::write(&journal, bad).unwrap();
        let err = recover_pending_restore_status(&db2, &photos2, Some(&root2), reopen).unwrap_err();
        assert!(err.to_string().contains("rollback_incomplete"), "{err}");
        assert!(rollback_incomplete_marker_present(&root2));
        assert!(!root2.join(RULES_SNAPSHOT_FILE).exists());
        // 清除标记后测试 rules_swap=0 的损坏 journal
        fs::remove_file(root2.join(ROLLBACK_INCOMPLETE_MARKER)).unwrap();
        let bad0 = journal_text(2, Some("0"), Some("none"), Some(""), "prepared") + "evil=1\n";
        fs::write(&journal, bad0).unwrap();
        assert!(recover_pending_restore_status(&db2, &photos2, Some(&root2), reopen).is_err());
        assert!(!rollback_incomplete_marker_present(&root2));
        // v1 损坏 journal 不写标记
        let bad_v1 = "rstar-restore-journal\nversion=1\nop_id=op\nphase=prepared\nrollback=.ledger.db.rollback-op\n\
             new_gen=gen-1\nold_gen=gen-0\nsafety=\nrules_swap=1\n";
        fs::write(&journal, bad_v1).unwrap();
        assert!(recover_pending_restore_status(&db2, &photos2, Some(&root2), reopen).is_err());
        assert!(!rollback_incomplete_marker_present(&root2));
    }

    #[test]
    fn marker_with_journal_blocks_rescue_and_preserves_scene() {
        // 标记 + 未提交 journal（live 新规则）：不解析/不清除现场，rules=RollbackIncomplete
        let dir = TempDir::new("marker_journal");
        let (db, photos, safety, mut slot) = setup_a(dir.path());
        let root = dir.path().join("rules");
        make_rules(&root, Some(b"old"), &[]);
        let b_db = dir.path().join("b.db");
        make_db(&b_db, 9, 2500, 0);
        let pkg = rules_package(dir.path(), "rules.rstar", &b_db, Some(b"new"), &[]);
        let preview = inspect_bundle(
            &pkg,
            Some(PW),
            &dir.path().join("stage"),
            slot.as_ref(),
            Some(&root),
            1_700_000_600_000,
        )
        .unwrap();
        let _ = commit_restore_inner(
            &mut slot,
            &db,
            &photos,
            Some(&root),
            &safety,
            &preview.ticket,
            1_700_000_700_000,
            &reopen,
            Some(FailPoint::RulesSwap),
        );
        drop(slot);
        write_rollback_incomplete_marker(&root, "manual", 42).unwrap();
        let rec = recover_pending_restore_status(&db, &photos, Some(&root), reopen).unwrap();
        assert!(rec.rescue_blocked);
        assert_eq!(rec.rules_outcome, RulesRestoreOutcome::RollbackIncomplete);
        assert!(rollback_incomplete_marker_present(&root));
        assert_eq!(fs::read(root.join("auto_overrides.ini")).unwrap(), b"new");
        assert!(db.parent().unwrap().join(JOURNAL_FILE).exists());
        assert_eq!(rollback_dirs(&root).len(), 1);
        let conn = reopen(&db).unwrap();
        let book: i64 = conn
            .query_row("SELECT id FROM books", [], |r| r.get(0))
            .unwrap();
        assert_eq!(book, 1);

        // 标记 + committed journal：保留 journal/marker、DB 不清理，仍 rescue_blocked
        let dir2 = TempDir::new("marker_committed");
        let db2 = dir2.path().join("ledger.db");
        let photos2 = dir2.path().join("photos");
        make_db(&db2, 1, 1000, 0);
        let root2 = dir2.path().join("rules");
        make_rules(&root2, Some(b"live"), &[]);
        new_watched_snapshot(&root2, "snap");
        let v2_committed = journal_text(
            2,
            Some("1"),
            Some("committed"),
            Some(".restore-rollback-opc"),
            "committed",
        );
        fs::write(dir2.path().join(JOURNAL_FILE), v2_committed).unwrap();
        fs::create_dir_all(root2.join(".restore-rollback-opc")).unwrap();
        fs::write(root2.join(".restore-rollback-opc/meta.json"), b"{}").unwrap();
        write_rollback_incomplete_marker(&root2, "manual2", 43).unwrap();
        let rec2 = recover_pending_restore_status(&db2, &photos2, Some(&root2), reopen).unwrap();
        assert!(rec2.rescue_blocked);
        assert_eq!(rec2.rules_outcome, RulesRestoreOutcome::RollbackIncomplete);
        assert!(dir2.path().join(JOURNAL_FILE).exists());
        assert!(root2.join(".restore-rollback-opc").exists());
        assert!(rollback_incomplete_marker_present(&root2));
        assert!(!root2.join(RULES_SNAPSHOT_FILE).exists());
        assert_eq!(fs::read(root2.join("auto_overrides.ini")).unwrap(), b"live");
    }

    #[test]
    fn startup_recovery_committed_and_v1_journal() {
        // committed + rules_swap=1：清理规则现场、移出快照、保留新 DB，返回 Committed
        let dir = TempDir::new("rec_committed");
        let (db, photos, _safety, slot) = setup_a(dir.path());
        let root = dir.path().join("rules");
        make_rules(&root, Some(b"new-live"), &[(&sub_name('a'), b"new-sub")]);
        new_watched_snapshot(&root, "snap");
        let op = "0123456789abcdef";
        let rollback_dir = format!(".restore-rollback-{op}");
        let new_dir = format!(".restore-new-{op}");
        fs::create_dir_all(root.join(&rollback_dir)).unwrap();
        fs::write(root.join(&rollback_dir).join("meta.json"), b"{}").unwrap();
        fs::create_dir_all(root.join(&new_dir)).unwrap();
        fs::write(root.join(".restore-new-abc"), b"illegal").unwrap();
        let j = Journal {
            version: 3,
            mode: JournalMode::Swap,
            op_id: op.into(),
            phase: Phase::Committed,
            rollback: format!(".ledger.db.rollback-{op}"),
            new_gen: None,
            old_gen: None,
            safety: None,
            rules_swap: true,
            rules_phase: RulesPhase::Committed,
            rules_rollback: Some(rollback_dir.clone()),
            rules_only_phase: RulesOnlyPhase::Prepared,
            settings_ticket: None,
            staged_prefs: None,
            staged_prefs_sha256: None,
        };
        j.write(&dir.path().join(JOURNAL_FILE)).unwrap();
        drop(slot);
        let rec = recover_pending_restore_status(&db, &photos, Some(&root), reopen).unwrap();
        assert!(rec.recovered);
        assert_eq!(rec.rules_outcome, RulesRestoreOutcome::Committed);
        assert!(!rec.rescue_blocked);
        assert!(!dir.path().join(JOURNAL_FILE).exists());
        assert!(!root.join(&rollback_dir).exists());
        assert!(!root.join(&new_dir).exists());
        assert!(
            root.join(".restore-new-abc").exists(),
            "孤立非法项保留到孤儿清理"
        );
        assert!(!root.join(RULES_SNAPSHOT_FILE).exists());
        assert_eq!(
            fs::read(root.join("auto_overrides.ini")).unwrap(),
            b"new-live"
        );
        assert!(!rollback_incomplete_marker_present(&root));

        // v1 journal：rules_swap=false，启动收敛 NotApplicable 且不写标记
        let dir2 = TempDir::new("rec_v1");
        let db2 = dir2.path().join("ledger.db");
        let photos2 = dir2.path().join("photos");
        make_db(&db2, 1, 1000, 0);
        let root2 = dir2.path().join("rules");
        make_rules(&root2, Some(b"local"), &[]);
        let v1 = journal_text(1, None, None, None, "prepared");
        fs::write(dir2.path().join(JOURNAL_FILE), v1).unwrap();
        let rec2 = recover_pending_restore_status(&db2, &photos2, Some(&root2), reopen).unwrap();
        assert!(!rec2.recovered || !rec2.rescue_blocked);
        assert_eq!(rec2.rules_outcome, RulesRestoreOutcome::NotApplicable);
        assert!(!rec2.rescue_blocked);
        assert!(!dir2.path().join(JOURNAL_FILE).exists());
        assert!(!rollback_incomplete_marker_present(&root2));
        assert_eq!(
            fs::read(root2.join("auto_overrides.ini")).unwrap(),
            b"local"
        );
        // v1 不支持 rules_root=None 之外的 rules_swap=1；rules_swap=0 时 rules_root None 可用
        let rec_none = recover_pending_restore_status(&db2, &photos2, None, reopen).unwrap();
        assert_eq!(rec_none.rules_outcome, RulesRestoreOutcome::NotApplicable);
    }

    #[test]
    fn wp01_first_rename_failure_restores_connection_slot() {
        let dir = TempDir::new("wp01_rename_fail");
        let (db, photos, safety, mut slot) = setup_a(dir.path());
        let b_db = dir.path().join("b.db");
        make_db(&b_db, 9, 2500, 0);
        let pkg = build_package(dir.path(), &b_db, &[("a.png", b"AAA")]);
        let preview = inspect_bundle(
            &pkg,
            Some(PW),
            &dir.path().join("stage"),
            slot.as_ref(),
            Some(&dir.path().join("rules")),
            1_700_000_600_000,
        )
        .unwrap();
        let op_id = short(&preview.ticket);
        let rollback = dir.path().join(format!(".ledger.db.rollback-{op_id}"));
        fs::create_dir_all(rollback.join("blocker")).unwrap();

        let err = commit_restore(
            &mut slot,
            &db,
            &photos,
            Some(&dir.path().join("rules")),
            &safety,
            &preview.ticket,
            1_700_000_700_000,
            reopen,
        )
        .result
        .unwrap_err();
        assert!(
            err.to_string().contains("准备替换主库失败"),
            "unexpected error: {err}"
        );
        assert!(slot.is_some(), "第一次 rename 失败后必须恢复全局连接槽");
        let books: i64 = slot
            .as_ref()
            .unwrap()
            .query_row("SELECT COUNT(*) FROM books", [], |r| r.get(0))
            .unwrap();
        assert_eq!(books, 1, "恢复后的连接槽必须可读可用");
    }
}
